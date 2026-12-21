# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  include_context 'generation lifecycle'

  def check_closed(route)
    next_operation
    expect_refusal { lifecycle.embed(route:, input: 'synthetic') }
    expect(wire.calls).to be_empty
  end

  it 'distinguishes unsupported versions, missing fields, explicit null, contradiction and another tenant' do
    target = lifecycle.resolve.proposal
    expect(target.recipient.keys).to match_array(Embeddings::Preflight::Recipient::FIELDS - ['provider'])
    expect(target.compare(target)).to eq(:same)
    expect(target.compare(target.with(organisation_id: SecureRandom.uuid))).to eq(:different)
    binding = target.recipient
    expect(binding.fetch('provider_organization_id')).to be_nil
    [binding.except('provider_organization_id'), binding.merge('version' => 2), binding.merge('extra' => nil),
     binding.except('region')].each do |unknown|
      expect(target.compare(target.with(recipient: unknown))).to eq(:unknown)
    end
    %w[account_id credential_id].each do |field|
      partial = binding.except('region').merge(field => SecureRandom.uuid)
      expect(target.compare(target.with(recipient: partial))).to eq(:different)
    end
  end

  it 'canonicalises the actual effective route and preserves scheme, port, path, deployment and version' do
    first = lifecycle.resolve.proposal
    ['https://VECTORS.example.com:443/', 'https://vectors.example.com/v1/'].each do |url|
      next_operation
      credential.update_column(:api_base, url)
      expect(first.compare(lifecycle.resolve.proposal)).to eq(:same)
    end
    %w[http://vectors.example.com https://vectors.example.com:444 https://vectors.example.com/v2
       https://vectors.example.com/v1/blue https://vectors.example.com/green/v1].each do |url|
      next_operation
      credential.update_column(:api_base, url)
      expect(first.compare(lifecycle.resolve.proposal)).to eq(:different)
    end
    %w[https://name@vectors.example.com https://vectors.example.com/?other https://vectors.example.com/#other].each do |url|
      next_operation
      credential.update_column(:api_base, url)
      expect(lifecycle.resolve.proposal_error).to eq(:invalid_access)
    end
  end

  it 'requires a fresh account attestation after a deployment change even with the same credential and key' do
    activate
    credential.update_column(:api_base, 'https://other.example.com/v1')
    expect(lifecycle.resolve.recipient_change).to eq(:different)
    expect_refusal(:unknown) { preview(kind: 'selection') }
    authority.attest(package, credential.access_token, account: SecureRandom.uuid)
    expect(approve(kind: 'selection').state).to eq('approved')
    expect(lifecycle.resolve.reader.reason).to eq(:different)
    expect(wire.calls).to be_empty
  end

  it 'refuses a credential UUID, a flag, a historical activity and the current key as account evidence' do
    active = activate
    Activity.create!(organisation: org, actor: admin, trackable: org, action: AiProtocolActions::PACKAGE_SELECTED,
                     secondary: package, skip_notifications: true, parameters: { confirmed: true, account_id: account })
    deployment = authority.accounts.fetch(package.id).last.deployment
    authority.accounts.clear
    [credential.id, { confirmed: true, account_id: account }, true,
     GenerationGrants::Binding.new(SecureRandom.uuid, package.id, credential.id, account, deployment)].each do |wrong|
      next_operation
      allow(authority).to receive(:binding).and_return(wrong)
      expect(lifecycle.resolve.reader.reason).to eq(:unknown)
    end
    closed = described_class.new(organisation_id: org.id)
    expect(closed.resolve).to have_attributes(activation_id: active.id, recipient_change: :unknown, order: nil)
    expect(closed.resolve.writer.reason).to eq(:unknown)
    expect(wire.calls).to be_empty
  end

  %i[disabled revoked deleted chat_only incapable quota account key price].each do |fault|
    it "does not obtain another access on #{fault}" do
      create(:ai_credential, :active, :embedding_only)
      activate
      route = lifecycle.resolve.reader
      authority.allow_delivery = true
      case fault
      when :disabled then org.update_column(:ai_enabled, false)
      when :revoked then credential.update_column(:enabled, false)
      when :deleted
        package.update_column(:embedding_credential_id, nil)
        credential.delete
      when :chat_only then credential.update_column(:purpose, 'chat')
      when :incapable then credential.update_column(:provider, 'anthropic')
      when :quota
        org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
        credential.update_columns(included_in_quota: true, embedding_cost_per_1m_cents: 2)
      when :account then authority.attest(package, credential.access_token, account: SecureRandom.uuid)
      when :key then credential.update_column(:access_token, wire.key('unverified'))
      when :price then credential.update_column(:embedding_cost_per_1m_cents, 5)
      end
      decision = lifecycle.resolve
      expect(decision.reader.reason).to eq(:quota) if fault == :quota
      expect(decision.reader.reason).to eq(:different) if fault == :account
      expect(decision.writer.reason).to be_present unless fault == :price
      check_closed(route)
      check_closed(decision.writer)
    end
  end

  it 'requires grants tied to the exact action and subject, including permission to send' do
    [true, { confirmed: true }, GenerationGrants::Permission.new(org.id, :preview)].each do |grant|
      allow(authority).to receive(:permission).and_return(grant)
      expect_refusal(:unauthorized) { preview }
    end
    allow(authority).to receive(:permission).and_call_original
    activate
    allow(authority).to receive(:transport_permission).and_return(true)
    check_closed(lifecycle.resolve.reader)
  end

  it 'withholds start and resume when access is withdrawn' do
    order = approve
    org.update_column(:ai_enabled, false)
    expect(lifecycle.resolve.action).to eq(:blocked)
    expect_refusal(:ai_disabled) { start(order) }
    org.update_column(:ai_enabled, true)
    paused = step(:pause, start(order), reason: 'operator')
    membership.update_column(:active, false)
    expect(lifecycle.resolve.action).to eq(:blocked)
    expect_refusal(:unauthorized) { step(:resume, paused) }
  end

  it 'refuses a stored dimensions profile that the compatible adapter cannot honor' do
    package.update_columns(embedding_dims: 1024, embedding_model: 'text-embedding-ada-002')
    credential.update!(additional_config: { 'send_dimensions' => true })
    offer = preview
    target = offer.subject.target
    expect(target).to have_attributes(dims: 1024, profile: 'v1:native')
    id = generation(org, **target.attributes.merge(request_profile: 'v1:dimensions'))
    approval = { package_id: package.id, scope: 'full', unit: 'credits', estimated_units: 0,
                 price_basis: offer.price.price_basis, keep_source: false }
    order = insert_row(:embedding_transitions, organisation_id: org.id, target_generation_id: id,
                                               kind: 'initial', approver_kind: 'user', approved_by_id: admin.id,
                                               approval:, limit_units: 0, approved_at: Time.current)
    db.execute("UPDATE embedding_transitions SET state = 'building', attempt = 1 WHERE id = #{db.quote(order)}")
    db.execute("UPDATE embedding_transitions SET state = 'ready' WHERE id = #{db.quote(order)}")
    db.execute("UPDATE embedding_transitions SET state = 'completed', finished_at = now() WHERE id = #{db.quote(order)}")
    authority.allow_delivery = true
    decision = lifecycle.resolve
    expect(decision.reader.reason).to eq(:invalid_profile)
    expect(decision.writer.reason).to eq(:invalid_profile)
    check_closed(decision.reader)
  end

  it 'requires a separate transport grant even with an active generation and free terms' do
    activate
    expect_refusal(:transport_disabled) { lifecycle.embed(route: lifecycle.resolve.writer, input: 'synthetic') }
    expect(wire.calls).to be_empty
  end

  %i[openai google].each do |provider|
    it "keeps the approved #{provider} model and profile across restart and an equivalent offer without native requests" do
      native = provider == :google ? create(:ai_credential, :google) : create(:ai_credential, :embedding_only)
      package.update_columns(embedding_credential_id: native.id, embedding_model: 'approved-model')
      authority.attest(package.reload, native.access_token, account:)
      initial = activate
      package.update_column(:embedding_model, 'proposed-model')
      order = start(approve(kind: 'selection'))
      copy = publish('proposed-model')
      copy.update_column(:embedding_credential_id, native.id)
      authority.attest(copy.reload, native.access_token, account:)
      expect(approve(kind: 'selection', package_id: copy.id)).to eq(order)
      decision = described_class.new(organisation_id: org.id, authority:).resolve
      expect(decision.reader.generation_id).to eq(initial.target_generation_id)
      expect(decision.reader.target.model).to eq('approved-model')
      expect(decision.writer.target.model).to eq('proposed-model')
      expect(decision.writer.target.profile).to eq(provider == :google ? 'v1:output_dimensionality' : 'v1:dimensions')
      expect(decision.recipient_change).to eq(:same)
      expect(counts).to eq([2, 2])
      check_closed(decision.writer)
      if provider == :google
        binding = decision.approved.recipient
        expect(binding).to include('project_id' => 'lala-eu', 'location' => 'europe-west3', 'provider_organization_id' => nil)
        path = '/v1/projects/lala-eu/locations/europe-west3/publishers/google/models/{model}:predict'
        expect(binding['endpoint']).to eq(Digest::SHA256.hexdigest(['https', 'europe-west3-aiplatform.googleapis.com', 443, path].to_json))
        %w[project_id location].zip(%w[other europe-west4]).each do |field, value|
          next_operation
          native.update_column(:additional_config, { 'project_id' => 'lala-eu', 'location' => 'europe-west3' }.merge(field => value))
          expect(lifecycle.resolve.reader.reason).to eq(:different)
          check_closed(decision.reader)
        end
      end
    end
  end

  it 'checks regional availability independently for the active and proposed Vertex models' do
    native = create(:ai_credential, :google)
    package.update_columns(embedding_credential_id: native.id, embedding_model: 'active-model')
    authority.attest(package.reload, native.access_token, account:)
    a = activate
    package.update_column(:embedding_model, 'proposed-model')
    probe = Lalabase::Llm::VertexAvailabilityProbe
    expect(probe).not_to receive(:call)
    %w[active-model proposed-model].each do |missing|
      next_operation
      result = { region: 'europe-west3', model: missing, status_code: 404 }
      allow(probe).to receive(:cached).with(credential_id: native.id).and_return({ results: [result] })
      decision = lifecycle.resolve
      if missing == 'active-model'
        expect(decision.reader.reason).to eq(:invalid_model)
        expect(decision.writer.reason).to eq(:invalid_model)
        expect(decision.proposal.model).to eq('proposed-model')
      else
        expect(decision.proposal_error).to eq(:invalid_model)
        expect(decision.reader.generation_id).to eq(a.target_generation_id)
        expect(decision.writer.generation_id).to eq(a.target_generation_id)
        expect_refusal(:invalid_model) { preview(kind: 'selection') }
      end
    end
    expect(wire.calls).to be_empty
  end

  it 'keeps the own OpenAI default, an omitted size and the distinct approved target' do
    org.update_columns(ai_package_id: nil, ai_package_tier_key: nil, embedding_provider: 'openai',
                       embedding_access_token: wire.key('own'), embedding_model: nil, embedding_dims: nil)
    authority.attest(nil, wire.key('own'), account:)
    a = activate(package_id: nil, tier_key: nil)
    expect(lifecycle.resolve.active).to have_attributes(model: Lalabase::Llm::OpenAiProvider::DEFAULT_EMBEDDING_MODEL,
                                                        dims: 1536, profile: 'v1:native')
    org.update_columns(embedding_model: 'own-next', embedding_dims: 3072)
    order = start(approve(kind: 'selection', package_id: nil, tier_key: nil))
    decision = lifecycle.resolve
    expect(decision.reader.generation_id).to eq(a.target_generation_id)
    expect(decision.writer.generation_id).to eq(order.target_generation_id)
    expect(decision.writer.target).to have_attributes(model: 'own-next', dims: 3072, profile: 'v1:dimensions')
    org.update_column(:embedding_access_token, nil)
    check_closed(decision.writer)
    expect(lifecycle.resolve.reader.reason).to eq(:invalid_access)
  end

  it 'retains an explicitly authorized old reader independently of the selected new package' do
    a = activate
    alternate = create(:ai_credential, :openai_compatible, :eu_company, region: 'eu', api_base: 'https://other.example.com/v1')
    b = publish('first', access: alternate, binding: SecureRandom.uuid)
    order = start(approve(kind: 'selection', package_id: b.id))
    expect(lifecycle.resolve.reader.generation_id).to eq(a.target_generation_id)
    credential.update_column(:enabled, false)
    expect(lifecycle.resolve.reader.reason).to eq(:invalid_access)
    expect(lifecycle.resolve.writer.generation_id).to eq(order.target_generation_id)
    expect(org.reload.ai_package_id).to eq(package.id)
    expect(counts).to eq([2, 2])
  end
end
