# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  include_context 'generation lifecycle'

  # Hold the first command inside its transaction. Even before the first
  # generation exists, the second command must wait: for the organisation
  # behind an ordinary command, for the tenant lock in front of the
  # organisation behind a handover.
  def race(first:, second:, handover: false)
    held = Queue.new
    release = Queue.new
    handover ? hold(described_class::Barrier, :exclude, :first, held, release) : hold(authority, :authorize!, :first, held, release)

    leader, leader_pid = in_thread(:first, &first)
    Timeout.timeout(10) { held.pop }
    contender, contender_pid = in_thread(:second, answering: described_class::Refused, &second)
    expect(contender_pid).not_to eq(leader_pid)
    # pg_stat_activity truncates this long column list before the FROM clause.
    expect(waiting_statement(contender_pid)).to start_with(handover ? 'SELECT pg_advisory_xact_lock' : 'SELECT "organisations".')

    release << true
    committed, refused = values_of(leader, contender)
    expect(refused).to be_a(described_class::Refused)
    committed
  ensure
    stop([leader, contender], [leader_pid, contender_pid], release)
  end

  # Observe the actual committed history and any unclaimed generations on
  # the example's own connection, after both commands have returned.
  def committed_history
    sql = <<~SQL
      SELECT t.id, t.state, t.superseded_by_id, g.id
      FROM embedding_generations g
      LEFT JOIN embedding_transitions t
        ON t.organisation_id = g.organisation_id AND t.target_generation_id = g.id
      WHERE g.organisation_id = ?
    SQL
    ApplicationRecord.connection.select_rows(ApplicationRecord.sanitize_sql_array([sql, org.id]))
  end

  it 'accepts just one of two different approvals before the first activation' do
    first = preview(kind: 'initial')
    second = preview(kind: 'initial', package_id: publish('other').id)
    winner = race(first: -> { lifecycle.approve(offer: first, actor: admin) },
                  second: -> { lifecycle.approve(offer: second, actor: admin) })

    expect(winner.id).to eq(first.id)
    expect(lifecycle.resolve.order).to eq(winner)
    expect(committed_history).to eq([[first.id, 'approved', nil, winner.target_generation_id]])
  end

  it 'rejects a second initial order after waiting for the first activation to commit' do
    first = preview(kind: 'initial')
    second = preview(kind: 'initial', package_id: publish('other').id)
    order = ready(start(lifecycle.approve(offer: first, actor: admin)))
    race(first: -> { complete(order) }, second: -> { lifecycle.approve(offer: second, actor: admin) }, handover: true)

    decision = lifecycle.resolve
    expect(decision.activation_id).to eq(order.id)
    expect(decision.order).to be_nil
    expect(committed_history).to eq([[order.id, 'completed', nil, order.target_generation_id]])
  end

  it 'commits both halves of a handoff once when two completions race' do
    previous = activate
    offer = preview(kind: 'selection', package_id: publish('other').id)
    order = ready(start(lifecycle.approve(offer:, actor: admin)))
    race(first: -> { complete(order) }, second: -> { complete(order) }, handover: true)

    decision = lifecycle.resolve
    expect(decision.activation_id).to eq(order.id)
    expect(decision.order).to be_nil
    expect(committed_history).to contain_exactly([previous.id, 'completed', order.id, previous.target_generation_id],
                                                 [order.id, 'completed', nil, order.target_generation_id])
  end
end
