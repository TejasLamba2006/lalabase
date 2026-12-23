# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

RSpec.describe Embeddings::Lifecycle::Build, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation data'

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }
  let(:approved) { approve(kind: 'selection', package_id: publish('second').id) }
  let(:order) { start(approved) }
  let(:target) { approved.target_generation_id }

  def capabilities(texts)
    now = Time.current
    rows = texts.map { |text| { organisation_id: org.id, project_id: project.id, name: text, description: text, created_at: now, updated_at: now } }
    ProjectCapability.insert_all!(rows).pluck('id')
  end

  # Meetings of several fragments each, cut by the splitter itself.
  def transcripts(count, sentences:)
    now = Time.current
    texts = Array.new(count) { |n| Array.new(sentences) { |s| "Meeting #{n} sentence number #{s} talks about the harbour today." }.join(' ') }
    common = { organisation_id: org.id, created_at: now, updated_at: now }
    ids = Meeting.insert_all!(texts.map do |text|
      { **common, project_id: project.id, creator_id: admin.id, occurred_at: now, title: 'Meeting', transcript: text, plain_text_version: text, create_embeddings: true }
    end).pluck('id')
    parts = ids.zip(texts).flat_map do |id, text|
      version = SecureRandom.uuid
      TextProcessingService.new(text).split_text_into_fragments.map { |part| { **common, fragmentable_type: 'Meeting', fragmentable_id: id, plain_text_content: part, version_token: version } }
    end
    Fragment.insert_all!(parts).pluck('id')
  end

  def pending = lifecycle.resolve.order

  describe 'one pass' do
    it 'fills the approved target with every input that is ready, and hands over nothing by itself' do
      scan_batches_apart
      part = ticket_text('fragment')
      symbol = indexed_symbol('signature')
      vision = create(:project_layer4_vision, project:, content: 'vision')
      ids = capabilities(%w[capability])
      closed = note_text('closed', create_embeddings: false)
      store_vector(part, direction(50), generation_id: current)
      sent = endpoint(&:size)

      receipt = build_up
      expect(sent).to eq([%w[signature], %w[capability], %w[vision], %w[fragment]])
      expect(stored(target)).to eq(part.id => [hash_of('fragment'), 8])
      expect(stored(target, type: 'CodeSymbol')).to eq(symbol.id => [hash_of('signature'), 9])
      expect(stored(target, type: 'ProjectCapability').keys).to eq(ids)
      expect(stored(target, type: 'ProjectLayer4Vision').keys).to eq([vision.id])
      expect(stored(target)).not_to have_key(closed.id)
      expect(stored(current)).to eq(part.id => [hash_of('fragment'), 50])
      expect(wire.calls.map { |call| call[3] }.uniq).to eq(%w[second])
      expect(receipt).to eq(pending)
      expect(receipt).to have_attributes(state: 'building', attempt: 1, inflight_batch: nil, reserved_units: 0)
      expect(lifecycle.resolve).to have_attributes(activation_id: activation.id, reader: have_attributes(generation_id: current))

      complete(ready(receipt))
      expect(lifecycle.resolve.reader.generation_id).to eq(target)
      expect([ContentEmbedding.count, AiUsage.count]).to eq([0, 0])
    end

    it 'reserves each request of a larger stock by itself, in the order of the ids' do
      scan_batches_apart
      ids = capabilities(Array.new(205) { |n| "text #{n}" })
      sent = endpoint
      answered = wire.on_request
      markers = []
      wire.on_request = lambda do |call|
        answered.call(call).tap { markers << db.select_value("SELECT inflight_batch->>'id' FROM embedding_transitions WHERE id = #{db.quote(order.id)}") }
      end
      order
      build_up
      expect(sent.map(&:size)).to eq([100, 100, 5])
      expect(sent.flatten).to eq(ProjectCapability.order(:id).pluck(:description))
      expect(markers.compact.uniq.size).to eq(3)
      expect(stored(target, type: 'ProjectCapability').keys).to match_array(ids)
      expect(pending.inflight_batch).to be_nil
    end

    # Two further batches cost their own reads twice, once ahead of the lock and
    # once under it. Nothing is asked per input, and no vector is ever loaded.
    it 'checks and hands over a larger stock batch by batch' do
      scan_batches_apart
      endpoint
      receipt = order
      passes = [90, 290].map do |size|
        capabilities(Array.new(size - ProjectCapability.count) { |n| "#{size} #{n}" })
        receipt = build_up(receipt)
        attest_inventory(receipt, :ready)
        capture_sql { receipt = step(:ready, receipt) }.tap { receipt = step(:resume, receipt) if size == 90 }
      end
      attest_inventory(receipt, :complete)
      passes << capture_sql { step(:complete, receipt) }

      once = passes.first.tally
      further = passes.second.tally.map { |sql, times| [sql[/FROM "(\w+)"/, 1], times - once.fetch(sql, 0)] }.reject { |_, times| times.zero? }
      expect(further).to contain_exactly(['project_capabilities', 4], ['embedding_vectors', 4])
      expect(passes.last.size).to be <= passes.second.size + 1
      expect(passes.flatten.grep(/embedding_vectors"\."embedding"|embedding_vectors"?\.\*/)).to eq([])
      expect(lifecycle.resolve.reader.generation_id).to eq(target)
    end

    # Judging a fragment takes its whole owner, and cutting the text of that
    # owner is the expensive part of it. The changes of the sources wait while
    # an answer is stored and while the final check runs.
    it 'takes the fragments of one text together, and cuts no text while the sources stand still' do
      scan_batches_apart
      parts = transcripts(60, sentences: 180)
      expect(parts.size).to eq(300)
      sent = endpoint
      order
      cuts = []
      allow(TextProcessingService).to receive(:new).and_wrap_original do |method, text|
        cuts << db.select_value('SHOW transaction_read_only')
        method.call(text)
      end
      loaded = 0
      count = ->(*, payload) { loaded += payload[:record_count] if payload[:class_name] == 'Fragment' }
      ActiveSupport::Notifications.subscribed(count, 'instantiation.active_record') { build_up }
      expect(sent.map(&:size)).to eq([100, 100, 100])
      expect(stored(target).keys).to match_array(parts)
      expect(loaded).to be_between(1200, 1300)
      expect(cuts.tally).to eq('on' => 60)

      receipt = pending
      %i[ready complete].each do |action|
        attest_inventory(receipt, action)
        cuts.clear
        receipt = step(action, receipt)
        expect(cuts.tally).to eq('on' => 60)
      end
    end

    it 'sends only what is missing when it runs again, also in the next attempt' do
      kept, changed = capabilities(%w[kept before])
      sent = endpoint
      receipt = build_up
      ProjectCapability.where(id: changed).update_all(description: 'after')
      receipt = step(:resume, step(:pause, receipt, reason: 'operator'))
      expect(receipt.attempt).to eq(2)
      build_up(receipt)
      build_up(receipt)
      expect(sent.drop(1)).to eq([%w[after]])
      expect(stored(target, type: 'ProjectCapability').transform_values(&:first)).to eq(kept => hash_of('kept'), changed => hash_of('after'))
    end

    it 'resumes across source types even if the last settled input was deleted' do
      scan_batches_apart
      indexed_symbol('earlier')
      ids = capabilities(%w[first middle last]).sort
      ProjectCapability.where(id: ids.second).delete_all
      later = ProjectCapability.find(ids.last).description
      ticket_text('fragment')
      sent = endpoint
      place = Embeddings::Lifecycle::Place.for(order)
      next_operation
      Embeddings::Lifecycle::Build.call(organisation_id: org.id, authority:, place:, after: ['ProjectCapability', ids.second])

      expect(sent).to eq([[later], ['fragment']])
      expect(stored(target, type: 'ProjectCapability').keys).to eq([ids.last])
    end

    it 'lets a single change of the ordinary way in between two requests, and does not repeat it' do
      part = ticket_text('text')
      sent = endpoint
      order
      next_operation
      Embeddings::Lifecycle::Writer.call(organisation_id: org.id, authority:, type: 'Fragment', ids: [part.id])
      build_up
      expect(sent).to eq([%w[text]])
      expect(stored(target).keys).to eq([part.id])
    end
  end

  describe 'where it does not start' do
    before { ticket_text('text') }

    it 'needs the order as it stands: started, not paused, not ready, of this attempt' do
      sent = endpoint
      waiting = approved
      refused(:not_started) { build_up(waiting) }
      running = start(waiting)
      refused(:stale) { build_up(running.with(attempt: 2)) }
      refused(:stale) { build_up(running.with(id: SecureRandom.uuid)) }
      refused(:stale) { build_up(running.with(target_generation_id: current)) }
      paused = step(:pause, running, reason: 'budget')
      refused(:paused) { build_up(paused) }
      refused(:paused) { build_up(running) }
      expect(sent).to eq([])
      expect(stored(target)).to eq({})
    end

    it 'does not take a ready order further than its owner allows' do
      sent = endpoint
      filled = build_up
      prepared = ready(filled)
      ticket_text('late')
      expect(sent.size).to eq(1)
      refused(:stale) { build_up(prepared) }
      expect(sent.size).to eq(1)

      again = step(:resume, prepared)
      expect(again).to have_attributes(state: 'building', attempt: 2)
      build_up(again)
      expect(sent.drop(1)).to eq([%w[late]])
    end

    it 'refuses an order that would cost anything' do
      authority.price_record = Embeddings::Lifecycle::Authority::Price.new('credits', 1, 5, SecureRandom.uuid)
      sent = endpoint
      refused(:invalid_reservation) { build_up }
      expect(sent).to eq([])
      expect(pending).to have_attributes(inflight_batch: nil, reserved_units: 0)
    end

    it 'asks for the rights of the person who approved it' do
      order
      membership.update!(active: false)
      sent = endpoint
      refused(:unauthorized) { build_up }
      expect(sent).to eq([])
    end

    it 'is one at a time' do
      order
      sent = endpoint
      held = Queue.new
      release = Queue.new
      other, pid = in_thread(:other) do
        Embeddings::Lifecycle::Claims.alone(name: ['build', org.id]) do
          held << true
          release.pop
        end
      end
      Timeout.timeout(10) { held.pop }
      expect { build_up }.to raise_error(Embeddings::Lifecycle::Deferred, 'busy')
      expect(sent).to eq([])
      release << true
      finish(other)
      build_up
      expect(sent.size).to eq(1)
    ensure
      stop([other], [pid], release)
    end
  end

  describe 'a request with an unknown or useless outcome' do
    let!(:part) { ticket_text('text') }

    it 'keeps the reservation, and nothing is sent until somebody settled it' do
      order
      wire.status = '500 Internal Server Error'
      refused(:transport_error) { build_up }
      expect(wire.calls.size).to eq(1)
      marker = pending.inflight_batch
      expect(marker).to include('attempt' => 1, 'units' => 0)

      wire.status = '200 OK'
      refused(:unsettled) { build_up(pending) }
      expect(wire.calls.size).to eq(1)
      expect(lifecycle.resolve.action).to eq(:settle)

      build_up(step(:settle, pending, batch_id: marker['id']))
      expect(wire.calls.size).to eq(2)
      expect(stored(target).keys).to eq([part.id])
    end

    it 'keeps it after an answer that cannot be used' do
      order
      wire.on_request = ->(_call) { { data: [], usage: { total_tokens: 1 } } }
      refused(:invalid_answer) { build_up }
      expect(pending.inflight_batch).to be_present
      expect(stored(target)).to eq({})
    end

    it 'keeps it, and stores nothing, when the vectors and the settlement do not commit together' do
      order
      endpoint
      allow_any_instance_of(Embeddings::Lifecycle::Commands).to receive(:execute).and_wrap_original do |method, action, **options|
        if action == :settle
          next_operation
          raise ActiveRecord::LockWaitTimeout, 'synthetic'
        end
        method.call(action, **options)
      end
      expect { build_up }.to raise_error(Embeddings::Lifecycle::Refused, 'conflict')
      expect(wire.calls.size).to eq(1)
      expect(stored(target)).to eq({})
      expect(pending.inflight_batch).to be_present
    end

    { 'paused' => :pause, 'cancelled' => :abort }.each do |name, command|
      it "throws the answer away when the order was #{name} meanwhile, and leaves the settlement to a command" do
        order
        endpoint
        answered = wire.on_request
        stopped = nil
        wire.on_request = ->(call) { answered.call(call).tap { stopped = step(command, pending, reason: 'operator') } }
        refused(:stale) { build_up }
        expect(stored(target)).to eq({})
        expect(stopped.inflight_batch).to be_present
        settled = step(:settle, stopped, batch_id: stopped.inflight_batch['id'])
        expect(settled).to have_attributes(state: stopped.state, inflight_batch: nil)
      end
    end
  end

  describe 'a step in front of the request that refuses' do
    before { ticket_text('text') }

    it 'gives the reservation back when the permission to send goes, and names that as the reason' do
      order
      sent = endpoint
      before_sending { authority.allow_delivery = false }
      refused(:transport_disabled) { build_up }
      expect(pending).to have_attributes(state: 'building', inflight_batch: nil, reserved_units: 0)
      expect(sent).to eq([])

      authority.allow_delivery = true
      build_up(pending)
      expect(sent).to eq([%w[text]])
      expect(stored(target).size).to eq(1)
    end

    { 'paused' => :pause, 'cancelled' => :abort }.each do |name, command|
      it "gives it back when the order was #{name} meanwhile, and leaves the order as it is" do
        order
        sent = endpoint
        stopped = nil
        before_sending { stopped = step(command, pending, reason: 'operator') }
        refused(:stale) { build_up }
        expect(stopped.inflight_batch).to be_present
        row = db.select_one("SELECT state, reason, attempt, inflight_batch FROM embedding_transitions WHERE id = #{db.quote(order.id)}")
        expect(row).to eq('state' => stopped.state, 'reason' => 'operator', 'attempt' => 1, 'inflight_batch' => nil)
        expect(sent).to eq([])
      end
    end

    it 'leaves the reservation to a command where the person who approved it may not settle any more' do
      order
      sent = endpoint
      before_sending { membership.update!(active: false) }
      refused(:stale) { build_up }
      expect(pending.inflight_batch).to be_present
      expect(sent).to eq([])
    end
  end

  describe 'a source that changes on the way' do
    let!(:ids) { capabilities(%w[one two]) }

    it 'sends the text as it stands, and gives the unused reservation back by a command' do
      order
      sent = endpoint
      before_sending { ProjectCapability.where(id: ids.first).update_all(description: 'newer') }
      receipt = build_up
      expect(sent.size).to eq(1)
      expect(sent.sole).to contain_exactly('newer', 'two')
      expect(receipt.inflight_batch).to be_nil
      expect(stored(target, type: 'ProjectCapability').transform_values(&:first)).to eq(ids.first => hash_of('newer'), ids.last => hash_of('two'))
    end

    it 'stores the others and settles when one changed during the request' do
      order
      endpoint
      answered = wire.on_request
      wire.on_request = ->(call) { answered.call(call).tap { ProjectCapability.where(id: ids.first).delete_all } }
      expect(build_up.inflight_batch).to be_nil
      expect(stored(target, type: 'ProjectCapability').keys).to eq([ids.last])
    end
  end

  it 'closes the ordinary way while its own request is out, and nobody else can use its reservation' do
    ticket_text('text')
    other = capabilities(%w[other]).sole
    order
    endpoint
    answered = wire.on_request
    seen = []
    wire.on_request = lambda do |call|
      expect(db.transaction_open?).to be(false)
      seen << lifecycle.resolve.then { |decision| [decision.writer.reason, decision.build.reason] }
      begin
        Embeddings::Lifecycle::Writer.call(organisation_id: org.id, authority:, type: 'ProjectCapability', ids: [other])
      rescue Embeddings::Lifecycle::Deferred => e
        seen << e.reason
      end
      answered.call(call)
    end
    build_up
    expect(seen).to eq([%i[unsettled unsettled], :unsettled] * 2)
    expect(wire.calls.size).to eq(2)
  end

  it 'tells which ways open again after a request that is under way, and opens none of them by that' do
    outlook = -> { lifecycle.resolve(outlook: true).outlook }
    expect(lifecycle.resolve.outlook).to be_nil
    running = start(approved)
    expect(outlook.call).to eq(lifecycle.resolve.to_h.slice(:reader, :writer, :build))
    reserved = step(:reserve, running, units: 0)
    expect(lifecycle.resolve.then { |decision| [decision.writer.reason, decision.build.reason] }).to eq(%i[unsettled unsettled])
    ahead = outlook.call
    expect(ahead.transform_values(&:reason)).to eq(reader: nil, writer: nil, build: nil)
    ahead.slice(:writer, :build).each_value do |route|
      next_operation
      expect(lifecycle.current?(route)).to be(false)
      refused(:stale) { lifecycle.read(route) { raise 'opened' } }
      refused(:stale) { lifecycle.commit(route) { raise 'opened' } }
    end
    step(:pause, reserved, reason: 'operator')
    expect(outlook.call.transform_values(&:reason)).to eq(reader: nil, writer: :paused, build: :paused)
  end
end
