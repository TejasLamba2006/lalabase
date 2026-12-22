# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  include_context 'generation lifecycle'

  let(:project) { create(:project, organisation: org) }

  def active_ids
    db.select_values("SELECT id FROM embedding_transitions WHERE state = 'completed' AND superseded_by_id IS NULL")
  end

  # A change of a source inside its own transaction, held open after it took
  # part in the lock and wrote.
  def changing_a_source(organisation = org)
    held = Queue.new
    release = Queue.new
    thread, pid = in_thread(:change, tenant: organisation) do
      ApplicationRecord.transaction do
        described_class::Barrier.share(organisation.id)
        yield
        held << true
        release.pop
      end
    end
    Timeout.timeout(10) { held.pop }
    [thread, pid, release]
  end

  %i[ready complete].each do |action|
    it "lets #{action} wait for the first source of an empty stock and then refuses it" do
      order = start(approve)
      order = ready(order) if action == :complete
      attest_inventory(order, action)
      id = project.id
      change, change_pid, release = changing_a_source { create(:project_capability, project: Project.find(id)) }
      command, command_pid = in_thread(:command, answering: described_class::Refused) do
        lifecycle.execute(action, order:, actor: admin)
      end
      expect(waiting_lock_kind(command_pid)).to eq('advisory')
      release << true
      _, refused = values_of(change, command)
      expect(refused).to be_a(described_class::Refused)
      expect(refused.reason).to eq(:drift)
      expect(lifecycle.resolve.order).to eq(order)
      expect(active_ids).to be_empty
    ensure
      stop([change, command], [change_pid, command_pid], release)
    end
  end

  it 'gives up after a bounded wait and keeps the current activation' do
    previous = activate
    order = ready(start(approve(kind: 'selection', package_id: publish('second').id)))
    attest_inventory(order, :complete)
    stub_const("#{described_class}::Barrier::PATIENCE", '50ms')
    change, change_pid, release = changing_a_source { nil }
    expect_refusal(:conflict) { step(:complete, order) }
    expect(active_ids).to eq([previous.id])
    expect(lifecycle.resolve.order).to eq(order)
    release << true
    finish(change)
    expect(step(:complete, order).state).to eq('completed')
    expect(active_ids).to eq([order.id])
  ensure
    stop([change], [change_pid], release)
  end

  it 'does not wait for a change in another organisation' do
    order = start(approve)
    attest_inventory(order, :ready)
    other = create(:organisation)
    change, change_pid, release = changing_a_source(other) { nil }
    stub_const("#{described_class}::Barrier::PATIENCE", '50ms')
    expect(step(:ready, order).state).to eq('ready')
  ensure
    stop([change], [change_pid], release)
  end

  it 'takes every lock of a command in one order' do
    activate
    chosen = publish('second')
    offer = preview(kind: 'selection', package_id: chosen.id)
    statements = []
    observe = ->(*args) { statements << args.last.fetch(:sql) }
    next_operation
    ActiveSupport::Notifications.subscribed(observe, 'sql.active_record') { lifecycle.approve(offer:, actor: admin) }
    locks = statements.grep(/pg_advisory|\bFOR (?:NO KEY UPDATE|UPDATE|SHARE)\b/).map do |sql|
      sql[/pg_advisory\w+/] || sql[/FROM "(\w+)"/, 1]
    end
    expect(locks.chunk_while { |left, right| left == right }.map(&:first))
      .to eq(%w[pg_advisory_xact_lock_shared organisations ai_packages ai_package_tiers ai_credentials
                embedding_transitions users memberships roles])
  end

  # Stop a command where it stands alone, not in the rehearsal in front.
  def hold_final_check(held, release)
    allow(described_class::Completeness).to receive(:new).and_wrap_original do |original, **options|
      if current_run == :command && db.select_value('SHOW transaction_read_only') == 'off'
        held << true
        release.pop
      end
      original.call(**options)
    end
  end

  it 'keeps a shared access still during the final check without holding up another organisation' do
    other = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
    person = create(:user)
    grants = GenerationGrants.new(other).tap { |record| record.attest(package, credential.access_token, account:) }
    neighbour = described_class.new(organisation_id: other.id, authority: grants)
    offer = ActsAsTenant.with_tenant(other) do
      create(:membership, organisation: other, user: person, role: create(:admin_role, organisation: other))
      next_operation
      neighbour.preview(actor: person, kind: 'initial', package_id: package.id, tier_key: 'fast', keep_source: true, scope: 'full')
    end
    order = start(approve)
    attest_inventory(order, :ready)
    held = Queue.new
    release = Queue.new
    hold_final_check(held, release)
    command, command_pid = in_thread(:command) { lifecycle.execute(:ready, order:, actor: admin) }
    Timeout.timeout(10) { held.pop }

    edit, edit_pid = in_thread(:edit) { package.class.find(package.id).update_column(:embedding_model, 'edited') }
    expect(waiting_for_lock?(edit_pid)).to be(true)
    approval, approval_pid = in_thread(:approval) { neighbour.approve(offer:, actor: person) }
    expect(ended?(approval, within: 10)).to be(true)
    expect(approval.value.state).to eq('approved')
    expect(command).to be_alive
    release << true
    expect(values_of(command, edit).first.state).to eq('ready')
    expect(package.reload.embedding_model).to eq('edited')
  ensure
    stop([command, edit, approval], [command_pid, edit_pid, approval_pid], release)
  end

  it 'stores an answer only for the route of this moment and only while nothing else changes' do
    activate
    route = lifecycle.resolve.writer
    seen = lifecycle.commit(route) { |store| [store.org.id, db.select_value('SHOW transaction_isolation')] }
    expect(seen).to eq([org.id, 'read committed'])
    expect_refusal(:stale) { lifecycle.commit(lifecycle.resolve.reader) { raise 'entered' } }
    [route.with(generation_id: SecureRandom.uuid), route.with(activation_id: SecureRandom.uuid), route.with(attempt: 2),
     route.with(batch_id: SecureRandom.uuid), route.to_h, nil].each do |other|
      next_operation
      expect_refusal(:stale) { lifecycle.commit(other) { raise 'entered' } }
    end
    ApplicationRecord.transaction { expect_refusal(:transaction_open) { lifecycle.commit(route) { raise 'entered' } } }

    changed = false
    change, change_pid, release = changing_a_source { credential.class.find(credential.id).update_column(:region, 'us') }
    writer, writer_pid = in_thread(:writer, answering: described_class::Refused) do
      lifecycle.commit(route) { changed = true }
    end
    expect(waiting_lock_kind(writer_pid)).to eq('advisory')
    release << true
    expect(values_of(change, writer).last.reason).to eq(:stale)
    expect(changed).to be(false)
  ensure
    stop([change, writer], [change_pid, writer_pid], release)
  end

  it 'opens the reserved transfer for exactly one batch and keeps the ordinary ways closed' do
    order = start(approve)
    expect_refusal(:stale) { lifecycle.reserved_route(order) }
    reserved = step(:reserve, order, units: 0)
    decision = lifecycle.resolve
    expect([decision.writer.reason, decision.build.reason]).to eq(%i[unsettled unsettled])
    route = lifecycle.reserved_route(reserved)
    expect(route).to have_attributes(role: :build, batch_id: reserved.inflight_batch.fetch('id'), reason: nil,
                                     generation_id: order.target_generation_id, attempt: 1, state: 'building')
    authority.allow_delivery = true
    expect(lifecycle.current?(route)).to be(true)
    [route.with(batch_id: nil), route.with(batch_id: SecureRandom.uuid), route.with(role: :writer), route.with(role: :reader),
     route.with(attempt: 2)].each do |other|
      next_operation
      expect(lifecycle.current?(other)).to be(false)
    end
    expect_refusal(:unsettled) { step(:reserve, reserved, units: 0) }

    paused = step(:pause, reserved, reason: 'operator')
    expect(lifecycle.current?(route)).to be(false)
    expect_refusal(:paused) { lifecycle.reserved_route(paused) }
    settled = step(:settle, paused, batch_id: route.batch_id)
    resumed = step(:resume, settled)
    expect(lifecycle.current?(route)).to be(false)
    again = step(:reserve, resumed, units: 0)
    expect(lifecycle.current?(route)).to be(false)
    expect(lifecycle.reserved_route(again)).to have_attributes(attempt: 2)
    expect(wire.calls).to be_empty
  end
end
