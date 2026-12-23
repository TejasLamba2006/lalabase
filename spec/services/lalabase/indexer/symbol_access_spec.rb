# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Lalabase::Indexer::SymbolPersistence, :ci_guard, :chat_wire, :aggregate_failures do
  let(:factory) { Lalabase::Llm::Factory }
  let(:organisation) do
    create(:organisation, code_indexing_enabled: true, embedding_provider: 'openai',
                          embedding_access_token: wire.key('owner'), embedding_model: 'text-embedding-3-small',
                          embedding_dims: 1536)
  end
  let(:repository) do
    create(:project_repository, organisation: organisation, project: create(:project, organisation: organisation))
  end
  let(:symbol) do
    { symbol_type: 'method', name: 'bar', qualified_name: 'Foo#bar', file_path: 'app/foo.rb',
      start_line: 2, end_line: 5, signature: 'def bar; end', language: 'ruby' }
  end

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  def persist(provider)
    described_class.persist(repo: repository, embed_provider: provider, symbols: [symbol])
  end

  def expect_rejected(provider, error = Lalabase::Llm::Factory::MissingCredentialError)
    expect { persist(provider) }.to raise_error(error)
    expect(wire.calls).to be_empty
    expect(CodeSymbol.count).to be_zero
    expect(ContentEmbedding.count).to be_zero
    expect(AiUsage.count).to be_zero
  end

  it 'writes the repository owner’s configured model and vector through the SDK' do
    provider = factory.for_embeddings(organisation, space: :configured)
    expect(persist(provider)).to eq(1)
    expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'owner']])
    expect(wire.requested_dimensions).to eq([1536])
    saved = CodeSymbol.find_by!(project_repository: repository)
    embedding = ContentEmbedding.find_by!(embeddable: saved)
    expect(embedding).to have_attributes(organisation_id: organisation.id, embedding_provider: 'openai',
                                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536, indexed: true)
    expect(embedding.embedding.to_a.size).to eq(1536)
    expect(AiUsage.count).to be_zero
  end

  it 'refuses a full batch that repeats one symbol position before either table is written' do
    provider = factory.for_embeddings(organisation, space: :configured)
    symbols = [symbol, symbol.merge(name: 'baz', qualified_name: 'Foo#baz', signature: 'def baz; end')]
    wire.on_request = ->(_call) { { data: Array.new(2) { { index: 0, embedding: Array.new(1536, 0.1) } } } }

    expect { described_class.persist(repo: repository, embed_provider: provider, symbols:) }
      .to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
    expect(wire.calls.size).to eq(1)
    expect(CodeSymbol.count).to be_zero
    expect(ContentEmbedding.count).to be_zero
  end

  it 'keeps both rows with the repository owner under a foreign ambient tenant' do
    provider = factory.for_embeddings(organisation, space: :configured)
    owner_repo = repository
    ActsAsTenant.with_tenant(create(:organisation)) do
      expect(persist(provider)).to eq(1)
      expect(CodeSymbol.count).to be_zero
      expect(ContentEmbedding.count).to be_zero
    end
    expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'owner']])
    expect(CodeSymbol.where(project_repository: owner_repo).count).to eq(1)
    expect(ContentEmbedding.count).to eq(1)
    expect(AiUsage.count).to be_zero
  end

  it 'rejects a configured recipient belonging to another organisation before sending signatures' do
    credential = create(:ai_credential, :openai_compatible, :eu_company, access_token: wire.key('other'),
                                                                         api_base: 'https://other.example.com/v1')
    package = create(:ai_package, :with_tiers, embedding_credential: credential, embedding_model: 'other-model',
                                               embedding_dims: 1536, active: true)
    other = create(:organisation, ai_package: package, ai_package_tier_key: 'fast', code_indexing_enabled: true)
    provider = ActsAsTenant.with_tenant(other) { factory.for_embeddings(other, space: :configured) }
    expect_rejected(provider)
  end

  it 'rejects an active reader even if it currently matches the configured recipient' do
    space = create(:embedding_space, organisation: organisation, access_token: organisation.embedding_access_token)
    organisation.update!(active_embedding_space: space)
    expect_rejected(factory.for_embeddings(organisation, space: :active))
  end

  it 'rejects an adapter with no factory authorisation' do
    provider = Lalabase::Llm::OpenAiCompatibleProvider.new(api_key: wire.key('raw'), organisation: organisation,
                                                           uri_base: 'https://raw.example.com/v1', operator_endpoint: true,
                                                           embedding_model: 'raw-model', embedding_dims: 1536)
    expect_rejected(provider)
  end

  it 'rechecks the authorisation after the repository owner opts out' do
    provider = factory.for_embeddings(organisation, space: :configured)
    Organisation.find(organisation.id).update!(ai_enabled: false)
    expect_rejected(provider, Lalabase::Llm::AiDisabledError)
  end
end
