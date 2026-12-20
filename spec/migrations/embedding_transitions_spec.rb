# frozen_string_literal: true

require 'rails_helper'
require_relative 'embedding_schema_helpers'

RSpec.describe 'Embedding transitions', :ci_guard, :real_transactions do
  include EmbeddingSchemaHelpers

  let(:org) { create(:organisation, :ai_disabled) }
  let(:other) { create(:organisation, :ai_disabled) }

  def approval
    { package_id: nil, scope: 'full', unit: 'credits', estimated_units: 8, price_basis: SecureRandom.uuid, keep_source: true }
  end

  def approve(owner, target, **attributes)
    insert_row(:embedding_transitions, organisation_id: owner.id, target_generation_id: target,
                                       kind: 'initial', approver_kind: 'operator', approved_by_id: SecureRandom.uuid,
                                       approval:, limit_units: 10, approved_at: Time.current, **attributes)
  end

  def change(id, **attributes)
    assignments = attributes.map { |key, value| "#{key} = #{db.quote(value.is_a?(Hash) ? value.to_json : value)}" }
    db.execute("UPDATE embedding_transitions SET #{assignments.join(', ')} WHERE id = '#{id}'")
  end

  def ready(id)
    change(id, state: 'building', attempt: 1)
    change(id, state: 'ready')
  end

  def complete_switch(id, from: nil)
    db.transaction do
      change(from, superseded_by_id: id) if from
      change(id, state: 'completed', finished_at: Time.current)
    end
  end

  def activate(owner, target, from: nil, **attributes)
    id = approve(owner, target, from_activation_id: from, **attributes)
    ready(id)
    complete_switch(id, from:)
    id
  end

  def current
    db.select_values("SELECT id FROM embedding_transitions WHERE state = 'completed' AND superseded_by_id IS NULL")
  end

  it 'enforces both partial unique indexes on the organisation alone' do
    indexes = db.indexes(:embedding_transitions).index_by(&:name)
    open_index = indexes.fetch('embedding_transitions_one_open')
    current_index = indexes.fetch('embedding_transitions_one_current')
    [open_index, current_index].each do |index|
      expect(index.unique).to be(true)
      expect(index.columns).to eq(%w[organisation_id])
    end
    expect(open_index.where.scan(/'([^']+)'/).flatten).to contain_exactly('approved', 'building', 'paused', 'ready')
    expect(current_index.where.gsub(/::text|[()]/, '')).to eq("state = 'completed' AND superseded_by_id IS NULL")
  end

  it 'retains a cutover, a selection, a manual switch and a new activation on rollback across both switches' do
    target = generation(org)
    first = activate(org, target, kind: 'cutover')
    second = activate(org, generation(org), from: first, kind: 'selection')
    third = activate(org, generation(org), from: second, kind: 'operator')
    restored = activate(org, target, from: third, kind: 'rollback', restore_activation_id: first)
    expect(current).to eq([restored])
    expect(restored).not_to eq(first)
    expect(db.select_rows('SELECT id, superseded_by_id FROM embedding_transitions'))
      .to contain_exactly([first, second], [second, third], [third, restored], [restored, nil])
    rejects { change(first, superseded_by_id: third) }
    rejects { change(restored, state: 'building', finished_at: nil) }
    rejects { db.execute('DELETE FROM embedding_transitions') }
  end

  it 'requires a real approval, freezes it and permits only valid steps with increasing attempt numbers' do
    target = generation(org)
    rejects { approve(org, target, state: 'completed', finished_at: Time.current) }
    rejects { approve(org, target, approval: approval.merge(estimated_units: 11)) }
    rejects { approve(org, target, approval: approval.merge(extra: 'unapproved')) }
    rejects { approve(org, target, kind: 'operator') }
    id = approve(org, target)
    rejects { change(id, approval: approval) }
    rejects { change(id, approved_by_id: SecureRandom.uuid) }
    rejects { change(id, target_generation_id: generation(org)) }
    rejects { change(id, state: 'ready') }
    rejects { change(id, state: 'building') }
    ready(id)
    rejects { change(id, state: 'building', attempt: 1) }
    change(id, state: 'building', attempt: 2)
    change(id, state: 'aborted', reason: 'operator', finished_at: Time.current)
    rejects { change(id, state: 'approved', reason: nil, finished_at: nil) }
    expect(current).to be_empty
    expect(activate(org, generation(org))).to be_present
  end

  it 'accepts each approver kind, scope, unit and reason, and an estimate exactly at the limit' do
    reasons = %w[operator budget quota access source provider interrupted]
    terms = %w[full delta activate].product(%w[credits micro_eur]).cycle
    reasons.each_with_index do |reason, index|
      scope, unit = terms.next
      id = approve(org, generation(org), approver_kind: index.even? ? 'user' : 'operator',
                                         approval: approval.merge(scope:, unit:, package_id: SecureRandom.uuid,
                                                                  estimated_units: 10))
      change(id, state: 'building', attempt: 1)
      change(id, state: 'paused', reason:)
      change(id, state: 'aborted', finished_at: Time.current)
    end
    expect(db.select_values('SELECT DISTINCT reason FROM embedding_transitions')).to match_array(reasons)
    expect(db.select_values('SELECT DISTINCT approver_kind FROM embedding_transitions')).to contain_exactly('user', 'operator')
  end

  it 'rejects an unknown approver kind, scope, unit or reason, and a package or estimate of the wrong form' do
    target = generation(org)
    rejects { approve(org, target, approver_kind: 'admin') }
    [{ scope: 'partial' }, { unit: 'eur' }, { package_id: 'basic' }, { estimated_units: 1.5 },
     { estimated_units: '8' }, { keep_source: 'yes' }].each do |invalid|
      rejects { approve(org, target, approval: approval.merge(invalid)) }
    end
    id = approve(org, target)
    change(id, state: 'building', attempt: 1)
    rejects { change(id, state: 'paused', reason: 'tired') }
  end

  it 'refuses the steps the state machine does not name' do
    id = approve(org, generation(org))
    rejects { change(id, state: 'paused', reason: 'operator') }
    change(id, state: 'building', attempt: 1)
    rejects { change(id, state: 'completed', finished_at: Time.current) }
    change(id, state: 'paused', reason: 'operator')
    rejects { change(id, state: 'ready', reason: nil) }
    expect(db.select_value("SELECT state FROM embedding_transitions WHERE id = '#{id}'")).to eq('paused')
  end

  it 'holds one approval per generation outside rollbacks, an aborted one included' do
    target = generation(org)
    id = approve(org, target)
    change(id, state: 'aborted', reason: 'operator', finished_at: Time.current)
    rejects(ActiveRecord::RecordNotUnique) { approve(org, target) }
    expect(approve(org, generation(org))).to be_present
  end

  it 'limits a single outstanding batch to the immutable approved budget, including after a pause' do
    id = approve(org, generation(org))
    batch = { id: SecureRandom.uuid, reference: SecureRandom.uuid, attempt: 1, units: 7 }
    change(id, state: 'building', attempt: 1)
    rejects { change(id, limit_units: 20) }
    rejects { change(id, reserved_units: 7) }
    rejects { change(id, reserved_units: 7, inflight_batch: batch.merge(attempt: 0)) }
    rejects { change(id, reserved_units: 6, inflight_batch: batch) }
    change(id, reserved_units: 7, inflight_batch: batch)
    rejects { change(id, inflight_batch: batch.merge(id: SecureRandom.uuid)) }
    rejects { change(id, state: 'ready') }
    change(id, state: 'paused', reason: 'interrupted')
    rejects { change(id, state: 'building', reason: nil, attempt: 2) }
    change(id, inflight_batch: nil)
    rejects { change(id, reserved_units: 0) }
    change(id, state: 'building', reason: nil, attempt: 2)
    next_batch = batch.merge(id: SecureRandom.uuid, attempt: 2)
    rejects { change(id, reserved_units: 14, inflight_batch: next_batch) }
    change(id, reserved_units: 10, inflight_batch: next_batch.merge(units: 3))
    change(id, inflight_batch: nil)
    change(id, state: 'ready')
    complete_switch(id)
    expect(current).to eq([id])
  end

  it 'can reconcile an interrupted batch after abort without reopening it or refunding its reservation' do
    id = approve(org, generation(org))
    batch = { id: SecureRandom.uuid, reference: SecureRandom.uuid, attempt: 1, units: 7 }
    change(id, state: 'building', attempt: 1)
    change(id, reserved_units: 7, inflight_batch: batch)
    change(id, state: 'aborted', reason: 'operator', finished_at: Time.current)
    rejects { change(id, inflight_batch: nil, reserved_units: 0) }
    rejects { change(id, inflight_batch: nil, state: 'building', reason: nil, finished_at: nil) }
    change(id, inflight_batch: nil)
    rejects { change(id, inflight_batch: batch) }
    expect(db.select_rows('SELECT state, reserved_units, inflight_batch FROM embedding_transitions')).to eq([['aborted', 7, nil]])
  end

  it 'rejects cross-tenant references, stale predecessors and rollbacks without a matching past activation' do
    foreign_target = generation(other)
    foreign = activate(other, foreign_target)
    target = generation(org)
    rejects(ActiveRecord::InvalidForeignKey) { approve(org, foreign_target) }
    first = activate(org, target)
    rejects { approve(org, generation(org), from_activation_id: foreign, kind: 'selection') }
    rejects(ActiveRecord::InvalidForeignKey) { change(first, superseded_by_id: foreign) }
    second = activate(org, generation(org), from: first, kind: 'operator')
    rejects { approve(org, generation(org), from_activation_id: first, kind: 'selection') }
    rejects { approve(org, target, from_activation_id: second, kind: 'rollback', restore_activation_id: foreign) }
    rejects { approve(org, generation(org), from_activation_id: second, kind: 'rollback', restore_activation_id: first) }
    expect(current).to contain_exactly(second, foreign)
  end

  it 'cannot retire an activation without completing the matching successor in the same commit' do
    first = activate(org, generation(org))
    second = approve(org, generation(org), kind: 'selection', from_activation_id: first)
    ready(second)
    rejects do
      change(first, superseded_by_id: second)
      db.execute('SET CONSTRAINTS embedding_transition_handoff IMMEDIATE')
    end
    rejects { complete_switch(second) }
    expect(current).to eq([first])
    complete_switch(second, from: first)
    expect(current).to eq([second])
  end

  it 'serializes competing approvals for different generations' do
    first = generation(org)
    second = generation(org)
    thread = pid = nil
    db.transaction do
      approve(org, first)
      thread, pid = in_thread(:contender, answering: ActiveRecord::RecordNotUnique) { approve(org, second) }
      expect(waiting_for_lock?(pid)).to be(true)
    end
    expect(values_of(thread).sole).to be_a(ActiveRecord::RecordNotUnique)
  ensure
    stop([thread], [pid], nil)
  end

  it 'cannot queue a second initial build while the first activation is committing' do
    id = approve(org, generation(org))
    ready(id)
    target = generation(org)
    thread = pid = nil
    db.transaction do
      complete_switch(id)
      thread, pid = in_thread(:contender, answering: ActiveRecord::RecordNotUnique) { approve(org, target) }
      expect(waiting_for_lock?(pid)).to be(true)
    end
    expect(values_of(thread).sole).to be_a(ActiveRecord::RecordNotUnique)
    expect(db.select_values('SELECT id FROM embedding_transitions')).to eq([id])
  ensure
    stop([thread], [pid], nil)
  end

  it 'rejects a concurrent second completion of the same handoff' do
    first = activate(org, generation(org))
    second = approve(org, generation(org), kind: 'operator', from_activation_id: first)
    ready(second)
    thread = pid = nil
    db.transaction do
      complete_switch(second, from: first)
      thread, pid = in_thread(:contender, answering: ActiveRecord::StatementInvalid) { complete_switch(second, from: first) }
      expect(waiting_for_lock?(pid)).to be(true)
    end
    expect(values_of(thread).sole.cause).to be_a(PG::CheckViolation)
    expect(current).to eq([second])
  ensure
    stop([thread], [pid], nil)
  end

  it 'preserves history until the organisation itself is removed' do
    owner = Organisation.new(id: insert_row(:organisations, created_at: Time.current, updated_at: Time.current))
    first = activate(owner, generation(owner))
    activate(owner, generation(owner), kind: 'operator', from: first)
    db.execute("DELETE FROM organisations WHERE id = '#{owner.id}'")
    %w[embedding_transitions embedding_generations].each do |table|
      expect(db.select_value("SELECT count(*) FROM #{table} WHERE organisation_id = '#{owner.id}'")).to be_zero
    end
  end
end
