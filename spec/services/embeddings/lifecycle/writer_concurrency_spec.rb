# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# Two senders on connections of their own, and what the rest of the
# application may do while a request is on its way.
RSpec.describe Embeddings::Lifecycle::Writer, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation data'

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }
  let(:asked) { Queue.new }
  let(:answer) { Queue.new }
  let(:one) { ticket_text('one') }
  let(:two) { ticket_text('two') }

  def writing(*ids)
    -> { Embeddings::Lifecycle::Writer.call(organisation_id: org.id, authority: GenerationGrants.new(org).tap { |own| trust(own) }, type: 'Fragment', ids:) }
  end

  def trust(own)
    own.attest(package, credential.access_token, account:)
    own.allow_delivery = true
  end

  # The first request stands until the example lets it go.
  def slow_endpoint
    first = true
    allow(wire).to receive(:handle).and_wrap_original do |original, host, request|
      if first
        first = false
        asked << JSON.parse(request.body).fetch('input')
        answer.pop
      end
      original.call(host, request)
    end
  end

  # Holds the first writer in its request while the block runs.
  def during_request(*ids)
    slow_endpoint
    leader, leader_pid = in_thread(:first, tenant: org, answering: Embeddings::Lifecycle::Refused, &writing(*ids))
    expect(Timeout.timeout(20) { asked.pop }).to eq(ids.map { |id| Fragment.find(id).plain_text_content })
    threads = Array(yield)
    answer << true
    values_of(leader, *threads)
  ensure
    stop([leader, *threads], [leader_pid, *@pids], answer)
  end

  def beside(name = :second, answering: Embeddings::Lifecycle::Refused, &)
    thread, pid = in_thread(name, tenant: org, answering:, &)
    (@pids ||= []) << pid
    [thread, pid]
  end

  it 'sends once when two want the same input: the second waits and finds the vector' do
    id = one.id
    results = during_request(id) do
      second, pid = beside(&writing(id))
      expect(waiting_statement(pid)).to start_with('SELECT pg_advisory_lock(')
      second
    end
    expect(results).to eq([[id], [id]])
    expect(wire.calls.size).to eq(1)
    expect(stored(current).keys).to eq([id])
  end

  it 'sends once more when the first one came back without a vector' do
    id = one.id
    results = during_request(id) do
      second, pid = beside(&writing(id))
      waiting_statement(pid)
      Fragment.where(id:).update_all(plain_text_content: 'newer')
      Ticket.where(id: one.fragmentable_id).update_all(title: 'newer')
      second
    end
    expect(results).to eq([[], [id]])
    expect(wire.calls.size).to eq(2)
    expect(stored(current)).to eq(id => [hash_of('newer'), stored(current).fetch(id).last])
  end

  it 'lets another input of the same generation go ahead' do
    ids = [one.id, two.id]
    results = during_request(ids.first) do
      second, = beside(&writing(ids.last))
      expect(ended?(second, within: 20)).to be(true)
      second
    end
    expect(results).to eq(ids.map { |id| [id] })
    expect(wire.calls.size).to eq(2)
  end

  it 'gives up for now when the first one takes too long, and has sent nothing' do
    stub_const('Embeddings::Lifecycle::Claims::PATIENCE', '50ms')
    id = one.id
    results = during_request(id) do
      second, = beside(&writing(id))
      expect(ended?(second, within: 20)).to be(true)
      second
    end
    expect(results.first).to eq([id])
    expect(results.last).to be_a(Embeddings::Lifecycle::Deferred)
    expect(results.last.reason).to eq(:busy)
    expect(wire.calls.size).to eq(1)
  end

  it 'holds up neither a change of any source nor the exclusive step while the request is on its way' do
    one
    note = create(:note, organisation: org, project:, creator: admin, create_embeddings: true)
    participant = Class.new(Embeddings::Lifecycle::Participant) { def deliver(*) = nil }.new(authority:)
    during_request(one.id) do
      change, = beside { Embeddings::SourceChanges.with(participant) { Note.where(id: note.id).update_all(create_embeddings: false) } }
      expect(ended?(change, within: 20)).to be(true)
      alone, = beside(:third) { ActiveRecord::Base.transaction { Embeddings::Lifecycle::Barrier.exclude(org.id) } }
      expect(ended?(alone, within: 20)).to be(true)
      [change, alone]
    end
    expect(note.reload.create_embeddings).to be(false)
    expect(stored(current).keys).to eq([one.id])
  end

  it 'lets a withdrawal win that waits for the commit of the answer' do
    note = note_text('text')
    participant = Class.new(Embeddings::Lifecycle::Participant) { def deliver(*) = nil }.new(authority:)
    ready = Queue.new
    release = Queue.new
    hold(Embeddings::Lifecycle::Barrier, :exclude, :first, ready, release)
    writer, writer_pid = in_thread(:first, tenant: org, &writing(note.id))
    Timeout.timeout(20) { ready.pop }
    closing, closing_pid = in_thread(:second, tenant: org) do
      Embeddings::SourceChanges.with(participant) { Note.find(note.fragmentable_id).update!(create_embeddings: false) }
    end
    expect(waiting_statement(closing_pid)).to start_with('SELECT pg_advisory_xact_lock_shared(')
    release << true
    expect(values_of(writer, closing)).to eq([[note.id], true])
    expect(stored(current)).to eq({})
  ensure
    stop([writer, closing], [writer_pid, closing_pid], release)
  end

  # The locks of a session outlive a transaction and an error. Asked from
  # another connection: the same one could take its own lock twice.
  def free?(id)
    thread, = in_thread(:probe) { Embeddings::Lifecycle::Claims.alone(name: [current, 'Fragment', id]) { true } }
    values_of(thread).sole
  end

  it 'takes the advisory lock again on a second pass with query caching enabled' do
    id = one.id
    ApplicationRecord.cache do
      2.times do
        next_operation
        Embeddings::Lifecycle::Claims.alone(name: [current, 'Fragment', id]) do
          expect { free?(id) }.to raise_error(Embeddings::Lifecycle::Deferred, 'busy')
        end
        expect(free?(id)).to be(true)
      end
    end
  end

  it 'gives its claims back on every way out' do
    id = one.id
    writing(id).call
    expect(free?(id)).to be(true)

    Fragment.where(id:).update_all(plain_text_content: 'newer')
    Ticket.where(id: one.fragmentable_id).update_all(title: 'newer')
    wire.status = '500 Internal Server Error'
    next_operation
    expect { writing(id).call }.to raise_error(Embeddings::Lifecycle::Refused, 'transport_error')
    expect(free?(id)).to be(true)

    allow(Embeddings::Lifecycle::Shipment).to receive(:new).and_wrap_original do |method, **options|
      method.call(**options).tap { |shipment| allow(shipment).to receive(:pack).and_raise(NoMemoryError) }
    end
    next_operation
    expect { writing(id).call }.to raise_error(NoMemoryError)
    expect(free?(id)).to be(true)
  end

  it 'does not strand the lock if the connection is replaced just before acquisition' do
    id = one.id
    allow_any_instance_of(Embeddings::Lifecycle::Claims).to receive(:take).and_wrap_original do |original|
      db.disconnect!
      original.call
    end

    expect { writing(id).call }.to raise_error(Embeddings::Lifecycle::Deferred, 'conflict')
    expect(wire.calls).to eq([])
    expect(free?(id)).to be(true)
  ensure
    db.disconnect!
  end

  it 'sends nothing once the connection that held the claims is gone' do
    id = one.id
    allow(Lalabase::Llm::Factory).to receive(:generation_client).and_wrap_original do |method, *args, &check|
      db.disconnect!
      method.call(*args, &check)
    end
    expect { writing(id).call }.to raise_error(Embeddings::Lifecycle::Deferred, 'conflict')
    expect(wire.calls).to eq([])
    expect(free?(id)).to be(true)
  end
end
