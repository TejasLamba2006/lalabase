# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

RSpec.describe Embeddings::Lifecycle::Writer, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation data'

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }

  def write(*records, type: records.first.class.name, **)
    next_operation
    Embeddings::Lifecycle::Writer.call(organisation_id: org.id, authority:, type:, ids: records.map(&:id), **)
  end

  def rewrite(fragment, text)
    ActiveRecord::Base.transaction do
      Ticket.where(id: fragment.fragmentable_id).update_all(title: text)
      Fragment.where(id: fragment.id).update_all(plain_text_content: text)
    end
  end

  describe 'what is stored' do
    it 'files one vector per input under the generation that is written' do
      texts = { 'one' => 10, 'two' => 20, 'three' => 30 }
      fragments = texts.keys.map { |text| ticket_text(text) }
      sent = endpoint { |text| texts.fetch(text) }

      expect(write(*fragments)).to match_array(fragments.map(&:id))
      expect(sent.size).to eq(1)
      expect(sent.first).to match_array(texts.keys)
      expect(stored(current)).to eq(fragments.to_h { |part| [part.id, [hash_of(part.plain_text_content), texts.fetch(part.plain_text_content)]] })
      expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first original]])
      expect([ContentEmbedding.count, AiUsage.count, EmbeddingSpace.count]).to eq([0, 0, 0])
    end

    it 'takes the text of each kind from the column every other count reads' do
      records = [create(:project_capability, project:, description: 'capability'), create(:project_layer4_vision, project:, content: 'vision'),
                 indexed_symbol('signature')]
      sent = endpoint
      records.each { |record| expect(write(record)).to eq([record.id]) }
      expect(sent).to eq([%w[capability], %w[vision], %w[signature]])
      records.each { |record| expect(stored(current, type: record.class.name)).to eq(record.id => [hash_of(text_of(record)), 0]) }
    end

    it 'sends a larger stock in requests of at most a hundred, in the order of the ids' do
      now = Time.current
      rows = Array.new(205) { |n| { organisation_id: org.id, project_id: project.id, name: "c#{n}", description: "text #{n}", created_at: now, updated_at: now } }
      ids = ProjectCapability.insert_all!(rows).pluck('id')
      sent = endpoint
      next_operation
      written = described_class::Writer.call(organisation_id: org.id, authority:, type: 'ProjectCapability', ids: ids.shuffle)
      expect(sent.map(&:size)).to eq([100, 100, 5])
      expect(sent.flatten).to eq(ProjectCapability.order(:id).pluck(:description))
      expect(written).to match_array(ids)
      expect(stored(current, type: 'ProjectCapability').size).to eq(205)
    end

    it 'sends nothing for a text that has its vector, and again only what changed' do
      kept = ticket_text('kept')
      changed = ticket_text('before')
      sent = endpoint
      write(kept, changed)
      rewrite(changed, 'after')
      expect(write(kept, changed)).to contain_exactly(kept.id, changed.id)
      expect(sent.drop(1)).to eq([%w[after]])
      expect(write(kept, changed)).to contain_exactly(kept.id, changed.id)
      expect(sent.size).to eq(2)
      expect(stored(current).transform_values(&:first)).to eq(kept.id => hash_of('kept'), changed.id => hash_of('after'))
    end

    it 'takes nothing over from another generation or from the standard index' do
      part = ticket_text('text')
      target = lifecycle.resolve.active
      twin = generation(org, **target.attributes)
      store_vector(part, direction(70), generation_id: twin)
      create(:content_embedding, organisation: org, embeddable: part, embedding: direction(70), embedding_provider: target.provider,
                                 embedding_model: target.model, embedding_dims: target.dims)
      sent = endpoint
      write(part)
      expect(sent).to eq([%w[text]])
      expect(stored(current)).to eq(part.id => [hash_of('text'), 0])
      expect(stored(twin)).to eq(part.id => [hash_of('text'), 70])
      expect(ContentEmbedding.count).to eq(1)
    end
  end

  describe 'what is never sent' do
    it 'leaves out what is not released, incomplete, foreign or gone' do
      closed = note_text('closed', create_embeddings: false)
      mixed = ticket_text('mixed')
      fragment_of(mixed.fragmentable, 'mixed')
      stale = ticket_text('stale')
      Ticket.where(id: stale.fragmentable_id).update_all(title: 'newer')
      foreign = create(:organisation, code_indexing_enabled: true)
      theirs = ActsAsTenant.with_tenant(foreign) { ticket_text('theirs', in_project: create(:project, organisation: foreign)) }
      open = ticket_text('open')
      sent = endpoint
      expect(write(closed, mixed, stale, theirs, open)).to eq([open.id])
      expect(sent).to eq([%w[open]])
      expect(write(Fragment.new(id: SecureRandom.uuid))).to eq([])
      expect(sent.size).to eq(1)
    end

    it 'has the symbols of a repository that is being read come back later' do
      symbol = indexed_symbol('signature')
      sent = endpoint
      ProjectIndex.update_all(status: 'indexing')
      refused(:pending, Embeddings::Lifecycle::Deferred) { write(symbol) }
      expect(sent).to eq([])
      ProjectIndex.update_all(status: 'ready')
      expect(write(symbol)).to eq([symbol.id])
    end

    it 'leaves out an input whose text is no longer the one the work was meant for' do
      part = ticket_text('text')
      sent = endpoint
      expect(write(part, hashes: { part.id => hash_of('earlier') })).to eq([])
      expect(sent).to eq([])
      expect(write(part, hashes: { part.id => hash_of('text') })).to eq([part.id])
      expect(sent).to eq([%w[text]])
    end

    it 'does no work that was meant for another activation, generation, order or attempt' do
      part = ticket_text('text')
      place = described_class::Place.of(lifecycle.resolve.writer)
      sent = endpoint
      described_class::Place.members.each do |field|
        refused(:stale) { write(part, place: place.with(field => field == :attempt ? 9 : SecureRandom.uuid)) }
      end
      expect(sent).to eq([])
      expect(write(part, place:)).to eq([part.id])
    end
  end

  describe 'where it goes' do
    let(:part) { ticket_text('text') }

    context 'without an activation' do
      let(:activation) { nil }

      it 'goes nowhere, also with an order that nobody started' do
        sent = endpoint
        refused(:no_activation) { write(part) }
        approve
        refused(:no_activation) { write(part) }
        expect(sent).to eq([])
        expect(db.select_value('SELECT COUNT(*) FROM embedding_vectors')).to be_zero
      end
    end

    it 'follows the approved order: A until it starts, then B alone' do
      part
      endpoint
      order = approve(kind: 'selection', package_id: publish('second').id)
      write(part)
      expect(stored(current).keys).to eq([part.id])
      expect(stored(order.target_generation_id)).to eq({})

      order = start(order)
      rewrite(part, 'newer')
      write(part)
      expect(stored(order.target_generation_id)).to eq(part.id => [hash_of('newer'), 0])
      expect(stored(current)).to eq(part.id => [hash_of('text'), 0])
      expect(wire.calls.map { |call| call[3] }).to eq(%w[first second])
    end

    it 'defers when a build reserves between resolving the writer and reading the input' do
      order = start(approve(kind: 'selection', package_id: publish('second').id))
      sent = endpoint
      allow(described_class::Claims).to receive(:hold).and_wrap_original do |original, **options, &block|
        step(:reserve, order, units: 0)
        original.call(**options, &block)
      end
      refused(:unsettled, described_class::Deferred) { write(part) }
      expect(sent).to be_empty
      expect(stored(order.target_generation_id)).to be_empty
    end

    it 'is closed while paused, unsettled, switched off or withdrawn' do
      part
      sent = endpoint
      order = start(approve(kind: 'selection', package_id: publish('second').id))
      reserved = step(:reserve, order, units: 0)
      refused(:unsettled, described_class::Deferred) { write(part) }
      order = step(:settle, reserved, batch_id: reserved.inflight_batch['id'])
      step(:pause, order, reason: 'budget')
      refused(:paused) { write(part) }
      org.update_column(:ai_enabled, false)
      refused(:paused) { write(part) }
      expect(sent).to eq([])
    end

    it 'is closed for a switched off organisation and an access that changed' do
      part
      sent = endpoint
      org.update_column(:ai_enabled, false)
      refused(:ai_disabled) { write(part) }
      org.update_column(:ai_enabled, true)
      authority.allow_delivery = false
      refused(:transport_disabled) { write(part) }
      credential.update_column(:enabled, false)
      refused(:invalid_access) { write(part) }
      expect(sent).to eq([])
      expect(stored(current)).to eq({})
    end
  end

  describe 'an answer that cannot be used' do
    let(:parts) { [ticket_text('one'), ticket_text('two')] }

    {
      'is short' => [0], 'names a place twice' => [0, 0], 'names a place that was not asked for' => [0, 2], 'names none' => [nil, nil]
    }.each do |name, places|
      it "stores nothing when it #{name}" do
        parts
        wire.on_request = ->(_call) { { data: places.map { |index| { index:, embedding: direction(0) } }, usage: { total_tokens: 1 } } }
        refused(:invalid_answer) { write(*parts) }
        expect(stored(current)).to eq({})
        expect(wire.calls.size).to eq(1)
      end
    end

    { 'size' => [0.1] * 8, 'content' => [nil] * 1536, 'kind' => ['0.1'] * 1536 }.each do |name, vector|
      it "stores nothing when one vector has the wrong #{name}, and keeps what was there" do
        parts
        store_vector(parts.first, direction(40), generation_id: current, text: 'earlier')
        wire.on_request = ->(_call) { { data: [direction(0), vector].each_with_index.map { |values, index| { index:, embedding: values } } } }
        expect { write(*parts) }.to raise_error(Embeddings::Lifecycle::Refused)
        expect(stored(current)).to eq(parts.first.id => [hash_of('earlier'), 40])
        expect(wire.calls.size).to eq(1)
      end
    end

    it 'files answers that came in another order under their own texts' do
      parts
      sent = endpoint
      wire.on_request = lambda do |_call|
        { data: sent.last.each_with_index.map { |text, index| { index:, embedding: direction(text == 'one' ? 10 : 20) } }.reverse, usage: { total_tokens: 1 } }
      end
      write(*parts)
      expect(stored(current).transform_values(&:last)).to eq(parts.first.id => 10, parts.last.id => 20)
    end

    it 'does not ask again after a request that failed' do
      parts
      wire.status = '500 Internal Server Error'
      expect { write(*parts) }.to raise_error(Embeddings::Lifecycle::Refused) { |error|
        expect(error.reason).to eq(:transport_error)
        expect(error).not_to be_a(described_class::Deferred)
        expect(error.message + error.cause.to_s).not_to match(/one|two|vectors\.example/)
      }
      expect(wire.calls.size).to eq(1)
      expect(stored(current)).to eq({})
    end
  end

  describe 'a source that changes on the way' do
    let(:part) { ticket_text('before') }

    it 'sends the text as it stands, not the one it read first' do
      part
      sent = endpoint
      before_sending { rewrite(part, 'after') }
      expect(write(part)).to eq([part.id])
      expect(sent).to eq([%w[after]])
      expect(stored(current)).to eq(part.id => [hash_of('after'), 0])
    end

    it 'sends nothing that was withdrawn after it was read' do
      part = note_text('text')
      sent = endpoint
      before_sending { Note.where(id: part.fragmentable_id).update_all(create_embeddings: false) }
      expect(write(part)).to eq([])
      expect(sent).to eq([])
    end

    { 'its text' => ->(part) { Fragment.where(id: part.id).update_all(plain_text_content: 'after') },
      'its project' => ->(part) { Ticket.where(id: part.fragmentable_id).update_all(project_id: Project.where.not(id: Ticket.find(part.fragmentable_id).project_id).pick(:id)) },
      'its parent alone' => ->(part) { Ticket.where(id: part.fragmentable_id).update_all(parent_id: Ticket.where.not(id: part.fragmentable_id).pick(:id)) },
      'its existence' => ->(part) { Fragment.where(id: part.id).delete_all } }.each do |name, change|
      it "throws the answer away when #{name} changed during the request, and stores the others" do
        other = ticket_text('other')
        create(:project, organisation: org)
        part
        sent = endpoint
        answer = wire.on_request
        wire.on_request = lambda do |call|
          expect(db.transaction_open?).to be(false)
          answer.call(call).tap { change.call(part) }
        end
        expect(write(part, other)).to eq([other.id])
        expect(sent.size).to eq(1)
        expect(stored(current).keys).to eq([other.id])
      end
    end

    it 'throws the answer away when the source changed between the answer and the commit' do
      part
      sent = endpoint
      allow(Embeddings::Lifecycle::Barrier).to receive(:exclude).and_wrap_original do |method, *args|
        rewrite(part, 'after')
        method.call(*args)
      end
      expect(write(part)).to eq([])
      expect(sent).to eq([%w[before]])
      expect(stored(current)).to eq({})
    end

    it 'throws the answer away when the order changed during the request' do
      part
      order = approve(kind: 'selection', package_id: publish('second').id)
      endpoint
      answer = wire.on_request
      wire.on_request = ->(call) { answer.call(call).tap { start(order) } }
      refused(:stale) { write(part) }
      expect(stored(current)).to eq({})
      expect(stored(order.target_generation_id)).to eq({})
    end

    it 'keeps the answer and tries again when the lock was not free in time' do
      part
      sent = endpoint
      tries = 0
      allow(Embeddings::Lifecycle::Barrier).to receive(:exclude).and_wrap_original do |method, *args|
        raise ActiveRecord::LockWaitTimeout, 'synthetic' if (tries += 1) == 1

        method.call(*args)
      end
      expect(write(part)).to eq([part.id])
      expect(sent.size).to eq(1)
      expect(tries).to eq(2)
    end

    [false, true].each do |changed|
      it "reports only committed vectors after rollback when the source #{changed ? 'changed' : 'stayed'}" do
        part
        sent = endpoint
        tries = 0
        allow_any_instance_of(Embeddings::Lifecycle).to receive(:commit).and_wrap_original do |original, route, &store|
          rewrite(part, 'after') if changed && tries == 1
          original.call(route) do |transaction|
            store.call(transaction).tap { raise ActiveRecord::LockWaitTimeout, 'synthetic' if (tries += 1) == 1 }
          end
        end

        expect(write(part)).to eq(changed ? [] : [part.id])
        expect(stored(current).keys).to eq(changed ? [] : [part.id])
        expect(sent).to eq([['before']])
        expect(tries).to eq(2)
      end
    end

    it 'gives up without a second request when the lock never comes' do
      part
      sent = endpoint
      allow(Embeddings::Lifecycle::Barrier).to receive(:exclude).and_raise(ActiveRecord::LockWaitTimeout, 'synthetic')
      expect { write(part) }.to raise_error(Embeddings::Lifecycle::Refused) { |error|
        expect(error.reason).to eq(:conflict)
        expect(error).not_to be_a(described_class::Deferred)
      }
      expect(sent.size).to eq(1)
      expect(stored(current)).to eq({})
    end
  end

  it 'runs neither inside a transaction nor holds one open' do
    part = ticket_text('text')
    sent = endpoint
    refused(:transaction_open) { ActiveRecord::Base.transaction { write(part) } }
    expect(sent).to eq([])
  end
end
