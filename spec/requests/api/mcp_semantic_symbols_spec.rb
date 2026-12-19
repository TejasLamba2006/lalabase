# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Semantic code search', :ci_guard, :chat_wire, :aggregate_failures, type: :request do
  let(:organisation) do
    create(:organisation, ai_provider: 'anthropic', ai_access_token: wire.key('chat'),
                          preferred_chat_model: 'claude-selected')
  end
  let(:project) { create(:project, organisation: organisation) }
  let(:user) { create(:user) }
  let(:repo) { create(:project_repository, organisation: organisation, project: project) }
  let(:symbol) { create(:code_symbol, project_repository: repo, organisation: organisation, qualified_name: 'Shipping#send') }
  let(:token) { create(:personal_access_token, user: user, organisations: [organisation], read_only: true) }

  before do
    ActsAsTenant.with_tenant(organisation) do
      pin_exact_vector_scans
      create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation))
      create(:project_permission, user: user, project: project, chats_access: :read_only)
      create(:content_embedding, embeddable: symbol)
    end
  end

  def mcp_search(id = project.id)
    params = { name: 'search_code_symbols', arguments: { project_id: id, query: 'shipping' } }
    body = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: params }.to_json
    post '/api/mcp', params: body, headers: { 'Authorization' => "Bearer #{token.token}", 'CONTENT_TYPE' => 'application/json' }
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body).fetch('result')
  end

  def assistant_search
    ActsAsTenant.with_tenant(organisation) do
      chat = create(:chat, organisation: organisation, user: user)
      context = Lalabase::Tools::Context.new(chat: chat, actor: user, organisation: organisation,
                                             scope: Lalabase::Tools::Scope.for(chat: chat, actor: user))
      Lalabase::Tools::SearchCodeSymbols.execute(args: { query: 'shipping' }, context: context)
    end
  end

  def expect_searches(count, &)
    queries = capture_sql(&)
    expect(queries.count { |sql| sql.include?('JOIN content_embeddings') }).to eq(count)
  end

  shared_examples 'unavailable code search' do
    it 'explains the missing access to the MCP client without claiming there are no matches' do
      expect_searches(0) do
        result = mcp_search
        expect(result['isError']).to be(true)
        expect(result['_meta']).to eq('lalabase/code' => 'refused', 'lalabase/reason' => 'ai_unavailable')
        expect(result.dig('content', 0, 'text').to_s.include?('embedding unavailable')).to be(true)
      end
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end

    it 'reports the missing search to the assistant before looking for neighbours' do
      expect_searches(0) do
        result = assistant_search
        expect(result.reason).to eq(:ai_unavailable)
        expect(result.error).to include('embedding unavailable')
        expect(Array(result.citations).size).to be_zero
      end
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end

    it 'refuses a previously computed query vector before the direct symbol lookup' do
      ActsAsTenant.with_tenant(organisation) do
        expect_searches(0) do
          expect do
            CodeSymbol.semantic_search(organisation: organisation, repo_ids: [repo.id], embedding: Array.new(1536, 0.1), limit: 1)
          end.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
        end
      end
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end
  end

  context 'with no embedding credentials' do
    include_examples 'unavailable code search'
  end

  it 'reports the quota refusal without attributing the failure to the provider' do
    package = create(:ai_package, :with_tiers, active: true, embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    package.embedding_credential.update!(access_token: wire.key('metered'))
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast',
                         ai_quota_credits_override: 0, ai_quota_buffer_override: 0)

    expect_searches(0) do
      result = mcp_search
      expect(result['_meta']).to eq('lalabase/code' => 'refused', 'lalabase/reason' => 'ai_unavailable')
      expect(result.dig('content', 0, 'text')).to include('quota')
    end
    expect(wire.calls).to be_empty
    expect(AiUsage.count).to be_zero
  end

  it 'searches the reachable code once and books that access when configured' do
    organisation.update!(embedding_provider: 'openai', embedding_model: 'text-embedding-3-small',
                         embedding_dims: 1536, embedding_access_token: wire.key('chosen'))
    expect_searches(1) do
      result = mcp_search
      expect(result['_meta']).to eq('lalabase/kind' => 'ok')
      expect(result.dig('content', 0, 'text').to_s.include?(symbol.qualified_name)).to be(true)
    end
    expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'chosen']])
    expect(wire.requested_dimensions).to eq([1536])
    expect(AiUsage.pluck(:action, :provider, :ai_credential_id)).to eq([['semantic_search', 'openai', nil]])
  end

  it 'does not search or contact the configured provider for a project outside the reader’s reach' do
    organisation.update!(embedding_provider: 'openai', embedding_model: 'text-embedding-3-small',
                         embedding_dims: 1536, embedding_access_token: wire.key('chosen'))
    hidden = ActsAsTenant.with_tenant(organisation) do
      create(:project_repository, project: create(:project, organisation: organisation), organisation: organisation)
    end
    expect_searches(0) { expect(mcp_search(hidden.project_id).dig('_meta', 'lalabase/code')).to eq('not_found') }
    expect(wire.calls).to be_empty
    expect(AiUsage.count).to be_zero
  end

  [true, false].each do |bound|
    context "with a historical #{bound ? 'bound' : 'unbound'} space but no selection" do
      before do
        create(:ai_credential, :active, :not_metered, access_token: wire.key('default'))
        access = create(:ai_credential, :not_metered, access_token: wire.key('pinned')) if bound
        space = ActsAsTenant.with_tenant(organisation) do
          create(:embedding_space, organisation: organisation, ai_credential_id: access&.id)
        end
        organisation.update!(active_embedding_space: space)
      end

      include_examples 'unavailable code search'
    end
  end
end
