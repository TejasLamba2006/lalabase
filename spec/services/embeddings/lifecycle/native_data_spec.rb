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

  describe 'one prediction per text' do
    include_context 'native access', 'google'

    let!(:activation) { activate }
    let(:current) { activation.target_generation_id }
    let(:parts) { %w[one two three].map { |text| ticket_text(text) }.sort_by(&:id) }
    let(:texts) { parts.map(&:plain_text_content) }
    # The order in which a build takes them: by owner.
    let(:built) { parts.sort_by { |part| [part.fragmentable_id, part.id] } }
    let(:no_token) { -> { raise Net::ReadTimeout, wire.service_account } }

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

    it 'answers a search with the error the readers know when there is no token' do
      on_transfer(minting: no_token) { raise 'a text left' }
      expect { ask }.to raise_error(Lalabase::Llm::Provider::Error, 'Semantic search did not answer') { |error| expect(error.cause).to be_nil }
      expect(transfers).to eq([])
    end
  end
end
