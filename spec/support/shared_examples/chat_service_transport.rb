# frozen_string_literal: true

# Run each service with the real factory, provider and usage writer. The
# including group supplies the service call, its expected output and reply.
RSpec.shared_examples 'a chat service with explicit access' do |tier_key, searches: 0|
  context 'with the real chat transport', :chat_wire do
    let(:expected_searches) { searches }
    let(:package) { create(:ai_package, :with_tiers, active: true) }

    before do
      create(:ai_credential, :active, :not_metered, access_token: wire.key('system'))
      wire.reply = service_reply
      if expected_searches.positive?
        # A suggested ticket triggers its own search for a duplicate.
        wire.on_request = lambda do |call|
          next unless call[2] == '/v1/embeddings'

          { data: [{ embedding: Array.new(1536, 0.1) }], usage: { total_tokens: 4 } }
        end
      end
    end

    def choose_package
      %w[fast thorough].each do |key|
        package.tier_for(key).chat_credential.update!(access_token: wire.key(key), default_model: "gpt-#{key}")
      end
      if expected_searches.positive?
        credential = package.embedding_credential
        credential.update!(access_token: wire.key('search'), included_in_quota: false)
        package.update!(embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
        space = create(:embedding_space, organisation: organisation, ai_credential_id: credential.id)
        organisation.update!(active_embedding_space: space)
      end
      organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')
    end

    def expect_response_via(marker, credential: nil)
      run_service.call
      assert_run_succeeded.call
      chat = ['POST', 'api.openai.com', '/v1/chat/completions', "gpt-#{marker}", marker]
      search = ['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'search']
      expect(wire.calls).to eq([chat] + [search] * expected_searches)
      search_usage = AiUsage.where(action: 'semantic_search')
      expect(search_usage.count).to eq(expected_searches)
      expect(search_usage.pluck(:ai_credential_id)).to eq([organisation.ai_package&.embedding_credential_id] * expected_searches) if expected_searches.positive?
      expect(AiUsage.where.not(action: 'semantic_search').sole).to have_attributes(
        organisation_id: organisation.id, ai_credential_id: credential&.id, provider: 'openai',
        model_used: "gpt-#{marker}", tokens_used: 6
      )
    end

    it 'uses the chosen own model and excludes the call from system quota' do
      organisation.update!(ai_provider: 'openai', ai_access_token: wire.key('own'), preferred_chat_model: 'gpt-own')
      if expected_searches.positive?
        space = create(:embedding_space, organisation: organisation, access_token: wire.key('search'))
        organisation.update!(embedding_provider: 'openai', embedding_access_token: space.access_token, active_embedding_space: space)
      end
      expect_response_via('own')
      expect(AiUsage.quota_counted.count).to be_zero
    end

    it 'does not send or bill a request without an own model' do
      organisation.update!(ai_provider: 'openai', ai_access_token: wire.key('own'), preferred_chat_model: nil)
      run_service.call
      expect(service_error).to eq(I18n.t('shared.ai.unavailable.missing_model'))
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end

    it 'does not send or bill a request with only a system account' do
      run_service.call
      expect(service_error).to eq(I18n.t('shared.ai.unavailable.no_chat_access'))
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end

    it "inherits the model of the exact #{tier_key} tier credential" do
      choose_package
      expect_response_via(tier_key, credential: package.tier_for(tier_key).chat_credential)
      expect(AiUsage.quota_counted.count).to eq(1)
    end
  end
end
