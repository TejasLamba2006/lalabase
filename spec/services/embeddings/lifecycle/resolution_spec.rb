# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  it 'requires an explicit initial order even with a working legacy pointer' do
    org = create(:organisation, embedding_provider: 'openai', embedding_access_token: wire.key('own'))
    ActsAsTenant.with_tenant(org) do
      org.update!(active_embedding_space: Embeddings::EnsureSpace.call(organisation: org))
    end
    decision = described_class.new(organisation_id: org.id).resolve
    expect(decision.action).to eq(:initial)
    expect(decision.activation_id).to be_nil
    expect(decision.reader.reason).to eq(:local)
    expect(decision.writer.reason).to eq(:no_activation)
    expect(wire.calls).to be_empty
  end
end

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  include_context 'generation lifecycle'

  def observe(&block)
    next_operation
    writes = []
    effects = []
    handler = lambda do |name, *, payload|
      if name == 'sql.active_record'
        sql = payload.fetch(:sql)
        writes << sql.split.first unless sql.match?(/\A\s*(?:SELECT|SHOW|BEGIN|SET TRANSACTION|COMMIT|ROLLBACK)\b/i)
      else
        effects << name
      end
    end
    events = /\A(?:sql\.active_record|enqueue.*\.active_job|cache_write.*\.active_support|.*\.active_storage)\z/
    result = ActiveSupport::Notifications.subscribed(handler, events, &block)
    expect(writes).to be_empty
    expect(effects).to be_empty
    expect(wire.calls).to be_empty
    result
  end

  it 'resolves without mutation across all phases and does not inherit a foreign tenant' do
    other = create(:organisation)
    expect(observe { lifecycle.resolve }.action).to eq(:initial)
    expect(observe { preview }.subject.target.model).to eq('first')
    first = start(approve)
    expect(observe { lifecycle.resolve }.reader.reason).to eq(:local)
    a = complete(ready(first))
    old = observe { lifecycle.resolve }.reader
    second = publish('second')
    order = approve(kind: 'selection', package_id: second.id)
    expect(observe { lifecycle.resolve }.action).to eq(:start)
    step(:abort, order, reason: 'operator')
    expect(observe { lifecycle.resolve }.order).to be_nil
    expect(lifecycle.current?(old)).to be(false)
    b = activate(kind: 'selection', package_id: second.id)
    c = activate(kind: 'selection', package_id: publish('third').id)
    ActsAsTenant.with_tenant(other) do
      decision = observe { lifecycle.resolve }
      expect(decision.activation_id).to eq(c.id)
      expect(decision.reader).to have_attributes(organisation_id: org.id, generation_id: c.target_generation_id)
      expect(decision.activation_id).not_to be_in([a.id, b.id])
      expect(ActsAsTenant.current_tenant).to eq(other)
      foreign = described_class.new(organisation_id: other.id, authority:)
      expect(observe { foreign.resolve }.activation_id).to be_nil
      expect(foreign.current?(decision.reader)).to be(false)
      expect_refusal(:stale) { foreign.execute(:start, actor: admin, order:) }
    end
    expect(counts).to eq([4, 4])
    expect(org.reload.active_embedding_space_id).to be_nil
    expect(EmbeddingSpace.count).to be_zero
    expect(AiUsage.count).to be_zero
  end

  it 'offers only an authorized next command and checks access even at the budget ceiling' do
    authority.price_record = authority.price_record.with(estimated_units: 1, limit_units: 1)
    building = start(approve)
    expect(lifecycle.resolve.action).to eq(:ready)
    reserved = step(:reserve, building, units: 1)
    expect(lifecycle.resolve.action).to eq(:settle)
    order = step(:settle, reserved, batch_id: reserved.inflight_batch.fetch('id'))
    org.update_column(:ai_enabled, false)
    expect(lifecycle.resolve.action).to eq(:blocked)
    expect(lifecycle.resolve.writer.reason).to eq(:ai_disabled)
    org.update_column(:ai_enabled, true)
    %i[ready complete].each do |action|
      authority.denied << action
      expect(lifecycle.resolve.action).to eq(:blocked)
      authority.denied.clear
      attest_inventory(order, action)
      decision = lifecycle.resolve
      expect(decision.action).to eq(action)
      order = step(decision.action, decision.order)
    end
    expect(order.state).to eq('completed')
  end

  it 'retains no arbitrary settings, raw deployment URLs, access tokens or key digests in results, storage or logs' do
    credential.update!(additional_config: { 'private' => 'hidden-setting' }, api_base: 'https://vectors.example.com/hidden-path/v1')
    authority.attest(package, credential.access_token, account:)
    buffer = StringIO.new
    logger = ActiveSupport::Logger.new(buffer)
    allow(Rails).to receive(:logger).and_return(logger)
    offer = preview
    order = lifecycle.approve(offer:, actor: admin)
    decision = lifecycle.resolve
    saved = db.select_rows('SELECT recipient, approval FROM embedding_generations JOIN embedding_transitions ON target_generation_id = embedding_generations.id')
    text = [offer, order, decision, saved, buffer.string].join
    expect([credential.access_token, Digest::SHA256.hexdigest(credential.access_token), 'hidden-setting', 'hidden-path', 'Authorization'].none? { |s| text.include?(s) }).to be(true)
    expect(offer.subject.target.recipient).not_to have_key('route')
    expect(offer.subject.target.recipient.fetch('endpoint')).to match(/\A[0-9a-f]{64}\z/)
  end

  it 'refuses a credential tariff change even with a still valid offer ID' do
    offer = preview
    credential.update_column(:embedding_cost_per_1m_cents, 8)
    expect_refusal(:stale) { lifecycle.approve(offer:, actor: admin) }
    expect(counts).to eq([0, 0])
  end
end
