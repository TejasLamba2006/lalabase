# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'

# One organisation on its way from the first index to the next one and back.
# At every stop somebody saves a note and somebody searches, both the way the
# application does it, and the status is read beside them.
RSpec.describe 'The way from one generation to the next', :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  # Each model turns the notes to a side of its own, so a hit tells which index
  # answered. The question itself points straight ahead for both.
  let(:sides) { { 'first' => 10, 'second' => 30 } }
  let(:second) { publish('second') }
  let(:sent) { [] }
  let(:saved_texts) { [] }

  before do
    scan_batches_apart
    texts = endpoint { |text| text == 'harbour' ? 0 : sides.fetch(wire.calls.last[3]) }
    answer = wire.on_request
    wire.on_request = ->(call) { answer.call(call).tap { sent << [call[3], *texts.last] } }
  end

  def save(text = "Harbour #{saved_texts.size}")
    save_note(text)
    saved_texts << text
    text
  end

  # The models of the generations that hold the text.
  def holders(text)
    db.select_values(<<~SQL.squish).tap { next_operation }
      SELECT g.embedding_model FROM embedding_vectors v JOIN embedding_generations g ON g.id = v.generation_id
       WHERE v.source_hash = #{db.quote(hash_of(text))} ORDER BY 1
    SQL
  end

  # Whose vectors answer, and whether the words alone find every note.
  def answering
    next_operation
    results = PowerSearchService.new('harbour', org, nil, admin, search_index: index).execute
    expect(results.size).to eq(saved_texts.size)
    degrees = results.pluck(:similarity).reject(&:zero?).map { |similarity| (Math.acos(similarity) * 180 / Math::PI).round }
    degrees.uniq.map { |side| sides.key(side) }
  end

  def shown
    next_operation
    report = lifecycle.status
    [report.current&.model, report.approved&.model, report.proposal[:model], report.action, report.blocked.compact]
  end

  # Who answers a search, who gets a saved note, and what the status says.
  def stop
    text = save
    work_off
    [answering, holders(text), shown]
  end

  def build(order)
    next_operation
    Embeddings::Lifecycle::Build.call(organisation_id: org.id, authority:, place: Embeddings::Lifecycle::Place.for(order))
  end

  def choose(package)
    next_operation
    org.update!(ai_package: package)
  end

  it 'keeps the reader until the handover, sends the writer ahead, and takes nothing over by itself' do
    expect(stop).to eq([[], [], [nil, nil, 'first', :initial, { reader: :local, writer: :no_activation, build: :not_started }]])

    first = start(approve)
    expect(stop).to eq([[], ['first'], [nil, 'first', 'first', :ready, { reader: :local }]])
    first = complete(ready(build(first)))
    expect(stop).to eq([['first'], ['first'], ['first', nil, 'first', :none, { build: :not_started }]])

    choose(second)
    expect(stop).to eq([['first'], ['first'], ['first', nil, 'second', :review, { build: :not_started }]])
    approved = approve(kind: 'selection', package_id: second.id)
    expect(stop).to eq([['first'], ['first'], ['first', 'second', 'second', :start, { build: :not_started }]])

    late = save
    left_over = take(GenerationWork)
    expect(left_over).not_to be_empty
    building = start(approved)
    expect(stop).to eq([['first'], ['second'], ['first', 'second', 'second', :ready, {}]])
    paused = step(:pause, building, reason: 'operator')
    expect(stop).to eq([['first'], [], ['first', 'second', 'second', :resume, { writer: :paused, build: :paused }]])
    resumed = step(:resume, paused)
    expect(stop).to eq([['first'], ['second'], ['first', 'second', 'second', :ready, {}]])

    prepared = ready(build(resumed))
    expect(saved_texts.map { |text| holders(text) }).to all(include('second'))
    expect(stop).to eq([['first'], ['second'], ['first', 'second', 'second', :complete, {}]])
    unseen = note_text('Nobody passed this on')
    expect_refusal(:incomplete) { complete(prepared) }
    expect(shown).to eq(['first', 'second', 'second', :complete, {}])
    completed = complete(ready(build(step(:resume, prepared))))
    expect(filed(completed.target_generation_id)).to include(hash_of(unseen.plain_text_content))
    unseen.destroy!
    expect(stop).to eq([['second'], ['second'], ['second', nil, 'second', :none, { build: :not_started }]])

    sent.clear
    left_over.each { |entry| work(entry) }
    expect([sent, holders(late)]).to eq([[], ['second']])
    expect(lifecycle.resolve.activation_id).to eq(completed.id)
    expect(completed.id).not_to eq(first.id)
  end

  it 'goes back by a new activation of the former generation, and builds only what that one lacks' do
    first = activate
    stop
    completed = complete(ready(build(start(approve(kind: 'selection', package_id: second.id)))))
    choose(second)
    expect(stop).to eq([['second'], ['second'], ['second', nil, 'second', :none, { build: :not_started }]])
    known, missed = saved_texts

    choose(package)
    back = start(approve(**returning(first)))
    expect(stop).to eq([['second'], [], ['second', 'first', 'first', :ready, { writer: :activation_only, build: :activation_only }]])
    expect_refusal(:incomplete) { ready(back) }
    step(:abort, back, reason: 'source')
    expect(stop).to eq([['second'], [], ['second', nil, 'first', :review, { writer: :gap, build: :not_started }]])

    sent.clear
    delta = start(approve(**returning(first, scope: 'delta')))
    restored = complete(ready(build(delta)))
    expect(sent.map(&:first).uniq).to eq(['first'])
    expect(sent.flat_map { |_model, *texts| texts }).to match_array(saved_texts - [known])
    expect(holders(missed)).to eq(%w[first second])
    expect(restored).to have_attributes(target_generation_id: first.target_generation_id)
    expect([first.id, completed.id]).not_to include(restored.id)
    expect(stop).to eq([['first'], ['first'], ['first', nil, 'first', :none, { build: :not_started }]])
  end

  it 'falls back to the words while the former source may not be used any more' do
    activate
    stop
    order = start(approve(kind: 'selection', package_id: second.id, keep_source: false))
    expect(stop).to eq([[], ['second'], %w[first second first] + [:ready, { reader: :source_withdrawn }]])
    step(:abort, order, reason: 'source')
    expect(stop).to eq([['first'], ['first'], ['first', nil, 'first', :none, { build: :not_started }]])
  end
end
