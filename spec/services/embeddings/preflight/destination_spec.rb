# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Embeddings::Preflight::Destination, :ci_guard, :aggregate_failures do
  let(:organisation) { create(:organisation, preferred_chat_model: 'chat-only') }
  let(:credential) { create(:ai_credential, :embedding_only, region: 'eu') }
  let(:package) do
    create(:ai_package, jurisdiction: 'self_hosted', embedding_credential: credential,
                        embedding_model: 'next-vector', embedding_dims: 768)
  end
  let(:comparison) { Embeddings::Preflight::Recipient }

  def read
    described_class.call(organisation:)
  end

  def select_package
    organisation.update!(ai_package: package)
  end

  def own_access(**options)
    organisation.update!(embedding_provider: 'openai', embedding_access_token: 'sk-test-embedding-access', **options)
  end

  it 'ignores the chat assignment and all operator defaults without an explicit selection' do
    create(:ai_credential, :active, :embedding_only)
    organisation.update!(ai_enabled: false)
    target = read
    expect(target.blockers).to contain_exactly(:ai_disabled, :no_embedding_access)
    expect(target.report).to include(configured: nil, effective: nil, ai_enabled: false, access: :missing)
    expect(target.credential).to be_nil
  end

  it 'does not invent a default target from a provider name left behind without an own access' do
    organisation.update!(embedding_provider: 'openai')
    target = read
    expect(target.blockers).to contain_exactly(:no_embedding_access)
    expect(target.report).to include(configured: nil, effective: nil, access: :missing)
    expect([target.provider, target.kind, target.model, target.dims]).to all(be_nil)
  end

  it 'uses the selected package for the estimate, separate from the current OpenAI adapter stamp' do
    select_package
    target = read
    expect(target.credential).to eq(credential)
    expect(target.report.fetch(:configured)).to eq(provider: 'openai', model: 'next-vector', dims: 768, profile: 'v1:dimensions')
    expect(target.report.fetch(:effective)).to eq(provider: 'openai', model: Lalabase::Llm::OpenAiProvider::DEFAULT_EMBEDDING_MODEL,
                                                  dims: 768, profile: 'v1:dimensions')
    expect(target.uncertainties).to include(:adapter_model_mismatch, :account_unbound)
    expect(target.blockers).to be_empty
    expect(target.recipient).to include('kind' => 'system', 'credential_id' => credential.id, 'region' => 'eu')
    expect(target.recipient).not_to have_key('account_id')
  end

  it 'distinguishes omitted and explicit dimensions, even at the same size, for own OpenAI access' do
    own_access(embedding_organization_id: 'private-header')
    first = read
    expect(first.kind).to eq('own')
    expect(first.credential).to be_nil
    expect(first.model).to eq(Lalabase::Llm::OpenAiProvider::DEFAULT_EMBEDDING_MODEL)
    expect(first.report.fetch(:configured)).to include(dims: 1536, profile: 'v1:native')
    expect(first.recipient).to include('provider_organization_id' => 'private-header', 'credential_id' => nil)
    expect(first.report.to_json).not_to include('private-header')
    organisation.update!(embedding_dims: 1536)
    expect(read.profile).to eq('v1:dimensions')
    organisation.update!(embedding_model: 'old-ada-002-deployment')
    expect(read.profile).to eq('v1:native')
    expect(read.report.fetch(:effective)).to include(profile: 'v1:dimensions')
  end

  it 'checks a compatible credential without resolving its hostname or constructing a client' do
    select_package
    credential.update_columns(provider: 'openai_compatible', additional_config: { 'uri_base' => 'https://private.example.com/v1' })
    expect(Lalabase::PublicAddress).not_to receive(:resolve!)
    expect(OpenAI::Client).not_to receive(:new)
    target = read
    expect(target.report.fetch(:effective)).to eq(provider: 'openai_compatible', model: 'next-vector', dims: 768, profile: 'v1:native')
    expect(target.report.to_json).not_to include('private.example.com')
    credential.update_columns(api_base: 'https://other.example.com/v1', additional_config: { 'send_dimensions' => 'true' })
    expect(read.profile).to eq('v1:dimensions')
    expect(comparison.compare(left: target.recipient, right: read.recipient)).to eq(:different)
    credential.update_column(:additional_config, { 'send_dimensions' => 'false' })
    expect(read.profile).to eq('v1:native')
  end

  it 'rejects malformed compatible settings even when a separate base URL masks the error in the factory' do
    select_package
    credential.update_columns(provider: 'openai_compatible', api_base: 'https://other.example.com/v1', additional_config: 'invalid-json-object')

    target = read
    expect(target.report).to include(access: :invalid, effective: nil)
    expect(target.profile).to be_nil
    expect(target.blockers).to include(:invalid_embedding_access)
  end

  it 'does not infer an account from key material, the billing account, the credential or its settings' do
    select_package
    credential.update_column(:additional_config, { 'account_id' => SecureRandom.uuid })
    before = read.recipient
    credential.update!(access_token: "sk-test-#{SecureRandom.hex(16)}")
    expect(read.recipient).to eq(before)
    expect(comparison.compare(left: before, right: read.recipient)).to eq(:unknown)
    credential.update_column(:region, 'us')
    expect(comparison.compare(left: before, right: read.recipient)).to eq(:different)
  end

  it 'checks the regional Vertex project and service account locally, with no OAuth or HTTP' do
    select_package
    google = create(:ai_credential, :google)
    package.update_column(:embedding_credential_id, google.id)
    expect(Faraday).not_to receive(:new)
    expect(Lalabase::Llm::GoogleVertexProvider).not_to receive(:build_service_account_credentials)
    target = read
    expect(target.report.fetch(:effective)).to include(model: Lalabase::Llm::GoogleVertexProvider::DEFAULT_EMBEDDING_MODEL,
                                                       profile: 'v1:output_dimensionality')
    expect(target.model).to eq('next-vector')
    expect(target.recipient).to include('provider' => 'google', 'provider_organization_id' => nil,
                                        'project_id' => 'lala-eu', 'location' => 'europe-west3')
    expect(target.report.to_json).not_to include('lala-eu')
    google.update_column(:access_token, 'null')
    expect(read.blockers).to include(:invalid_embedding_access)
    google.update_columns(access_token: build(:ai_credential, :google).access_token, additional_config: { 'location' => 'global' })
    expect(read.blockers).to include(:invalid_embedding_access)
  end

  it 'keeps revoked access separate from opt-in and never replaces an invalid package with own access' do
    own_access
    select_package
    credential.update_column(:enabled, false)
    expect(read.blockers).to eq([:invalid_embedding_access])
    expect(read.report).to include(access: :invalid, ai_enabled: true, effective: nil)
    credential.update_columns(enabled: true, purpose: 'chat')
    expect(read.blockers).to eq([:invalid_embedding_access])
    package.update_column(:embedding_credential_id, nil)
    expect(read.blockers).to eq([:invalid_embedding_access])
    package.update_column(:kind, 'invalid')
    expect(read.kind).to be_nil
    expect(read.blockers).to eq([:invalid_embedding_access])
  end

  it 'does not echo invalid, secret-bearing metadata or treat an unusable own access as a destination' do
    own_access(embedding_provider: 'openai_compatible', embedding_model: 'https://secret.example.com/key',
               embedding_api_base: 'https://127.0.0.1/v1?secret=yes')
    expect(read.report.to_json).not_to match(/secret|https|127\.0/)
    expect(read.blockers).to include(:invalid_embedding_access)
    organisation.update_columns(embedding_provider: 'private-name', embedding_model: 'sk-test-embedding-access')
    target = read
    expect(target.report.to_json).not_to match(/private-name|sk-test/)
    expect([target.provider, target.model, target.dims, target.kind]).to all(be_nil)
  end

  it 'does not price a package assigned to an unsupported provider' do
    select_package
    credential.update_column(:provider, 'anthropic')
    target = read
    expect(target.report).to include(access: :invalid, effective: nil)
    expect(target.provider).to be_nil
    expect(target.profile).to be_nil
  end

  it 'isolates a corrupt access token and malformed historical settings from the source report' do
    select_package
    AiCredential.where(id: credential.id).update_all("access_token = 'unreadable-token'")
    expect(read.blockers).to include(:invalid_embedding_access)
    expect(read.report.to_json).not_to include('unreadable-token')
    credential.update_columns(access_token: "sk-test-#{SecureRandom.hex(16)}", additional_config: 'invalid-json-object')
    expect(read.blockers).to include(:invalid_embedding_access)
  end

  it 'separates a different active stamp from an authorised switch and never reads selection history' do
    own_access
    space = ActsAsTenant.with_tenant(organisation) do
      create(:embedding_space, organisation:, embedding_model: 'previous-vector')
    end
    organisation.update_column(:active_embedding_space_id, space.id)
    expect(Activity).not_to receive(:where)
    expect(read.report).to include(legacy_switch: :unknown)
    expect(read.uncertainties).to include(:legacy_switch_unknown)
    space.update_columns(embedding_model: Lalabase::Llm::OpenAiProvider::DEFAULT_EMBEDDING_MODEL,
                         access_token: "sk-test-#{SecureRandom.hex(16)}")
    expect(read.report).to include(legacy_switch: :no_stamp_change)
    expect(read.uncertainties).to include(:account_unbound)
  end

  it 'keeps the configured wish visible if the old storage refuses another binding to the same stamp' do
    own_access
    ActsAsTenant.with_tenant(organisation) { create(:embedding_space, organisation:, ai_credential_id: credential.id) }
    target = read
    expect(target.report).to include(access: :conflict, effective: nil)
    expect(target.report.fetch(:configured)).to include(provider: 'openai')
    expect(target.uncertainties).to include(:legacy_conflict)
  end

  it 'isolates a revoked historical credential from valid current access to the same stamp' do
    own_access
    credential.update_column(:enabled, false)
    ActsAsTenant.with_tenant(organisation) { create(:embedding_space, organisation:, ai_credential_id: credential.id) }

    target = read
    expect(target.blockers).to be_empty
    expect(target.report).to include(access: :conflict, effective: nil)
    expect(target.uncertainties).to include(:legacy_conflict)

    organisation.update_column(:embedding_access_token, 'invalid')
    expect(read.blockers).to include(:invalid_embedding_access)
  end

  it 'keeps a damaged historical token from invalidating the selected package' do
    select_package
    ActsAsTenant.with_tenant(organisation) do
      space = create(:embedding_space, organisation:, embedding_dims: 768)
      EmbeddingSpace.where(id: space.id).update_all("access_token = 'unreadable-token'")
    end
    target = read
    expect(target.blockers).to be_empty
    expect(target.uncertainties).to include(:legacy_conflict)
  end

  describe 'recipient evidence' do
    let(:binding) do
      { 'version' => 1, 'provider' => 'openai', 'kind' => 'system', 'credential_id' => credential.id,
        'account_id' => SecureRandom.uuid, 'endpoint' => Digest::SHA256.hexdigest('https://api.example.com/v1'),
        'provider_organization_id' => nil, 'region' => nil, 'project_id' => nil, 'location' => nil }
    end

    def compare(other)
      comparison.compare(left: binding, right: other)
    end

    it 'requires all v1 fields, including explicitly absent values, to prove equality' do
      expect(compare(binding.dup)).to eq(:same)
      expect(compare(binding.except('region'))).to eq(:unknown)
      expect(compare(binding.except('account_id'))).to eq(:unknown)
      expect(compare(binding.merge('account_id' => nil))).to eq(:unknown)
      expect(compare(binding.merge('endpoint' => 'not-a-digest'))).to eq(:unknown)
      expect(compare(binding.merge('version' => 2))).to eq(:unknown)
      expect(compare(binding.merge('unexpected' => 'value'))).to eq(:unknown)
      expect(compare(nil)).to eq(:unknown)
    end

    it 'recognises rotation only with a proven binding, and trustworthy differences even with missing evidence' do
      credential.update!(access_token: "sk-test-#{SecureRandom.hex(16)}")
      expect(compare(binding.dup)).to eq(:same)
      { 'account_id' => SecureRandom.uuid, 'credential_id' => SecureRandom.uuid, 'endpoint' => 'a' * 64,
        'provider_organization_id' => 'other', 'region' => 'eu', 'provider' => 'openai_compatible' }.each do |field, changed|
        expect(compare(binding.except('location').merge(field => changed))).to eq(:different)
      end
      expect(compare(binding.merge('kind' => 'own', 'credential_id' => nil))).to eq(:different)
    end

    it 'includes the Vertex project and location independently of its region' do
      first = binding.merge('provider' => 'google', 'project_id' => 'first', 'location' => 'europe-west3')
      expect(comparison.compare(left: first, right: first.dup)).to eq(:same)
      [first.merge('project_id' => 'second'), first.merge('location' => 'europe-west4')].each do |changed|
        expect(comparison.compare(left: first, right: changed.except('account_id'))).to eq(:different)
      end
    end

    it 'does not backfill a system snapshot from its current credential or turn a missing pin into an own access' do
      select_package
      space = ActsAsTenant.with_tenant(organisation) { create(:embedding_space, organisation:, ai_credential_id: credential.id) }
      legacy = comparison.legacy(space:)
      expect(legacy).not_to have_key('region')
      expect(comparison.compare(left: legacy, right: read.recipient)).to eq(:unknown)
      space.update_column(:ai_credential_id, nil)
      expect(comparison.legacy(space:)).not_to have_key('kind')
    end

    it 'preserves a proven old endpoint or header difference independently of a key change' do
      own_access(embedding_provider: 'openai_compatible', embedding_model: 'bge-1536', embedding_api_base: 'https://vectors.example.test/v1')
      space = ActsAsTenant.with_tenant(organisation) { create(:embedding_space, :byok, organisation:) }
      expect(comparison.compare(left: comparison.legacy(space:), right: read.recipient)).to eq(:unknown)
      space.update_column(:api_base, 'https://VECTORS.example.test:443/v1/')
      expect(comparison.compare(left: comparison.legacy(space:), right: read.recipient)).to eq(:unknown)
      space.update_column(:api_base, 'https://vectors.example.test/other/v1')
      expect(comparison.compare(left: comparison.legacy(space:), right: read.recipient)).to eq(:different)
      space.update_columns(api_base: 'https://vectors.example.test/v1', organization_id: 'private-header')
      expect(comparison.compare(left: comparison.legacy(space:), right: read.recipient)).to eq(:different)
    end
  end
end
