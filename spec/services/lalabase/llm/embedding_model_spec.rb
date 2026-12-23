# frozen_string_literal: true

require 'rails_helper'

# Which model name a request for vectors carries. An adapter sends the one it was
# built with. What the standard way of an organisation has always sent is decided
# in front of the adapter, by the factory, and stays what it was.
RSpec.describe 'The model of an embedding request', :chat_wire, :ci_guard do
  let(:factory) { Lalabase::Llm::Factory }

  adapters = {
    'openai' => { klass: Lalabase::Llm::OpenAiProvider, options: {} },
    'openai_compatible' => { klass: Lalabase::Llm::OpenAiCompatibleProvider,
                             options: { uri_base: 'https://vectors.example.com/v1', operator_endpoint: true } },
    'google' => { klass: Lalabase::Llm::GoogleVertexProvider,
                  options: { additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' } } }
  }

  def build_adapter(name, model, klass:, options:)
    key = name == 'google' ? wire.service_account : wire.key('direct')
    klass.new(api_key: key, embedding_model: model, **options)
  end

  # The requests that carried a text, without the exchange of a Google token.
  def embedded = wire.calls.reject { |call| call.last == 'mint' }

  adapters.each do |name, setup|
    describe "the #{name} adapter" do
      calls = {
        'embed' => ->(adapter, **options) { adapter.embed(text: 'one', **options) },
        'embed_with_usage' => ->(adapter, **options) { adapter.embed_with_usage(text: 'one', **options) },
        'embed_batch' => ->(adapter, **options) { adapter.embed_batch(texts: ['one'], **options) },
        'embed_batch_with_usage' => ->(adapter, **options) { adapter.embed_batch_with_usage(texts: ['one'], **options) }
      }

      calls.each do |method, call|
        it "sends the model it was built with through #{method}, and names the same one for the stamp" do
          %w[vectors-red vectors-blue].each do |model|
            wire.calls.clear
            adapter = build_adapter(name, model, **setup)
            call.call(adapter)
            expect(embedded.map { |request| request[3] }).to eq([model])
            expect(adapter.default_embedding_model).to eq(model)
          end
        end

        it "lets a named model go first through #{method}" do
          call.call(build_adapter(name, 'vectors-red', **setup), model: 'vectors-named')
          expect(embedded.map { |request| request[3] }).to eq(['vectors-named'])
        end

        { 'no' => nil, 'an empty' => '', 'a blank' => " \n" }.each do |word, model|
          it "refuses #{method} with #{word} model before any request, the one for a token included" do
            adapter = build_adapter(name, model, **setup)
            expect { call.call(adapter) }.to raise_error(Lalabase::Llm::Provider::Error, /model/i)
            expect(wire.calls).to be_empty
            next if model.nil?

            expect { call.call(build_adapter(name, 'vectors-red', **setup), model:) }.to raise_error(Lalabase::Llm::Provider::Error, /model/i)
            expect(wire.calls).to be_empty
          end
        end
      end

      it 'answers an empty batch without a request, whatever the model is' do
        ['vectors-red', nil, ' '].each do |model|
          adapter = build_adapter(name, model, **setup)
          expect(adapter.embed_batch(texts: [])).to eq([])
          expect(adapter.embed_batch_with_usage(texts: [])).to eq(embeddings: [], total_tokens: 0)
        end
        expect(wire.calls).to be_empty
      end

      it 'never takes the model of its chat for a missing one' do
        adapter = build_adapter(name, nil, klass: setup[:klass], options: setup[:options].merge(chat_model: 'chat-model'))
        expect { adapter.default_embedding_model }.to raise_error(Lalabase::Llm::Provider::Error, /model/i)
        expect { adapter.embed(text: 'one') }.to raise_error(Lalabase::Llm::Provider::Error, /model/i)
        expect(wire.calls).to be_empty
      end
    end
  end

  # Every entry that existed before keeps its request, also where the package names
  # another model than the one the adapter always sent.
  describe 'the standard way of an organisation' do
    let(:organisation) { create(:organisation) }
    let(:standard) { { 'openai' => 'text-embedding-3-small', 'google' => 'gemini-embedding-001' } }

    before { ActsAsTenant.current_tenant = organisation }

    # Each request asks for the current access again, by design.
    def next_operation
      Prosopite.finish
      Prosopite.scan
    end

    def credential_for(name)
      case name
      when 'openai' then create(:ai_credential, :embedding_only, region: 'eu', access_token: wire.key('system'))
      when 'google'
        create(:ai_credential, :google, purpose: 'embedding', region: 'eu', access_token: wire.service_account,
                                        additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' })
      else
        create(:ai_credential, :openai_compatible, :embedding_only, access_token: wire.key('system'), api_base: 'https://vectors.example.com/v1')
      end
    end

    def use(name, model:, dims: 1536)
      package = create(:ai_package, :with_tiers, active: true, embedding_credential: credential_for(name), embedding_model: model, embedding_dims: dims)
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
      package
    end

    def serve(name, model:, credential:, **)
      row = create(:embedding_space, organisation:, embedding_provider: name, embedding_model: model, ai_credential_id: credential.id, **)
      organisation.update!(active_embedding_space: row)
      row
    end

    %w[openai google].each do |name|
      it "keeps sending what #{name} always sent when the package names another model" do
        use(name, model: 'vectors-wanted')
        writer = factory.for_embeddings(organisation, space: :configured)
        writer.embed(text: 'one')
        next_operation
        %w[one two].each { |text| writer.embed_batch_with_usage(texts: [text]).tap { next_operation } }
        reader = factory.for_embeddings(organisation, space: :active)
        reader.embed(text: 'one')
        next_operation
        Lalabase::QueryEmbedding.embed('one', organisation)
        next_operation

        expect(embedded.map { |call| call[3] }.uniq).to eq([standard.fetch(name)])
        stamp = { embedding_provider: name, embedding_model: standard.fetch(name), embedding_dims: 1536 }
        expect(Lalabase::Indexer::EmbeddingColumns.from(writer)).to eq(stamp)
        expect(factory.embedding_triple_for(organisation, package: :current)).to eq(stamp)
      end

      it "keeps the model of a stored #{name} space for its reader and for a return to it" do
        package = use(name, model: 'vectors-wanted')
        row = serve(name, model: standard.fetch(name), credential: package.embedding_credential)
        held = serve(name, model: 'vectors-earlier', credential: package.embedding_credential, retired_at: 1.day.ago)
        organisation.update!(active_embedding_space: row)

        Lalabase::QueryEmbedding.embed('one', organisation)
        back = factory.for_embedding_space(held, organisation, rollback: true)
        back.embed(text: 'one', model: held.embedding_model)
        expect(embedded.map { |call| call[3] }).to eq([standard.fetch(name), 'vectors-earlier'])
      end

      it "reports the wanted and the effective model of #{name} apart" do
        use(name, model: 'vectors-wanted')
        report = Embeddings::Preflight::Destination.call(organisation:)
        expect(report.report[:configured]).to include(provider: name, model: 'vectors-wanted')
        expect(report.report[:effective]).to include(provider: name, model: standard.fetch(name))
        expect(report.uncertainties).to include(:adapter_model_mismatch)
      end

      it "refuses a #{name} package without a model, and never fills in the standard one" do
        package = use(name, model: 'vectors-wanted')
        [nil, '', ' '].each do |model|
          package.update_columns(embedding_model: model)
          %i[active configured].each do |space|
            next_operation
            expect { factory.for_embeddings(organisation.reload, space:) }
              .to raise_error(factory::MissingCredentialError) { |error| expect(error.reason).to eq(:missing_embedding_model) }
          end
        end
        expect(wire.calls).to be_empty
        expect(AiUsage.count).to be_zero
      end
    end

    it 'sends the model of a compatible package as it stands' do
      use('openai_compatible', model: 'vectors-wanted')
      factory.for_embeddings(organisation, space: :configured).embed(text: 'one')
      Lalabase::QueryEmbedding.embed('one', organisation)
      expect(embedded.map { |call| call[3] }).to eq(%w[vectors-wanted] * 2)
    end

    it 'fills in the standard model of an own OpenAI access that names none, and of nothing else' do
      organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('own'), embedding_model: nil)
      factory.for_embeddings(organisation, space: :configured).embed(text: 'one')
      expect(embedded).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'own']])

      organisation.update_columns(embedding_provider: 'openai_compatible', embedding_api_base: 'https://vectors.example.com/v1')
      expect { factory.for_embeddings(organisation.reload, space: :configured) }
        .to raise_error(factory::MissingCredentialError) { |error| expect(error.reason).to eq(:missing_embedding_model) }
    end

    it 'does not repair an own Vertex access through an access of the operator' do
      create(:ai_credential, :google, :active, access_token: wire.service_account, region: 'eu')
      organisation.update_columns(embedding_provider: 'google', embedding_access_token: wire.service_account, embedding_model: 'vectors-wanted')
      expect { factory.for_embeddings(organisation.reload, space: :configured) }.to raise_error(factory::MissingCredentialError)
      expect(wire.calls).to be_empty
    end
  end
end
