# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'
require_relative 'native_support'

# The whole way of a text through a native adapter: from the source over the
# request into the generation, and back out of it by a search.
RSpec.describe Embeddings::Lifecycle, 'data through the native adapters', :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  def write(*records)
    next_operation
    described_class::Writer.call(organisation_id: org.id, authority:, type: 'Fragment', ids: records.map(&:id))
  end

  def pending
    next_operation
    lifecycle.resolve.order.tap { next_operation }
  end

  # The reservation as it stands in the row while a request is out.
  def reservation(order)
    db.select_value("SELECT inflight_batch->>'id' FROM embedding_transitions WHERE id = #{db.quote(order.id)}")
  end

  %w[openai google].each do |provider|
    context "with #{provider}" do
      include_context 'native access', provider

      let!(:activation) { activate }
      let(:current) { activation.target_generation_id }

      it 'rejects a vector with no direction before storing it or using it for cosine search' do
        capability = create(:project_capability, project:, description: 'needs a direction')
        zero = Array.new(dims, 0.0)
        on_transfer do
          native.minted ? { predictions: [{ embeddings: { values: zero } }] } : { data: [{ index: 0, embedding: zero }] }
        end
        refused(:invalid_answer) do
          described_class::Writer.call(organisation_id: org.id, authority:, type: 'ProjectCapability', ids: [capability.id])
        end
        expect(stored(current, type: 'ProjectCapability')).to be_empty
        expect { ask }.to raise_error(Lalabase::Llm::Provider::Error, 'Semantic search did not answer')
        expect(transfers.size).to eq(2)
      end

      it 'files each text under its own vector and finds it again by a question to the same model' do
        degrees = { 'near' => 10, 'middle' => 30, 'far' => 60, 'question' => 0 }
        parts = %w[near middle far].index_with { |text| ticket_text(text) }
        sent = native_endpoint { |text| degrees.fetch(text) }
        expect(write(*parts.values)).to match_array(parts.values.map(&:id))
        expect(sent.to_a.flatten).to match_array(parts.keys)
        expect(sent.count).to eq(native.minted ? 3 : 1)
        expect(stored(current)).to eq(parts.to_h { |text, part| [part.id, [hash_of(text), degrees.fetch(text)]] })

        found = nearest(ask, type: 'Fragment').map { |hit| hit.record.plain_text_content }
        expect(found).to eq(%w[near middle far])
        expect(transfers.uniq).to eq([native.request(marker)])
        expect([ContentEmbedding.count, AiUsage.count]).to eq([0, 0])
      end

      it 'takes a saved text through the queue, and its next version once' do
        sent = native_endpoint
        note = save_note('First words.')
        work_off
        expect(filed(current)).to eq([hash_of('First words.')])
        Actors::SaveNote.new(project:, id: note.id, params: { content: 'Second words.' }, current_user: admin).then { |actor| taking_part { actor.call } }
        work_off
        expect(filed(current)).to eq([hash_of('Second words.')])
        expect(sent.to_a).to eq([['First words.'], ['Second words.']])
        expect(queued(GenerationWork).to_json).not_to match(/words|PRIVATE KEY/)
      end

      it 'builds B with a reservation per request, reads A meanwhile, hands over and returns to A' do
        parts = [ticket_text('one'), ticket_text('two')]
        native_endpoint { 5 }
        write(*parts)
        second = publish('vectors-second')
        order = start(approve(kind: 'selection', package_id: second.id))
        markers = []
        sent = sent_bodies.clear
        on_transfer do
          markers << reservation(order)
          native_answer(*Array(texts_of(sent.last)).map { 20 })
        end
        scan_batches_apart
        receipt = build_up(order)
        expect(sent.map { |body| Array(texts_of(body)) }.flatten).to match_array(%w[one two])
        expect(markers.size).to eq(native.minted ? 2 : 1)
        expect(markers.compact.uniq).to eq(markers)
        expect(receipt).to have_attributes(state: 'building', inflight_batch: nil, reserved_units: 0)
        expect(stored(order.target_generation_id)).to eq(parts.to_h { |part| [part.id, [hash_of(part.plain_text_content), 20]] })
        expect(lifecycle.resolve.reader.generation_id).to eq(current)

        done = complete(ready(receipt))
        expect(lifecycle.resolve.reader).to have_attributes(generation_id: order.target_generation_id, target: have_attributes(model: 'vectors-second'))
        returned = activate(**returning(activation))
        expect(returned.from_activation_id).to eq(done.id)
        expect(lifecycle.resolve.reader).to have_attributes(generation_id: current, target: have_attributes(model:))
        expect(stored(current).values.map(&:last)).to eq([5, 5])
      end

      it 'keeps the reservation of a request without an answer, and sends nothing until it is settled' do
        ticket_text('text')
        order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
        on_transfer { raise Net::ReadTimeout }
        refused(:transport_error) { build_up(order) }
        expect(pending.inflight_batch).to include('attempt' => 1, 'units' => 0)
        native_endpoint
        refused(:unsettled) { build_up(pending) }
        expect(transfers.size).to eq(1)
        build_up(step(:settle, pending, batch_id: pending.inflight_batch['id']))
        expect(transfers.size).to eq(2)
        expect(stored(order.target_generation_id).size).to eq(1)
      end
    end
  end

  { 1536 => [1e-25, 1e25], 3072 => [1e-8, 65_520.0] }.each do |length, unusable|
    context "with a #{length}-dimensional OpenAI answer" do
      include_context 'native access', 'openai'
      let(:dims) { length }

      it 'does not file a vector whose direction disappears or overflows at index precision' do
        generation = activate.target_generation_id
        symbol = indexed_symbol('def indexed')
        submit = lambda do |value|
          on_transfer { { data: [{ index: 0, embedding: [value, *Array.new(dims - 1, 0.0)] }] } }
          next_operation
          described_class::Writer.call(organisation_id: org.id, authority:, type: 'CodeSymbol', ids: [symbol.id])
        end
        unusable.each do |value|
          refused(:invalid_answer) { submit.call(value) }
          expect(stored(generation, type: 'CodeSymbol')).to be_empty
          expect { ask }.to raise_error(Lalabase::Llm::Provider::Error, 'Semantic search did not answer')
        end
        expect(submit.call(9.0)).to eq([symbol.id])
        expect(nearest(ask, type: 'CodeSymbol', limit: 1).sole.distance).to be_within(1e-6).of(0.0)
      end
    end
  end

  describe 'the aggregate OpenAI request limit' do
    include_context 'native access', 'openai'

    # In cl100k_base each occurrence of the space followed by a is one token.
    let(:capabilities) { create_list(:project_capability, 100, project:, description: ' a' * 4000) }

    it 'splits 400,000 tokens before reserving each request and stores all answers' do
      activate
      ids = capabilities.map(&:id)
      order = start(approve(kind: 'selection', package_id: publish('text-embedding-3-small').id))
      batches = sent_bodies
      reservations = []
      on_transfer do
        reservations << reservation(order)
        native_answer(*Array.new(texts_of(batches.last).size, 0))
      end
      scan_batches_apart
      expect(build_up(order).inflight_batch).to be_nil

      expect(batches.map { |body| texts_of(body).size }).to eq([37, 37, 26])
      expect(reservations.compact.uniq.size).to eq(3)
      expect(stored(order.target_generation_id, type: 'ProjectCapability').keys).to match_array(ids)
    end

    it 'refuses a single oversized input before taking a reservation' do
      activate
      create(:project_capability, project:, description: 'ü' * 150_001)
      order = start(approve(kind: 'selection', package_id: publish('text-embedding-3-small').id))
      native_endpoint
      refused(:invalid_input) { build_up(order) }
      expect(transfers).to be_empty
      expect(pending.inflight_batch).to be_nil
    end

    it 'applies the same budget to an ordinary write, including the last partial request' do
      activate
      ids = capabilities.map(&:id)
      sent = native_endpoint
      scan_batches_apart
      written = described_class::Writer.call(organisation_id: org.id, authority:, type: 'ProjectCapability', ids:)
      expect(written).to match_array(ids)
      expect(sent.map(&:size)).to eq([37, 37, 26])
    end
  end

  describe 'one prediction per text' do
    include_context 'native access', 'google'

    let!(:activation) { activate }
    let(:current) { activation.target_generation_id }
    let(:parts) { %w[one two three].map { |text| ticket_text(text) }.sort_by(&:id) }
    let(:texts) { parts.map(&:plain_text_content) }
    # The order in which a build takes them: by owner.
    let(:built) { parts.sort_by { |part| [part.fragmentable_id, part.id] } }
    let(:no_token) { -> { raise Net::ReadTimeout, wire.service_account } }

    let(:long_note) { save_note(Array.new(100) { |i| "Part #{i} of the note." }.join(' ')) }

    it 'never splits one write across two generations when a build starts between predictions' do
      order = approve(kind: 'selection', package_id: publish('vectors-second').id)
      sent = native_endpoint
      allow_any_instance_of(described_class).to receive(:commit).and_wrap_original do |original, route, &block|
        original.call(route, &block).tap { start(order) if transfers.one? }
      end

      refused(:stale) { write(*parts) }
      expect(sent.to_a).to eq([texts.first(1)])
      expect(stored(current).keys).to eq([parts.first.id])
      expect(stored(order.target_generation_id)).to be_empty
    end

    %w[approved aborted].each do |state|
      it "keeps unsent work on the active generation when a new order is #{state} during the token exchange" do
        other = publish('vectors-second')
        save_note('Words.')
        order = nil
        minting = lambda do
          if mints == 1
            order = approve(kind: 'selection', package_id: other.id)
            step(:abort, order, reason: 'operator') if state == 'aborted'
          end
          { access_token: wire.key('late'), token_type: 'Bearer', expires_in: 3600 }
        end
        sent = native_endpoint(minting:)
        work(take(GenerationWork).sole)
        expect(transfers).to be_empty
        expect(messages.sole['generation_id']).to eq(current)
        work_off

        expect(sent.to_a).to eq([['Words.']])
        expect(filed(current)).to eq([hash_of('Words.')])
        expect(filed(order.target_generation_id)).to be_empty
      end
    end

    it 'does not repeat a text when another model is approved after the text left' do
      other = publish('vectors-second')
      save_note('Words.')
      on_transfer do
        approve(kind: 'selection', package_id: other.id)
        native_answer(0)
      end
      work(take(GenerationWork).sole)
      expect(messages).to be_empty
      expect(transfers.size).to eq(1)
      expect(filed(current)).to be_empty
    end

    it 'keeps what was answered when the permission goes between two texts, and sends only the rest later' do
      parts
      bodies = sent_bodies
      on_transfer do
        authority.allow_delivery = false if bodies.size == 2
        native_answer(0)
      end
      # The second answer came for a permission that was gone already.
      refused(:stale) { write(*parts) }
      expect(stored(current).keys).to eq([parts.first.id])
      refused(:transport_disabled) { write(*parts) }
      expect(transfers.size).to eq(2)

      authority.allow_delivery = true
      expect(write(*parts)).to match_array(parts.map(&:id))
      expect(bodies.flat_map { |body| texts_of(body) }).to eq([*texts.first(2), *texts.last(2)])
    end

    it 'finds out in one look which of many texts still need a request' do
      parts
      native_endpoint
      write(*parts)
      changed = parts.last
      Ticket.where(id: changed.fragmentable_id).update_all(title: 'newer')
      Fragment.where(id: changed.id).update_all(plain_text_content: 'newer')
      resolved = 0
      allow_any_instance_of(described_class).to receive(:resolve).and_wrap_original do |method|
        resolved += 1
        method.call
      end
      expect(write(*parts)).to match_array(parts.map(&:id))
      # Once for all three, and once for the one that goes out.
      expect([resolved, transfers.size]).to eq([2, 4])
      expect(write(*parts)).to match_array(parts.map(&:id))
      expect([resolved, transfers.size]).to eq([3, 4])
    end

    it 'stops at the text whose outcome is unknown, and does not ask for it again' do
      parts
      bodies = sent_bodies
      on_transfer { bodies.size == 2 ? raise(Net::ReadTimeout) : native_answer(0) }
      refused(:transport_error) { write(*parts) }
      expect(bodies.flat_map { |body| texts_of(body) }).to eq(texts.first(2))
      expect(stored(current).keys).to eq([parts.first.id])
    end

    it 'does not mark a whole text as indexed when Vertex reports truncation' do
      part = note_text('長文' * 3000)
      on_transfer { native_answer(0).tap { |body| body[:predictions].sole[:embeddings][:statistics][:truncated] = true } }
      refused(:invalid_answer) { write(part) }
      expect(transfers.size).to eq(1)
      expect(stored(current)).to be_empty
    end

    it 'defers an unsent change when the build reserves a request during the token exchange' do
      part = ticket_text('changed')
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      reserve = lambda do
        step(:reserve, order, units: 0)
        { access_token: wire.key('late'), token_type: 'Bearer', expires_in: 3600 }
      end
      on_transfer(minting: reserve) { raise 'a text left' }
      refused(:unsettled, described_class::Deferred) { write(part) }
      expect([mints, transfers]).to eq([1, []])

      reserved = pending
      step(:settle, reserved, batch_id: reserved.inflight_batch.fetch('id'))
      sent = native_endpoint
      expect(write(part)).to eq([part.id])
      expect(sent.to_a).to eq([%w[changed]])
    end

    it 'does not defer an unsent change for a reservation of a later attempt' do
      part = ticket_text('changed')
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      restart = lambda do
        resumed = step(:resume, step(:pause, order, reason: 'operator'))
        step(:reserve, resumed, units: 0)
        { access_token: wire.key('late'), token_type: 'Bearer', expires_in: 3600 }
      end
      on_transfer(minting: restart) { raise 'a text left' }
      expect { write(part) }.to raise_error(described_class::Refused) do |error|
        expect(error).not_to be_a(described_class::Deferred)
        expect(error.reason).to eq(:stale)
      end
      expect([mints, transfers]).to eq([1, []])
    end

    it 'does not retry the change when a reservation arrives after the text left' do
      part = ticket_text('changed')
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      on_transfer do
        step(:reserve, order, units: 0)
        native_answer(0)
      end
      expect { write(part) }.to raise_error(described_class::Refused) do |error|
        expect(error).not_to be_a(described_class::Deferred)
        expect(error.reason).to eq(:stale)
      end
      expect(transfers.size).to eq(1)
      expect(stored(order.target_generation_id)).to be_empty
    end

    def note_parts
      note = long_note
      version = SecureRandom.uuid
      TextProcessingService.new(note.plain_text_version).split_text_into_fragments.map { |part| fragment_of(note, part, token: version) }.sort_by(&:id)
    end

    def fragment_loads(&)
      loaded = 0
      count = ->(*, payload) { loaded += payload[:record_count] if payload[:class_name] == 'Fragment' }
      ActiveSupport::Notifications.subscribed(count, 'instantiation.active_record', &)
      loaded
    end

    it 'checks a long note once and loads only the requested fragment on each fresh look' do
      fragments = note_parts
      expect(fragments.size).to be > 1
      native_endpoint
      allow(TextProcessingService).to receive(:new).and_call_original
      loads = fragment_loads { expect(write(*fragments)).to match_array(fragments.map(&:id)) }
      expect(transfers.size).to eq(fragments.size)
      expect(TextProcessingService).to have_received(:new).with(long_note.plain_text_version).once
      expect(loads).to be <= 5 * fragments.size
    end

    it 'keeps fragment loads linear during a build with one prediction per fragment' do
      fragments = note_parts
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      native_endpoint
      scan_batches_apart
      loads = fragment_loads { build_up(order) }
      expect(stored(order.target_generation_id).keys).to match_array(fragments.map(&:id))
      expect(loads).to be <= 5 * fragments.size
    end

    it 'rejects the answer and stops sending if another fragment changes without a new timestamp or version token' do
      fragments = note_parts
      native_endpoint do
        Fragment.where(id: fragments.last.id).update_all(plain_text_content: 'changed') if transfers.one?
        0
      end
      scan_batches_apart
      expect(write(*fragments)).to be_empty
      expect(transfers.size).to eq(1)
      expect(filed(current)).to be_empty
    end

    it 'puts work off while there is no token, with nothing sent and nothing reserved' do
      parts
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      on_transfer(minting: no_token) { raise 'a text left' }
      refused(:not_sent, described_class::Deferred) { write(*parts) }
      refused(:not_sent, described_class::Deferred) { build_up(order) }
      expect([mints, transfers]).to eq([2, []])
      expect(pending).to have_attributes(state: 'building', inflight_batch: nil, reserved_units: 0)

      sent = native_endpoint
      build_up(pending)
      expect(sent.to_a.flatten).to eq(built.map(&:plain_text_content))
      expect(stored(order.target_generation_id).size).to eq(3)
    end

    it 'can retry an unsent build when the first settlement after a token timeout loses its lock' do
      ticket_text('one')
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      on_transfer(minting: no_token) { raise 'a text left' }
      settlements = 0
      allow(described_class::Barrier).to receive(:share).and_wrap_original do |original, *ids|
        raise ActiveRecord::LockWaitTimeout, 'synthetic' if mints.positive? && (settlements += 1) == 1

        original.call(*ids)
      end

      GenerationWork.build(order)
      work(take(GenerationWork).sole)
      expect([mints, transfers, messages.size]).to eq([1, [], 1])
      expect(pending.inflight_batch).to be_nil

      sent = native_endpoint
      work_off
      expect(sent.to_a).to eq([['one']])
      expect(filed(order.target_generation_id)).to eq([hash_of('one')])
    end

    # The exchange of a token takes a while, and it carries no text.
    it 'gives a reservation back when the permission goes while the token is on its way' do
      parts
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      withdrawing = lambda do
        authority.allow_delivery = false
        { access_token: wire.key('late'), token_type: 'Bearer', expires_in: 3600 }
      end
      on_transfer(minting: withdrawing) { raise 'a text left' }
      refused(:transport_disabled) { build_up(order) }
      expect([mints, transfers]).to eq([1, []])
      expect(pending).to have_attributes(state: 'building', inflight_batch: nil, reserved_units: 0)

      authority.allow_delivery = true
      sent = native_endpoint
      build_up(pending)
      expect(sent.to_a.flatten).to eq(built.map(&:plain_text_content))
    end

    { during_request: 'during the request', after_commit: 'after commit' }.each do |move, timing|
      it "resumes the automatic build retry after a move #{timing} left the first text without a vector" do
        notes = %w[one two].map { |text| note_text(text) }.sort_by(&:fragmentable_id)
        next_project = create(:project, organisation: org)
        order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
        relocate = -> { Note.where(id: notes.first.fragmentable_id).update_all(project_id: next_project.id) }
        minting = lambda do
          relocate.call if move == :after_commit && mints == 2
          raise Net::ReadTimeout if [2, 3].include?(mints)

          { access_token: wire.key('short'), token_type: 'Bearer', expires_in: 1 }
        end
        sent = native_endpoint(minting:) do
          relocate.call if move == :during_request && transfers.one?
          0
        end

        GenerationWork.build(order)
        original = take(GenerationWork).sole
        work(original)
        expect(sent.to_a.flatten).to eq([notes.first.plain_text_content])
        expect(filed(order.target_generation_id)).to be_empty

        # Run the automatic retries on their own, without the work of the move.
        2.times do
          retrying = take(GenerationWork).find { |entry| entry['job_id'] == original['job_id'] }
          work(retrying)
        end
        expect(sent.to_a.flatten).to eq(notes.map(&:plain_text_content))
        expect(filed(order.target_generation_id)).to eq([hash_of(notes.last.plain_text_content)])

        GenerationWork.build(order)
        work(take(GenerationWork).sole)
        expect(sent.to_a.last).to eq(sent.to_a.first)
        expect(filed(order.target_generation_id)).to match_array(%w[one two].map { |text| hash_of(text) })
      end
    end

    it 'gives a build back at the text it had no token for, and goes on there' do
      parts
      order = start(approve(kind: 'selection', package_id: publish('vectors-second').id))
      bodies = sent_bodies
      given = 0
      # Each token ends at once, so every text needs one. The second is refused.
      minting = lambda do
        given += 1
        raise Net::ReadTimeout if given == 2

        { access_token: wire.key('short'), token_type: 'Bearer', expires_in: 1 }
      end
      on_transfer(minting:) { native_answer(0) }
      refused(:not_sent, described_class::Deferred) { build_up(order) }
      expect(stored(order.target_generation_id).keys).to eq([built.first.id])
      expect(pending.inflight_batch).to be_nil
      build_up(pending)
      expect(bodies.flat_map { |body| texts_of(body) }).to eq(built.map(&:plain_text_content))
    end

    it 'gives the queue back what was not sent, and nothing that was' do
      note = save_note('Words of a note.')
      attempts = 0
      on_transfer(minting: -> { (attempts += 1) == 1 ? raise(Net::ReadTimeout) : { access_token: wire.key('late'), token_type: 'Bearer', expires_in: 3600 } }) { native_answer(0) }
      work(take(GenerationWork).sole)
      expect([transfers.size, stored(current)]).to eq([0, {}])
      expect(messages.size).to eq(1)
      work_off
      expect(transfers).to eq([native.request('late')])
      expect(filed(current)).to eq([hash_of(Note.find(note.id).plain_text_version)])
      expect(queued).to eq([])
    end

    it 'resumes a queued note at the first unsent fragment after a token timeout' do
      note = long_note
      short_token = { access_token: wire.key('short'), token_type: 'Bearer', expires_in: 1 }
      sent = native_endpoint(minting: -> { mints == 2 ? raise(Net::ReadTimeout) : short_token })
      work(take(GenerationWork).sole)
      fragments = note.fragments.order(:id).pluck(:plain_text_content)
      expect(fragments.size).to be > 1
      expect(sent.to_a.flatten).to eq(fragments.first(1))
      expect(messages.size).to eq(1)

      work_off
      expect(sent.to_a.flatten).to eq(fragments)
      expect(filed(current)).to match_array(fragments.map { |text| hash_of(text) })
    end

    it 'never resends a discarded fragment when a later token timeout defers the rest of the note' do
      note = long_note
      next_project = create(:project, organisation: org)
      short_token = { access_token: wire.key('short'), token_type: 'Bearer', expires_in: 1 }
      sent = native_endpoint(minting: -> { [2, 3].include?(mints) ? raise(Net::ReadTimeout) : short_token }) do
        Note.where(id: note.id).update_all(project_id: next_project.id) if transfers.one?
        0
      end
      original = take(GenerationWork).sole
      work(original)
      fragments = note.fragments.order(:id).pluck(:plain_text_content)
      expect(fragments.size).to be > 1
      expect(sent.to_a.flatten).to eq(fragments.first(1))
      expect(filed(current)).to be_empty

      retrying, moved = take(GenerationWork).partition { |entry| entry['job_id'] == original['job_id'] }
      work(retrying.sole)
      expect(sent.to_a.flatten).to eq(fragments.first(1))
      work(take(GenerationWork).sole)
      expect(sent.to_a.flatten).to eq(fragments)
      expect(filed(current)).to match_array(fragments.drop(1).map { |text| hash_of(text) })
      expect(note.reload.embeddings_creation_flag).to be_nil

      work(moved.sole)
      expect(filed(current)).to match_array(fragments.map { |text| hash_of(text) })
      expect(note.reload.embeddings_creation_flag).to be(true)
    end

    it 'keeps the first vector without retrying a queued note after an unanswered second request' do
      note = long_note
      bodies = sent_bodies
      on_transfer { bodies.size == 2 ? raise(Net::ReadTimeout) : native_answer(0) }
      work(take(GenerationWork).sole)
      expect(bodies.size).to eq(2)
      expect(filed(current)).to eq([hash_of(note.fragments.order(:id).first.plain_text_content)])
      expect(messages).to be_empty
    end

    it 'answers a search with the error the readers know when there is no token' do
      on_transfer(minting: no_token) { raise 'a text left' }
      expect { ask }.to raise_error(Lalabase::Llm::Provider::Error, 'Semantic search did not answer') { |error| expect(error.cause).to be_nil }
      expect(transfers).to eq([])
    end
  end
end
