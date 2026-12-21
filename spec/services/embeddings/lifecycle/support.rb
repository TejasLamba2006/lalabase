# frozen_string_literal: true

require_relative '../../../migrations/embedding_schema_helpers'

# Independent synthetic grants. Rotation changes the attested live key,
# never the deployment identity. No credentials enter an offer or receipt.
class GenerationGrants < Embeddings::Lifecycle::Authority
  Lifecycle = Embeddings::Lifecycle
  attr_accessor :price_record, :operator_id, :denied, :inventory_record, :allow_delivery
  attr_reader :org_id, :accounts

  def initialize(org)
    super()
    @org = org
    @org_id = org.id
    @accounts = {}
    @tariffs = {}
    @price_record = Price.new('credits', 0, 0, SecureRandom.uuid)
    @denied = []
  end

  def attest(package, key, account:)
    if package
      credential = package.embedding_credential
      @tariffs[package.id] = [credential.embedding_cost_per_1m_cents, credential.included_in_quota?]
    end
    # Record the operator-attested deployment now, independently of any
    # later lookup, proposed model or request for an account binding.
    address = if credential
                Lifecycle::Target.deployment(provider: credential.provider, api_base: credential.effective_api_base,
                                             provider_organization_id: credential.organization_id, region: credential.region,
                                             config: credential.additional_config || {})
              else
                Lifecycle::Target.deployment(provider: @org.embedding_provider, api_base: @org.embedding_api_base,
                                             provider_organization_id: @org.embedding_organization_id, region: nil, config: {})
              end
    accounts[package&.id] = [key, Binding.new(org_id, package&.id, credential&.id, account, address)]
  end

  def binding(organisation:, package:, credential:)
    key, evidence = accounts[package&.id]
    return unless organisation.id == org_id && evidence&.credential_id == credential&.id
    return unless key && key == (credential ? credential.access_token : organisation.embedding_access_token)

    evidence
  end

  def permission(subject, action:)
    owner = subject.is_a?(Lifecycle::Command) ? subject.order.organisation_id : subject.organisation_id
    raise Lifecycle::Refused, :unauthorized if owner != org_id || denied.include?(action)

    case subject
    when Lifecycle::Command
      operator!(subject.actor_kind, subject.actor_id)
    when Lifecycle::Subject
      operator!(subject.approver_kind, subject.approved_by_id)
    end
    Permission.new(subject, action)
  end

  def price(subject, action:)
    return unless subject.organisation_id == org_id && accounts.key?(subject.package_id) && !denied.include?(action)

    price_record if @tariffs[subject.package_id] == subject.tariff
  end

  def inventory(order, action:)
    inventory_record if order.organisation_id == org_id && !denied.include?(action)
  end

  def transport_permission(route)
    Permission.new(route, :send) if allow_delivery && route.organisation_id == org_id
  end

  private

  def operator!(kind, id)
    raise Lifecycle::Refused, :unauthorized if kind == 'operator' && operator_id != id
  end
end

RSpec.shared_context 'generation lifecycle' do
  include EmbeddingSchemaHelpers

  let(:credential) do
    create(:ai_credential, :openai_compatible, :eu_company, :not_metered, region: 'eu', access_token: wire.key('original'),
                                                                          embedding_cost_per_1m_cents: 0, api_base: 'https://vectors.example.com/v1')
  end
  let(:account) { SecureRandom.uuid }
  let(:package) { create(:ai_package, :with_tiers, active: true, embedding_credential: credential, embedding_model: 'first', embedding_dims: 1536) }
  let(:org) { create(:organisation, ai_package: package, ai_package_tier_key: 'fast', code_indexing_enabled: true) }
  let(:admin) { create(:user) }
  let(:operator) { create(:beuser) }
  let(:authority) { GenerationGrants.new(org) }
  let(:lifecycle) { described_class.new(organisation_id: org.id, authority:) }
  let(:membership) { create(:membership, organisation: org, user: admin, role: create(:admin_role, organisation: org)) }

  before do
    ActsAsTenant.current_tenant = org
    membership
    authority.attest(package, credential.access_token, account:)
  end

  def publish(model, access: credential, dims: 1536, binding: account)
    selected = create(:ai_package, :with_tiers, active: true, embedding_credential: access, embedding_model: model, embedding_dims: dims)
    authority.attest(selected, access.access_token, account: binding)
    selected
  end

  # Each command or transfer is a separate operation. Check every scan
  # before starting the next one, including failures and setup.
  def next_operation
    Prosopite.finish
    Prosopite.scan
  end

  def preview(**changes)
    next_operation
    settings = { actor: admin, kind: 'initial', package_id: package.id, tier_key: 'fast', keep_source: true, scope: 'full' }
    lifecycle.preview(**settings.merge(changes))
  end

  def approve(**options)
    lifecycle.approve(offer: preview(**options), actor: options.fetch(:actor, admin))
  end

  def step(action, order, actor: admin, **options)
    next_operation
    lifecycle.execute(action, order:, actor:, **options)
  end

  def start(order, actor: admin)
    step(:start, order, actor:)
  end

  def attest_inventory(order, action, sources = [])
    digest = Digest::SHA256.new
    sources.sort_by(&:id).each do |row|
      digest << ['ProjectCapability', row.id, { project_id: row.project_id }, ContentEmbedding.source_hash_for(row.description)].to_json
    end
    authority.inventory_record = described_class::Completeness::Evidence.new(order, action, digest.hexdigest)
  end

  def ready(order, actor: admin, sources: [])
    attest_inventory(order, :ready, sources)
    step(:ready, order, actor:)
  end

  def complete(order, actor: admin, sources: [])
    attest_inventory(order, :complete, sources)
    step(:complete, order, actor:)
  end

  def activate(**options)
    actor = options.fetch(:actor, admin)
    complete(ready(start(approve(**options), actor:), actor:), actor:)
  end

  def returning(previous, to: package, **changes)
    { kind: 'rollback', scope: 'activate', restore_activation_id: previous.id,
      restore_generation_id: previous.target_generation_id, package_id: to.id }.merge(changes)
  end

  def expect_refusal(reason = nil, &block)
    expect(&block).to raise_error(described_class::Refused) { |error| expect(error.reason).to eq(reason) if reason }
  end

  def counts
    db.select_rows('SELECT (SELECT COUNT(*) FROM embedding_generations), (SELECT COUNT(*) FROM embedding_transitions)').sole
  end
end
