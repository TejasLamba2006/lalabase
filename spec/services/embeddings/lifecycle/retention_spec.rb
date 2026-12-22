# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'

RSpec.describe Embeddings::Lifecycle::Retention, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  let!(:activation) { activate }
  let(:first) { activation.target_generation_id }
  let(:part) { note_text('one') }

  def discard(generation_id, of = lifecycle)
    next_operation
    of.discard(generation_id:)
  end

  def begin_with(model, **)
    start(approve(kind: 'selection', package_id: publish(model).id, **)).tap do |order|
      store_vector(part, direction(0), generation_id: order.target_generation_id)
    end
  end

  def switch(model) = complete(ready(begin_with(model)))

  def refused(reason, &)
    expect(&).to raise_error(Embeddings::Lifecycle::Refused) { |error| expect(error.reason).to eq(reason) }
  end

  # Generation id => rows, over all organisations.
  def held = db.select_rows('SELECT generation_id, COUNT(*) FROM embedding_vectors GROUP BY 1').to_h

  def history = db.select_rows('SELECT to_jsonb(t) - \'updated_at\' FROM embedding_transitions t ORDER BY id')

  it 'removes the vectors of a cancelled target, and those alone' do
    store_vector(part, direction(0), generation_id: first)
    cancelled = begin_with('second')
    step(:abort, cancelled, reason: 'operator')
    generations = counts
    before = history

    expect(discard(cancelled.target_generation_id)).to eq(1)
    expect(held).to eq(first => 1)
    expect([counts, history]).to eq([generations, before])
    expect(discard(cancelled.target_generation_id)).to eq(0)
    expect(enqueued_jobs).to eq([])
    # What was cancelled stays used up.
    refused(:stale) { step(:start, cancelled) }
  end

  it 'never touches what serves, what was approved or what a return needs' do
    store_vector(part, direction(0), generation_id: first)
    refused(:protected) { discard(first) }
    order = approve(kind: 'selection', package_id: publish('second').id)
    target = order.target_generation_id
    store_vector(part, direction(0), generation_id: target)
    refused(:protected) { discard(target) }
    building = start(order)
    refused(:protected) { discard(target) }
    building = step(:resume, step(:pause, building, reason: 'operator')).tap { refused(:protected) { discard(target) } }
    finished = ready(building)
    refused(:protected) { discard(target) }
    complete(finished)
    refused(:protected) { discard(target) }
    refused(:protected) { discard(first) }
    expect(held).to eq(first => 1, target => 1)
  end

  it 'keeps every generation of a way there and back' do
    store_vector(part, direction(0), generation_id: first)
    second = switch('second')
    third = switch('third')
    cancelled = begin_with('fourth')
    step(:abort, cancelled, reason: 'operator')
    again = complete(ready(start(approve(**returning(activation)))))
    expect(again).to have_attributes(target_generation_id: first)
    expect(again.id).not_to eq(activation.id)

    [first, second.target_generation_id, third.target_generation_id].each { |id| refused(:protected) { discard(id) } }
    expect(discard(cancelled.target_generation_id)).to eq(1)
    expect(held.values).to eq([1, 1, 1])
    answer_with(direction(0))
    expect(nearest(ask).map { |hit| hit.record.id }).to eq([part.id])
  end

  it 'waits until the last request of a cancelled order is settled' do
    order = begin_with('second')
    reserved = step(:reserve, order, units: 0)
    cancelled = step(:abort, reserved, reason: 'operator')
    refused(:unsettled) { discard(cancelled.target_generation_id) }
    step(:settle, cancelled, batch_id: cancelled.inflight_batch['id'])
    expect(discard(cancelled.target_generation_id)).to eq(1)
  end

  it 'asks for a permission of its own, for this organisation and this generation' do
    order = begin_with('second')
    step(:abort, order, reason: 'operator')
    target = order.target_generation_id
    refused(:unauthorized) { discard(target, Embeddings::Lifecycle.new(organisation_id: org.id)) }
    authority.denied = [:discard]
    refused(:unauthorized) { discard(target) }
    authority.denied = []
    other = create(:organisation)
    refused(:unauthorized) { discard(target, Embeddings::Lifecycle.new(organisation_id: other.id, authority:)) }
    refused(:missing_generation) { discard(target, Embeddings::Lifecycle.new(organisation_id: other.id, authority: GenerationGrants.new(other))) }
    [SecureRandom.uuid, nil, 'all'].each { |id| refused(:missing_generation) { discard(id) } }
    expect(held).to eq(target => 1)
  end

  it 'takes a larger stock in slices, asking again in front of each' do
    stub_const('Embeddings::Lifecycle::Retention::SLICE', 2)
    order = begin_with('second')
    target = order.target_generation_id
    4.times { |n| store_vector(note_text("more #{n}"), direction(0), generation_id: target) }
    step(:abort, order, reason: 'operator')
    seen = []
    allow(authority).to receive(:permission).and_wrap_original do |original, subject, action:|
      next_operation
      seen << [action, held[target].to_i]
      original.call(subject, action:)
    end
    expect(discard(target)).to eq(5)
    expect(seen).to eq([[:discard, 5], [:discard, 3], [:discard, 1]])
  end

  it 'is no way around a withdrawal, which takes every generation' do
    store_vector(part, direction(0), generation_id: first)
    switch('second')
    note = part.fragmentable
    taking_part { note.update!(create_embeddings: false) }
    expect(held).to eq({})
  end
end
