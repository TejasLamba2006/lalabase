# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# Two connections and real commits: a change of a source against the final
# check with its handover.
RSpec.describe Embeddings::SourceChanges, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation data'

  let(:barrier) { Embeddings::Lifecycle::Barrier }
  let(:capability) { create(:project_capability, project:, description: 'Can do') }
  let(:participant) do
    Class.new(Embeddings::Lifecycle::Participant) { def deliver(*) = nil }.new(authority:)
  end
  let(:order) { start(approve) }
  let(:filled) do
    store_vector(capability, direction(0), generation_id: order.target_generation_id)
    ready(order).tap { |prepared| attest_inventory(prepared, :complete) }
  end

  def described = Embeddings::SourceChanges

  def vectors
    db.select_value("SELECT COUNT(*) FROM embedding_vectors WHERE organisation_id = #{db.quote(org.id)}")
  end

  # Runs `first` up to the lock and holds it there, then `second`. Answers the
  # statement `second` waited in, nil when it had to wait for nothing, and what
  # both came back with.
  def race(first:, second:, exclusive:, waits: true)
    held = Queue.new
    release = Queue.new
    hold(barrier, exclusive ? :exclude : :share, :first, held, release)
    leader, leader_pid = in_thread(:first, tenant: org, answering: Embeddings::Lifecycle::Refused, &first)
    Timeout.timeout(20) { held.pop }
    follower, follower_pid = in_thread(:second, tenant: org, answering: Embeddings::Lifecycle::Refused, &second)
    if waits
      statement = waiting_statement(follower_pid)
    else
      expect(ended?(follower, within: 20)).to be(true)
    end
    release << true
    [statement, *values_of(leader, follower)]
  ensure
    stop([leader, follower], [leader_pid, follower_pid], release)
  end

  def change(&) = -> { described.with(participant, &) }

  def handover(prepared) = -> { lifecycle.execute(:complete, order: prepared, actor: admin) }

  it 'refuses the handover when a source changed while it waited' do
    prepared = filled
    waited, _, refused = race(first: change { ProjectCapability.find(capability.id).update!(description: 'Can do more') },
                              second: handover(prepared), exclusive: false)
    expect(waited).to start_with('SELECT pg_advisory_xact_lock(')
    expect(refused).to be_a(Embeddings::Lifecycle::Refused)
    expect(refused.reason).to eq(:drift)
    expect(vectors).to eq(0)
    expect(lifecycle.resolve).to have_attributes(activation_id: nil, reader: have_attributes(generation_id: nil))
  end

  it 'refuses the handover of an empty stock when the first source arrives' do
    project
    prepared = ready(order).tap { |empty| attest_inventory(empty, :complete) }
    row = build(:project_capability, project:, organisation: org, description: 'First').attributes.except('id', 'embedding', 'created_at', 'updated_at')
    waited, _, refused = race(first: change { ProjectCapability.insert_all([row]) }, second: handover(prepared), exclusive: false)
    expect(waited).to start_with('SELECT pg_advisory_xact_lock(')
    expect(refused).to be_a(Embeddings::Lifecycle::Refused)
    expect(lifecycle.resolve.activation_id).to be_nil
  end

  it 'lets a change wait for the handover, and then takes its vector out of what serves' do
    prepared = filled
    waited, completed, = race(first: handover(prepared), exclusive: true,
                              second: change { ProjectCapability.where(id: capability.id).delete_all })
    expect(waited).to start_with('SELECT pg_advisory_xact_lock_shared(')
    expect(completed.state).to eq('completed')
    expect(lifecycle.resolve.activation_id).to eq(prepared.id)
    expect(vectors).to eq(0)
  end

  it 'holds up no change of another organisation' do
    foreign = create(:organisation)
    theirs = ActsAsTenant.with_tenant(foreign) { create(:project_capability, project: create(:project, organisation: foreign)) }
    prepared = filled
    abroad = -> { ActsAsTenant.with_tenant(foreign) { described.with(participant) { ProjectCapability.where(id: theirs.id).delete_all } } }
    _, completed, = race(first: handover(prepared), second: abroad, exclusive: true, waits: false)
    expect(completed.state).to eq('completed')
    expect(ProjectCapability.unscoped.exists?(theirs.id)).to be(false)
  end

  it 'holds up no other change of the same organisation' do
    note = create(:note, organisation: org, project:)
    capability
    race(first: change { ProjectCapability.where(id: capability.id).delete_all }, exclusive: false, waits: false,
         second: change { Note.where(id: note.id).update_all(create_embeddings: false) })
    expect(ProjectCapability.count).to eq(0)
    expect(note.reload.create_embeddings).to be(false)
  end

  it 'takes the lock in front of the row an actor locks first' do
    meeting = create(:meeting, organisation: org, project:, creator: admin, create_embeddings: true)
    target = create(:project, organisation: org)
    prepared = filled
    moving = change { Actors::MoveMeeting.call(meeting:, target_project: target, current_user: admin) }
    waited, completed, moved = race(first: handover(prepared), second: moving, exclusive: true)
    expect(waited).to start_with('SELECT pg_advisory_xact_lock_shared(')
    expect(completed.state).to eq('completed')
    expect(moved.success?).to be(true)
    expect(meeting.reload.project_id).to eq(target.id)
  end

  it 'refuses the handover when the approved package changed while it waited for the package' do
    prepared = filled
    held = Queue.new
    release = Queue.new
    leader, leader_pid = in_thread(:first) do
      AiPackage.transaction do
        AiPackage.find(package.id).update!(embedding_model: 'changed')
        held << true
        release.pop
      end
    end
    Timeout.timeout(20) { held.pop }
    follower, follower_pid = in_thread(:second, answering: Embeddings::Lifecycle::Refused, &handover(prepared))
    expect(waiting_lock_kind(follower_pid)).to eq('transactionid')
    release << true
    _, refused = values_of(leader, follower)
    expect(refused).to be_a(Embeddings::Lifecycle::Refused)
    expect(lifecycle.resolve.activation_id).to be_nil
  ensure
    stop([leader, follower], [leader_pid, follower_pid], release)
  end
end
