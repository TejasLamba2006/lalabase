# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Embedding destinations', :ci_guard, :chat_wire, :aggregate_failures do
  let(:factory) { Lalabase::Llm::Factory }
  let(:organisation) do
    create(:organisation, ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-test')
  end
  let!(:standard) { create(:ai_credential, :active, :embedding_only, access_token: wire.key('standard')) }
  let(:chosen) { create(:ai_credential, :embedding_only, region: 'eu', access_token: wire.key('chosen')) }
  let(:package) do
    create(:ai_package, :with_tiers, active: true, embedding_credential: chosen,
                                     embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
  end
  let(:endpoint) { 'https://vectors.example.com/local/v1' }

  before { ActsAsTenant.current_tenant = organisation }

  def use_package
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
  end

  def serve(**attributes)
    create(:embedding_space, organisation: organisation, **attributes).tap do |row|
      organisation.update!(active_embedding_space: row)
    end
  end

  def own_access
    organisation.update!(embedding_provider: 'openai_compatible', embedding_api_base: endpoint,
                         embedding_model: 'emb-own', embedding_dims: 1536, embedding_access_token: wire.key('own'))
  end

  def query(org = organisation, provider: nil)
    Lalabase::QueryEmbedding.embed('example', org, provider: provider)
  end

  def refused(&block)
    before = wire.calls.dup
    usage = AiUsage.count
    expect(&block).to raise_error(Lalabase::Llm::Provider::Error)
    expect(wire.calls).to eq(before)
    expect(AiUsage.count).to eq(usage)
  end

  def expect_closed(row)
    snapshot = row.reload.slice(:id, :ai_credential_id, :updated_at, :retired_at)
    refused { query }
    refused { factory.for_embedding_space(row, organisation).embed(text: 'example') }
    expect(organisation.reload.ai_available_for?(:semantic_search)).not_to be_available
    expect(factory.activation_recipients(organisation)).not_to have_key(:search)
    expect(organisation.active_embedding_space_id).to eq(row.id)
    expect(row.reload.slice(*snapshot.keys)).to eq(snapshot)
    expect(organisation.embedding_spaces.count).to eq(1)
    expect(wire.calls).to be_empty
    expect(AiUsage.count).to be_zero
  end

  [true, false].each do |bound|
    it "does not derive consent from a #{bound ? 'pinned' : 'historical'} space or reactivate with it alone" do
      row = serve(ai_credential_id: bound ? chosen.id : nil)
      expect(organisation.ai_available_for?(:chat)).to be_available
      expect_closed(row)
      refused { factory.for_embeddings(organisation, space: :configured).embed(text: 'example') }
      organisation.update!(ai_enabled: false, ai_access_token: nil, preferred_chat_model: nil)
      expect(factory.activation_ready?(organisation.reload)).to be(false)
      expect(factory.activation_recipients(organisation).keys & %i[search indexing]).to be_empty
      expect(wire.calls).to be_empty
    end
  end

  %i[deleted historical].each do |reference|
    deleted = reference == :deleted

    it "does not replace a #{deleted ? 'deleted' : 'historically missing'} reference even with a working write destination" do
      old = create(:ai_credential, :embedding_only, access_token: wire.key('old')) if deleted
      row = serve(ai_credential_id: old&.id, embedding_model: 'emb-legacy')
      own_access
      if deleted
        expect(old).not_to be_active
        expect { old.destroy! }.to change { row.reload.ai_credential_id }.from(old.id).to(nil)
      end
      expect_closed(row)
      expect(factory.for_embeddings(organisation, space: :configured).embed(text: 'sample').size).to eq(1536)
      expect(wire.calls).to eq([['POST', 'vectors.example.com', '/local/v1/embeddings', 'emb-own', 'own']])
    end
  end

  it 'discards a matching-length vector with a null component instead of indexing it as zero' do
    use_package
    create(:fragment, :for_ticket, organisation:)
    wire.on_request = lambda do |_call|
      vector = Array.new(1536, 0.1)
      vector[2] = nil
      { data: [{ index: 0, embedding: vector }], usage: { total_tokens: 7 } }
    end

    expect { Embeddings::OrganisationReindexer.call(organisation:, metered: true) }
      .to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
    expect(ContentEmbedding.all).to be_empty
    expect(AiUsage.sole).to have_attributes(tokens_used: 7, metadata: include('fragment_count' => 0))
  end

  it 'reports a null result row as a provider error and meters the query' do
    own_access
    wire.on_request = ->(_call) { { data: [nil], usage: { total_tokens: 7 } } }

    expect { query }.to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
    expect(AiUsage.sole.tokens_used).to eq(7)
  end

  it 'rejects a malformed batch before assigning its first vector and retains its usage' do
    use_package
    ticket = create(:ticket, organisation:)
    %w[first second].each { |text| create(:fragment, organisation:, fragmentable: ticket, plain_text_content: text) }
    wire.on_request = lambda do |_call|
      { data: [{ index: 0, embedding: Array.new(1536, 0.1) }, nil], usage: { total_tokens: 9 } }
    end

    expect { Embeddings::OrganisationReindexer.call(organisation:, metered: true) }
      .to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
    expect(ContentEmbedding.all).to be_empty
    expect(AiUsage.sole).to have_attributes(tokens_used: 9, metadata: include('fragment_count' => 0))
  end

  it 'does not use a query vector from a different native model even at matching length' do
    use_package
    wire.on_request = lambda do |_call|
      { model: 'text-embedding-3-large', data: [{ index: 0, embedding: Array.new(1536, 0.1) }], usage: { total_tokens: 7 } }
    end

    expect { query }.to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
    expect(AiUsage.sole.tokens_used).to eq(7)
  end

  it 'accepts a compatible deployment reporting the underlying model instead of its alias' do
    own_access
    wire.on_request = lambda do |_call|
      { model: 'vectors-internal', data: [{ index: 0, embedding: Array.new(1536, 0.1) }], usage: { total_tokens: 4 } }
    end

    expect(query).to eq(Array.new(1536, 0.1))
    expect(wire.calls.sole[3]).to eq('emb-own')
    expect(AiUsage.sole.tokens_used).to eq(4)
  end

  it 'counts an unusable fragment response without silently writing a string component as a number' do
    use_package
    note = create(:note, organisation:, project: create(:project, organisation:), content: 'Some words.')
    wire.on_request = lambda do |_call|
      vector = Array.new(1536, 0.1)
      vector[2] = 'garbage'
      { data: [{ index: 0, embedding: vector }], usage: { total_tokens: 7 } }
    end

    EmbeddingProcessingService.new(note).process
    expect(note.reload.embeddings_creation_flag).to be(false)
    expect(note.fragments.sole.plain_text_content).to eq('Some words.')
    expect(ContentEmbedding.all).to be_empty
    expect(AiUsage.sole.tokens_used).to eq(7)
  end

  it 'bills a short answer without accepting it as a valid vector' do
    use_package
    wire.dimensions = 768
    expect { query }.to raise_error(Lalabase::Llm::Provider::DimensionMismatchError)
    expect(AiUsage.sole.tokens_used).to eq(3)
  end

  it 'does not fill an unbound row from a new package with the same triple' do
    use_package
    row = serve
    expect_closed(row)
    expect { Embeddings::EnsureSpace.call(organisation: organisation) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(row.reload.ai_credential_id).to be_nil
  end

  it 'uses the linked compatible endpoint and its quota instead of a sibling on the same provider' do
    standard.update_columns(provider: 'openai_compatible', api_base: 'https://west.example.com/v1', included_in_quota: false)
    chosen.update_columns(provider: 'openai_compatible', api_base: endpoint, display_name: 'Selected')
    package.update_columns(embedding_model: 'emb-linked', embedding_dims: 1024)
    use_package
    serve(embedding_provider: 'openai_compatible', embedding_model: 'emb-linked', embedding_dims: 1024, ai_credential_id: chosen.id)
    wire.dimensions = 1024
    expect(organisation.reload.embedding_provider).to be_nil
    expect(factory.activation_recipients(organisation).values_at(:search, :indexing)).to all(include('vectors.example.com'))
    expect(query.size).to eq(1024)
    expect(wire.calls).to eq([['POST', 'vectors.example.com', '/local/v1/embeddings', 'emb-linked', 'chosen']])
    expect(AiUsage.quota_counted.pluck(:organisation_id, :ai_credential_id, :tokens_used)).to eq([[organisation.id, chosen.id, 3]])
    organisation.update!(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    expect { query }.to raise_error(Lalabase::Llm::QuotaExceededError)
    expect(wire.calls.size).to eq(1)
    expect(AiUsage.count).to eq(1)
  end

  it 'does not send a linked key to a different snapshot endpoint' do
    chosen.update_columns(provider: 'openai_compatible', api_base: endpoint)
    package.update_columns(embedding_model: 'emb-linked')
    use_package
    row = serve(embedding_provider: 'openai_compatible', embedding_model: 'emb-linked',
                ai_credential_id: chosen.id, api_base: 'https://old.example.com/v1')
    expect_closed(row)
  end

  it 'accepts a current own space without a system reference but stops on token removal' do
    own_access
    row = serve(embedding_provider: 'openai_compatible', embedding_model: 'emb-own',
                access_token: wire.key('own'), api_base: endpoint)
    expect(query.size).to eq(1536)
    expect(wire.calls).to eq([['POST', 'vectors.example.com', '/local/v1/embeddings', 'emb-own', 'own']])
    expect(AiUsage.pluck(:organisation_id, :ai_credential_id, :tokens_used)).to eq([[organisation.id, nil, 3]])
    organisation.update!(embedding_access_token: nil)
    refused { query }
    refused { factory.for_embedding_space(row, organisation).embed(text: 'example') }
  end

  %i[missing disabled chat_only wrong_provider missing_model wrong_dimension].each do |fault|
    it "keeps a #{fault} package embedding lane from using any other access" do
      own_access
      use_package
      row = serve(ai_credential_id: chosen.id)
      case fault
      when :missing then package.update_columns(embedding_credential_id: nil)
      when :disabled then chosen.update_columns(enabled: false)
      when :chat_only then chosen.update_columns(purpose: 'chat')
      when :wrong_provider then chosen.update_columns(provider: 'anthropic')
      when :missing_model then package.update_columns(embedding_model: ' ')
      when :wrong_dimension then package.update_columns(embedding_dims: 999)
      end
      expect(organisation.reload.ai_available_for?(:chat)).to be_available
      expect_closed(row)
      refused { factory.for_embeddings(organisation, space: :configured).embed(text: 'example') }
    end
  end

  it 'does not treat an unrecognised stored package kind as an own search choice' do
    own_access
    use_package
    package.update_column(:kind, 'unknown')
    organisation.reload
    refused { query }
    refused { factory.for_embeddings(organisation, space: :configured).embed(text: 'example') }
    expect(organisation.ai_available_for?(:semantic_search)).not_to be_available
    expect(factory.activation_recipients(organisation).keys & %i[search indexing]).to be_empty
  end

  it 'does not advertise a malformed Vertex account or send an OAuth request' do
    chosen.update_columns(provider: 'google', access_token: 'null',
                          additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' })
    package.update_columns(embedding_model: 'gemini-embedding-001')
    use_package
    expect(organisation.reload.ai_available_for?(:semantic_search)).not_to be_available
    expect(factory.activation_recipients(organisation).keys & %i[search indexing]).to be_empty
    refused { query }
  end

  [%w[sample us-central1], %w[another europe-west3]].each do |project, region|
    it "distinguishes a Vertex switch to #{project} in #{region} before the first space exists" do
      chosen.update_columns(provider: 'google', access_token: wire.service_account,
                            additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' })
      package.update_columns(embedding_model: 'gemini-embedding-001')
      use_package
      target = create(:ai_package, :with_tiers, embedding_model: 'gemini-embedding-001', embedding_dims: 1536)
      target.embedding_credential.update_columns(provider: 'google', access_token: wire.service_account,
                                                 additional_config: { 'project_id' => project, 'location' => region })
      organisation.reload
      expect(factory.current_embedding_identity(organisation)).not_to eq(factory.embedding_identity_for(organisation, package: target))
      expect(factory.embedding_switch?(organisation, package: target)).to be(true)
      expect(organisation.embedding_spaces).to be_empty
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end
  end

  it 'permits an explicit first use but refuses a foreign or dangling active pointer' do
    use_package
    expect(query.size).to eq(1536)
    expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'chosen']])
    expect(wire.requested_dimensions).to eq([1536])
    other = create(:organisation)
    foreign = ActsAsTenant.with_tenant(other) { create(:embedding_space, :byok, organisation: other) }
    organisation.update_column(:active_embedding_space_id, foreign.id)
    refused { query(organisation.reload) }
    expect(factory.activation_recipients(organisation)).not_to have_key(:search)
    # A dangling id cannot be persisted under the foreign key.
    organisation.active_embedding_space_id = SecureRandom.uuid
    expect { factory.embedding_space_for(organisation, space: :active) }.to raise_error(Lalabase::Llm::Provider::Error)
    expect(factory.activation_recipients(organisation)).not_to have_key(:search)
  end

  it 'checks tenant, opt-in and current assignment at use, even for cached adapters' do
    own_access
    other = create(:organisation, embedding_provider: 'openai', embedding_access_token: wire.key('other'),
                                  embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    stale = Organisation.find(organisation.id)
    expect(stale.ai_available_for?(:semantic_search)).to be_available
    held = factory.for_embeddings(stale, space: :active)
    ActsAsTenant.with_tenant(other) do
      ActiveRecord::Base.cache do
        expect(query(stale).size).to eq(1536)
        expect(AiUsage.pluck(:organisation_id, :ai_credential_id)).to eq([[organisation.id, nil]])
        refused { query(other, provider: held) }
        organisation.update_columns(embedding_access_token: nil)
        refused { query(stale) }
        refused { query(stale, provider: held) }
        refused { held.embed_batch(texts: ['sample']) }
        own_access
        organisation.update_columns(ai_enabled: false)
        refused { query(stale) }
        refused { held.embed(text: 'sample') }
      end
    end
    expect(wire.calls).to eq([['POST', 'vectors.example.com', '/local/v1/embeddings', 'emb-own', 'own']])
    expect(AiUsage.count).to eq(1)
  end

  it 'rejects a provider name alone even with a linked system space' do
    organisation.update!(embedding_provider: 'openai')
    row = serve(ai_credential_id: chosen.id)
    expect_closed(row)
    refused { factory.for_embeddings(organisation, space: :configured).embed(text: 'example') }
    expect(factory.embedding_provider_name(organisation)).to eq('openai')
  end

  it 'does not use a chat adapter as an independent search access' do
    organisation.update!(ai_provider: 'openai', ai_access_token: wire.key('chat'), preferred_chat_model: 'gpt-test')
    chat = factory.for_chat(organisation)
    refused { query(provider: chat) }
    refused { chat.embed(text: 'sample') }
    expect(wire.calls).to be_empty
  end

  it 'does not accept an unrelated adapter or a write adapter for a search' do
    own_access
    raw = Lalabase::Llm::OpenAiProvider.new(api_key: wire.key('unrelated'), organisation: organisation)
    refused { query(provider: raw) }
    refused { query(provider: factory.for_embeddings(organisation, space: :configured)) }
    selected = factory.for_embeddings(organisation, space: :active)
    expect(query(provider: selected).size).to eq(1536)
    expect(wire.calls).to eq([['POST', 'vectors.example.com', '/local/v1/embeddings', 'emb-own', 'own']])
    expect(AiUsage.pluck(:action)).to eq(['semantic_search'])
  end

  it 'checks a withdrawn Vertex adapter before an explicit connectivity probe' do
    chosen.update_columns(provider: 'google', access_token: wire.service_account,
                          additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' })
    package.update_columns(embedding_model: 'gemini-embedding-001')
    use_package
    held = factory.for_embeddings(organisation, space: :active)
    chosen.update_column(:enabled, false)
    refused { held.connectivity_check }
  end

  it 'does not compare an old query with another deployment of the same model' do
    own_access
    vector = query
    params = { embeddable_type: 'Fragment', organisation: organisation, query_vector: vector, limit: 1 }
    expect(Embeddings::NearestNeighbors.call(**params)).to be_empty
    organisation.update!(embedding_api_base: 'https://other.example.com/v1')
    expect { Embeddings::NearestNeighbors.call(**params) }.to raise_error(Lalabase::Llm::Provider::Error)
    expect(wire.calls).to eq([['POST', 'vectors.example.com', '/local/v1/embeddings', 'emb-own', 'own']])
    expect(AiUsage.where(action: 'semantic_search').count).to eq(1)
  end

  it 'stops after the token exchange if the regional access was withdrawn during it' do
    chosen.update_columns(provider: 'google', access_token: wire.service_account,
                          additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' })
    package.update_columns(embedding_model: 'gemini-embedding-001')
    use_package
    wire.on_request = lambda do |call|
      chosen.update_columns(enabled: false) if call.last == 'mint'
      nil
    end
    expect { query }.to raise_error(Lalabase::Llm::Provider::Error)
    expect(wire.calls).to eq([['POST', 'www.googleapis.com', '/oauth2/v4/token', nil, 'mint']])
    expect(AiUsage.count).to be_zero
  end

  it 'rejects an unusable own endpoint before transport and without switching to a sibling' do
    own_access
    organisation.update_column(:embedding_api_base, 'https://127.0.0.1/v1')
    refused { query }
    expect(organisation.reload.ai_available_for?(:semantic_search)).not_to be_available
    expect(factory.activation_recipients(organisation).keys & %i[search indexing]).to be_empty
  end

  it 'checks the current selection before Vertex token exchange and prediction' do
    chosen.update_columns(provider: 'google', access_token: wire.service_account,
                          additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' })
    package.update_columns(embedding_model: 'gemini-embedding-001')
    use_package
    expect(query.size).to eq(1536)
    expect(wire.calls).to eq([['POST', 'www.googleapis.com', '/oauth2/v4/token', nil, 'mint'],
                              ['POST', 'europe-west3-aiplatform.googleapis.com',
                               '/v1/projects/sample/locations/europe-west3/publishers/google/models/gemini-embedding-001:predict',
                               'gemini-embedding-001', 'vertex']])
    expect(wire.requested_dimensions).to eq([1536])
    held = factory.for_embeddings(organisation, space: :active)
    chosen.update_columns(enabled: false)
    refused { held.embed(text: 'example') }
    expect(AiUsage.pluck(:ai_credential_id)).to eq([chosen.id])
  end
end
