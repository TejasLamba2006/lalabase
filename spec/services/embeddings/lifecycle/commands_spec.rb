# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  include_context 'generation lifecycle'

  it 'does not accept an unchecked ID, object, flag or a changed signed offer' do
    offer = preview
    [offer.id, { confirmed: true, offer: }, offer.with(subject: offer.subject.with(keep_source: false)),
     offer.with(price: offer.price.with(limit_units: 1))].each do |forged|
      next_operation
      expect_refusal(:invalid_offer) { lifecycle.approve(offer: forged, actor: admin) }
    end
    expect_refusal(:unauthorized) { lifecycle.approve(offer:, actor: admin.id) }
    expect_refusal(:unauthorized) { lifecycle.approve(offer:, actor: 'operator') }
    expect(counts).to eq([0, 0])
  end

  it 'separates confirmation from preview and starts no work on replay or a tariff-only change' do
    offer = preview
    expect(counts).to eq([0, 0])
    order = lifecycle.approve(offer:, actor: admin)
    expect(order).to have_attributes(state: 'approved', attempt: 0, reserved_units: 0, inflight_batch: nil)
    expect(lifecycle.approve(offer:, actor: admin)).to eq(order)
    expect(approve(tier_key: 'thorough')).to eq(order)
    expect(approve(package_id: publish('first').id)).to eq(order)
    expect_refusal(:conflict) { approve(keep_source: false) }
    expect(counts).to eq([1, 1])
    complete(ready(start(order)))
    expect_refusal(:stale) { lifecycle.approve(offer:, actor: admin) }
    expect(approve(kind: 'selection', tier_key: 'thorough')).to eq(:unchanged)
    expect(counts).to eq([1, 1])
    expect(org.reload.ai_package_tier_key).to eq('fast')
    expect(wire.calls).to be_empty
  end

  it 'requires an active admin in this tenant at preview, approval and during a build' do
    other = create(:organisation)
    outsider = create(:user)
    ActsAsTenant.with_tenant(other) do
      create(:membership, organisation: other, user: outsider, role: create(:admin_role, organisation: other))
      expect_refusal(:unauthorized) { preview(actor: outsider) }
      expect(ActsAsTenant.current_tenant).to eq(other)
    end
    user = create(:user)
    create(:membership, organisation: org, user:)
    expect_refusal(:unauthorized) { preview(actor: user) }
    offer = preview
    membership.update_column(:active, false)
    expect_refusal(:unauthorized) { lifecycle.approve(offer:, actor: admin) }
    membership.update_column(:active, true)
    order = start(lifecycle.approve(offer:, actor: admin))
    membership.update_column(:active, false)
    expect(lifecycle.resolve.build.reason).to eq(:unauthorized)
    expect_refusal(:unauthorized) { ready(order) }
    expect(counts).to eq([1, 1])
  end

  it 'requires separate operator authority even for a backend administrator and never overrides the recipient' do
    expect_refusal(:unauthorized) { preview(kind: 'cutover', actor: admin) }
    expect_refusal(:unauthorized) { preview(kind: 'cutover', actor: operator) }
    authority.operator_id = operator.id
    operator.update_column(:active, false)
    expect_refusal(:unauthorized) { preview(kind: 'cutover', actor: operator) }
    operator.update_column(:active, true)
    authority.accounts.clear
    expect_refusal(:unknown) { preview(kind: 'cutover', actor: operator) }
    expect(counts).to eq([0, 0])
  end

  it 'allows a separately approved cutover despite old orphan vectors, without reading or adopting them' do
    authority.operator_id = operator.id
    item = create(:project_capability, organisation: org, project: create(:project, organisation: org))
    legacy = create(:content_embedding, organisation: org, embeddable: item, embedding_provider: credential.provider,
                                        embedding_model: package.embedding_model, embedding_dims: package.embedding_dims)
    order = approve(kind: 'cutover', actor: operator)
    expect(lifecycle.resolve.writer.reason).to eq(:no_activation)
    building = start(order, actor: operator)
    expect(lifecycle.resolve.reader.reason).to eq(:local)
    expect_refusal(:incomplete) { ready(building, actor: operator, sources: [item]) }
    expect(db.select_value('SELECT count(*) FROM embedding_vectors')).to be_zero
    expect(ContentEmbedding.sole.id).to eq(legacy.id)
    expect(EmbeddingSpace.count).to be_zero
  end

  %i[model profile price limit binding tier consent].each do |change|
    it "refuses an outdated offer after a change of #{change}" do
      offer = preview
      case change
      when :model then package.update_column(:embedding_model, 'another')
      when :profile then credential.update!(additional_config: { 'send_dimensions' => true })
      when :price then authority.price_record = offer.price.with(price_basis: SecureRandom.uuid)
      when :limit then authority.price_record = offer.price.with(limit_units: 20)
      when :binding then authority.attest(package, credential.access_token, account: SecureRandom.uuid)
      when :tier then package.tier_for('fast').chat_credential.update_column(:enabled, false)
      when :consent then authority.denied << :approve
      end
      expect_refusal { lifecycle.approve(offer:, actor: admin) }
      expect(counts).to eq([0, 0])
    end
  end

  it 'refuses a disabled package, a foreign selection, an unknown tier and missing account evidence' do
    expect_refusal(:invalid_tier) { preview(tier_key: 'made-up') }
    expect_refusal(:unavailable_package) { preview(package_id: SecureRandom.uuid) }
    package.update_column(:active, false)
    expect_refusal(:unavailable_package) { preview }
    package.update_column(:active, true)
    authority.accounts.clear
    credential.update_column(:additional_config, { 'account_id' => account, 'confirmed' => true })
    expect_refusal(:unknown) { preview }
    expect_refusal(:missing_authority) { described_class.new(organisation_id: org.id, authority: { account_id: account }) }
    expect(counts).to eq([0, 0])
  end

  it 'rolls back generation creation when PostgreSQL rejects the order' do
    offer = preview
    db.execute(<<~SQL)
      CREATE FUNCTION pg_temp.reject_approval() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'fixture' USING ERRCODE = '23514'; END $$;
      CREATE TRIGGER reject_approval BEFORE INSERT ON embedding_transitions
        FOR EACH ROW EXECUTE FUNCTION pg_temp.reject_approval();
    SQL
    expect_refusal(:conflict) { lifecycle.approve(offer:, actor: admin) }
    expect(counts).to eq([0, 0])
  ensure
    db.execute('DROP TRIGGER IF EXISTS reject_approval ON embedding_transitions')
    db.execute('DROP FUNCTION IF EXISTS pg_temp.reject_approval()')
  end

  it 'refuses state shortcuts, a stale attempt and old replies after a restart or abort' do
    offer = preview
    order = lifecycle.approve(offer:, actor: admin)
    expect_refusal(:stale) { ready(order) }
    expect_refusal(:stale) { complete(order) }
    expect_refusal(:stale) { step(:pause, order, reason: 'operator') }
    first = start(order)
    paused = step(:pause, first, reason: 'interrupted')
    expect(paused).to have_attributes(state: 'paused', reason: 'interrupted', attempt: 1)
    expect(described_class.new(organisation_id: org.id, authority:).resolve.order).to eq(paused)
    authority.denied << :resume
    expect_refusal(:unauthorized) { step(:resume, paused) }
    authority.denied.clear
    second = step(:resume, paused)
    expect(second).to have_attributes(state: 'building', reason: nil, attempt: 2)
    expect_refusal(:stale) { ready(first) }
    verified = ready(second)
    third = step(:resume, verified)
    expect(third.attempt).to eq(3)
    expect_refusal(:stale) { complete(verified) }
    aborted = step(:abort, third, reason: 'source')
    expect_refusal(:stale) { start(aborted) }
    expect_refusal(:consumed) { lifecycle.approve(offer:, actor: admin) }
    expect(lifecycle.resolve).to have_attributes(order: nil, gap: true)
    expect(approve.target_generation_id).not_to eq(order.target_generation_id)
    expect(counts).to eq([2, 2])
  end

  %w[credits micro_eur].each do |unit|
    it "reserves whole #{unit} once, reconciles separately and keeps the remaining limit across pauses" do
      authority.price_record = authority.price_record.with(unit:, estimated_units: 4, limit_units: 7)
      building = start(approve)
      [-1, 0, 1.4, '3', 8].each { |units| expect_refusal { step(:reserve, building, units:) } }
      reserved = step(:reserve, building, units: 4)
      expect(reserved.reserved_units).to eq(4)
      expect_refusal(:unsettled) { step(:reserve, reserved, units: 1) }
      expect_refusal(:unsettled) { ready(reserved) }
      expect_refusal(:wrong_batch) { step(:settle, reserved, batch_id: SecureRandom.uuid) }
      paused = step(:pause, reserved, reason: 'interrupted')
      expect_refusal(:unsettled) { step(:resume, paused) }
      settled = step(:settle, paused, batch_id: reserved.inflight_batch.fetch('id'))
      resumed = step(:resume, settled)
      expect_refusal(:budget) { step(:reserve, resumed, units: 4) }
      last = step(:reserve, resumed, units: 3)
      settled = step(:settle, last, batch_id: last.inflight_batch.fetch('id'))
      expect(lifecycle.resolve.writer.reason).to eq(:budget)
      expect_refusal(:budget) { step(:reserve, settled, units: 1) }
      expect(complete(ready(settled)).reserved_units).to eq(7)
      expect(AiUsage.count).to be_zero
    end
  end

  it 'clears only a previously reserved marker after cancellation and a new order' do
    authority.price_record = authority.price_record.with(limit_units: 7)
    pending = step(:reserve, start(approve), units: 3)
    aborted = step(:abort, pending, reason: 'operator')
    fresh = approve
    id = pending.inflight_batch.fetch('id')
    authority.denied << :settle
    expect_refusal(:unauthorized) { step(:settle, aborted, batch_id: id) }
    authority.denied.clear
    settled = step(:settle, aborted, batch_id: id)
    expect(settled).to eq(aborted.with(inflight_batch: nil))
    expect(settled).to have_attributes(state: 'aborted', reserved_units: 3)
    expect_refusal(:stale) { step(:settle, aborted, batch_id: id) }
    expect(lifecycle.resolve.order).to eq(fresh)
  end

  it 'reconciles an exact reservation when the order was paused without the sender knowing, and nothing else of that order' do
    authority.price_record = authority.price_record.with(limit_units: 9)
    reserved = step(:reserve, start(approve), units: 4)
    id = reserved.inflight_batch.fetch('id')
    paused = step(:pause, reserved, reason: 'provider')
    expect_refusal(:stale) { step(:settle, reserved.with(attempt: 2), batch_id: id) }
    expect_refusal(:stale) { step(:settle, reserved.with(inflight_batch: reserved.inflight_batch.merge('units' => 3)), batch_id: id) }
    expect_refusal(:wrong_batch) { step(:settle, reserved, batch_id: SecureRandom.uuid) }
    expect_refusal(:stale) { step(:abort, reserved, reason: 'operator') }
    expect(step(:settle, reserved, batch_id: id)).to eq(paused.with(inflight_batch: nil))
    expect_refusal(:stale) { step(:settle, reserved, batch_id: id) }
    expect(lifecycle.resolve.order).to have_attributes(state: 'paused', reason: 'provider', reserved_units: 4)
  end

  it 'reconciles an exact reservation after restart when the cancellation response was lost' do
    authority.price_record = authority.price_record.with(limit_units: 9)
    reserved = step(:reserve, start(approve), units: 4)
    id = reserved.inflight_batch.fetch('id')
    step(:abort, reserved, reason: 'provider')
    fresh = start(approve)
    restarted = described_class.new(organisation_id: org.id, authority:)
    settle = ->(receipt) { restarted.execute(:settle, actor: admin, order: receipt, batch_id: id) }
    expect_refusal(:stale) { settle.call(reserved.with(attempt: 2)) }
    expect_refusal(:stale) { settle.call(reserved.with(inflight_batch: reserved.inflight_batch.merge('units' => 3))) }
    authority.denied << :settle
    expect_refusal(:unauthorized) { settle.call(reserved) }
    authority.denied.clear
    result = settle.call(reserved)
    expect(result).to eq(reserved.with(state: 'aborted', reason: 'provider', inflight_batch: nil))
    expect_refusal(:stale) { settle.call(reserved) }
    expect(restarted.resolve.order).to eq(fresh)
  end

  it 'rejects missing, fractional, mixed, unbounded and over-budget prices and accepts an explicit zero' do
    free = authority.price_record
    [nil, free.to_h, free.with(estimated_units: nil), free.with(estimated_units: 0.1),
     free.with(unit: 'eur'), free.with(estimated_units: 1), free.with(limit_units: nil),
     free.with(limit_units: 2**63), free.with(price_basis: 'total')].each do |price|
      authority.price_record = price
      expect_refusal(:unpriced) { approve }
    end
    expect(counts).to eq([0, 0])
    authority.price_record = free
    expect(step(:reserve, start(approve), units: 0).reserved_units).to be_zero
  end
end
