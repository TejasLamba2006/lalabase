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

    def texts_for_reindex
      ticket = create(:ticket, organisation:)
      %w[one two].map { |text| create(:fragment, organisation:, fragmentable: ticket, plain_text_content: text) }.sort_by(&:id)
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
        expect(AiUsage.sole.model_used).to eq(standard.fetch(name))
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
        expect(back.default_embedding_model).to eq(held.embedding_model)
        back.embed(text: 'one')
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

    it 'rejects a result for another input in standard search while still booking the request' do
      use('openai', model: 'vectors-wanted')
      wire.on_request = lambda do |_call|
        { data: [{ index: 1, embedding: Array.new(1536, 0.1) }], usage: { total_tokens: 7 } }
      end

      expect { Lalabase::QueryEmbedding.embed('one', organisation) }.to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
      expect(AiUsage.sole).to have_attributes(tokens_used: 7, action: 'semantic_search')
      expect(embedded.map { |call| call[3] }).to eq([standard.fetch('openai')])
    end

    it 'keeps the document searchable by words but does not store a prediction for another input' do
      use('openai', model: 'vectors-wanted')
      note = create(:note, organisation:, project: create(:project, organisation:), content: 'Some words.')
      position = 1
      wire.on_request = lambda do |_call|
        { data: [{ index: position, embedding: Array.new(1536, 0.1) }], usage: { total_tokens: 7 } }
      end

      EmbeddingProcessingService.new(note).process
      expect(note.fragments.sole.plain_text_content).to eq('Some words.')
      expect(ContentEmbedding.all).to be_empty
      expect(note.reload.embeddings_creation_flag).to be(false)
      expect(AiUsage.sole).to have_attributes(tokens_used: 7, action: 'document_indexing', model_used: standard.fetch('openai'))

      next_operation
      position = 0
      EmbeddingProcessingService.new(note).process
      expect(ContentEmbedding.sole.embeddable_id).to eq(note.fragments.sole.id)
      expect(note.reload).to have_attributes(embeddings_creation_flag: true, embedding_creation_error: nil)
      expect(AiUsage.sum(:tokens_used)).to eq(14)
      expect(AiUsage.distinct.pluck(:model_used)).to eq([ContentEmbedding.sole.embedding_model])
    end

    %i[answer failure].each do |outcome|
      it "protects a replacement in the standard index from a late #{outcome}", :aggregate_failures do
        use('openai', model: 'vectors-wanted')
        meeting = create(:meeting, organisation:, project: create(:project, organisation:), create_embeddings: true, transcript: 'Original.', notes: nil)
        wire.on_request = lambda do |_call|
          if embedded.size == 1
            next_operation
            replacement = Meeting.find(meeting.id)
            replacement.update!(transcript: 'Replacement.')
            EmbeddingProcessingService.new(replacement).process
            next_operation
            raise Errno::ECONNRESET if outcome == :failure
          end
          nil
        end

        EmbeddingProcessingService.new(meeting).process
        expect(embedded.size).to eq(2)
        expect(meeting.reload).to have_attributes(embeddings_creation_flag: true, embedding_creation_error: nil)
        expect(meeting.fragments.sole.plain_text_content).to eq('Replacement.')
        expect(ContentEmbedding.pluck(:embeddable_id)).to eq([meeting.fragments.sole.id])
        expect(AiUsage.sum(:tokens_used)).to eq(outcome == :failure ? 3 : 6)
      end
    end

    { failure: Errno::ECONNRESET, pause: Lalabase::Llm::QuotaExceededError }.each do |outcome, error|
      it "keeps a completed standard index after a late #{outcome} for the same text", :aggregate_failures do
        use('openai', model: 'vectors-wanted')
        note = create(:note, organisation:, project: create(:project, organisation:), content: 'Shared text.')
        wire.on_request = lambda do |_call|
          next unless embedded.size == 1

          next_operation
          EmbeddingProcessingService.new(Note.find(note.id)).process
          next_operation
          raise error
        end

        EmbeddingProcessingService.new(note).process
        expect(embedded.size).to eq(2)
        expect(ContentEmbedding.sole.embeddable_id).to eq(note.fragments.sole.id)
        expect(note.reload).to have_attributes(embeddings_creation_flag: true, embedding_creation_error: nil)
        expect(AiUsage.sole.tokens_used).to eq(3)
      end
    end

    it 'does not finish or send the rest of a document edited during the first request', :aggregate_failures do
      use('openai', model: 'vectors-wanted')
      note = create(:note, organisation:, project: create(:project, organisation:), content: (['Word'] * 400).join(' ').concat('. ') * 2)
      wire.on_request = lambda do |_call|
        next_operation
        Note.find(note.id).update!(content: 'Replacement.') if embedded.size == 1
        nil
      end

      EmbeddingProcessingService.new(note).process
      expect(note.fragments.count).to be > 1
      expect(embedded.size).to eq(1)
      expect(note.reload.embeddings_creation_flag).to be_nil
      expect(ContentEmbedding.all).to be_empty
      expect(AiUsage.sole.tokens_used).to eq(3)
    end

    it 'recognises an edit with an unchanged timestamp while the provider is working' do
      use('openai', model: 'vectors-wanted')
      meeting = create(:meeting, organisation:, project: create(:project, organisation:), create_embeddings: true, transcript: 'Original.', notes: nil)
      wire.on_request = lambda do |_call|
        Meeting.find(meeting.id).update_columns(transcript: 'Changed.', plain_text_version: 'Changed.')
        nil
      end

      EmbeddingProcessingService.new(meeting).process
      expect(Meeting.find(meeting.id).updated_at).to eq(meeting.updated_at)
      expect(ContentEmbedding.all).to be_empty
      expect(meeting.reload.embeddings_creation_flag).to be_nil
    end

    it 'keeps the answer when only the title of a note changes during the request' do
      use('openai', model: 'vectors-wanted')
      note = create(:note, organisation:, project: create(:project, organisation:), content: 'Unchanged.')
      wire.on_request = lambda do |_call|
        Note.find(note.id).update!(title: 'New title')
        nil
      end

      EmbeddingProcessingService.new(note).process
      expect(ContentEmbedding.sole.embeddable_id).to eq(note.fragments.sole.id)
      expect(note.reload.embeddings_creation_flag).to be(true)
    end

    it 'does not let a stale empty meeting purge a newer standard index', :aggregate_failures do
      use('openai', model: 'vectors-wanted')
      empty = create(:meeting, organisation:, project: create(:project, organisation:), create_embeddings: true, transcript: nil, notes: nil)
      current = Meeting.find(empty.id)
      current.update!(transcript: 'New words.')
      EmbeddingProcessingService.new(current).process
      id = current.fragments.sole.id
      next_operation
      EmbeddingProcessingService.new(empty).process
      expect(embedded.size).to eq(1)
      expect(Fragment.ids).to eq([id])
      expect(ContentEmbedding.pluck(:embeddable_id)).to eq([id])
    end

    it 'rejects extra predictions for a single Vertex query while still booking the request' do
      use('google', model: 'vectors-wanted')
      wire.on_request = lambda do |call|
        next if call.last == 'mint'

        { predictions: Array.new(2) { { embeddings: { values: Array.new(1536, 0.1), statistics: { token_count: 7 } } } } }
      end

      expect { Lalabase::QueryEmbedding.embed('one', organisation) }.to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
      expect(AiUsage.sole).to have_attributes(tokens_used: 7, action: 'semantic_search')
    end

    { duplicate: [0, 0], boolean: [0, false] }.each do |kind, positions|
      it "rejects #{kind} positions in a standard rebuild and books the request" do
        use('openai', model: 'vectors-wanted')
        texts_for_reindex
        wire.on_request = lambda do |_call|
          { data: positions.map { |index| { index:, embedding: Array.new(1536, 0.1) } }, usage: { total_tokens: 7 } }
        end

        expect { Embeddings::OrganisationReindexer.call(organisation:, metered: true) }.to raise_error(Lalabase::Llm::Provider::InvalidEmbeddingError)
        expect(ContentEmbedding.all).to be_empty
        expect(AiUsage.sole).to have_attributes(tokens_used: 7, model_used: standard.fetch('openai'))
        expect(embedded.map { |call| call[3] }).to eq([standard.fetch('openai')])
      end
    end

    it 'associates out-of-order results with their inputs and books the held OpenAI model on rollback' do
      package = use('openai', model: 'vectors-wanted')
      held = serve('openai', model: 'text-embedding-ada-002', credential: package.embedding_credential, retired_at: 1.day.ago)
      active = serve('openai', model: standard.fetch('openai'), credential: package.embedding_credential)
      fragments = texts_for_reindex
      wire.on_request = lambda do |_call|
        { data: [1, 0].map { |i| { index: i, embedding: Array.new(1536, i + 1.0) } }, usage: { total_tokens: 7 } }
      end

      Embeddings::OrganisationReindexer.call(organisation:, metered: true, target_space: held, rollback: true, delta: true)
      expect(embedded.map { |call| call[3] }).to eq([held.embedding_model])
      expect(wire.requested_dimensions).to eq([nil])
      expect(AiUsage.sole).to have_attributes(tokens_used: 7, model_used: held.embedding_model)
      expect(active.content_embeddings).to be_empty
      stored = held.content_embeddings.order(:embeddable_id).pluck(:embeddable_id, :embedding)
      expect(stored.map { |id, vector| [id, vector.first] }).to eq(fragments.map(&:id).zip([1.0, 2.0]))
    end

    it 'uses the held Vertex model and its dimensions for every request of a rollback' do
      package = use('google', model: 'vectors-wanted')
      held = serve('google', model: 'text-embedding-005', credential: package.embedding_credential, embedding_dims: 768, retired_at: 1.day.ago)
      active = serve('google', model: standard.fetch('google'), credential: package.embedding_credential)
      fragments = texts_for_reindex
      wire.dimensions = 768
      # Each prediction has its own check of the current access and quota.
      wire.on_request = lambda do |_call|
        next_operation
        nil
      end

      Embeddings::OrganisationReindexer.call(organisation:, metered: true, target_space: held, rollback: true, delta: true)
      expect(embedded.map { |call| call[3] }).to eq([held.embedding_model] * 2)
      expect(wire.requested_dimensions).to eq([768, 768])
      expect(AiUsage.sole).to have_attributes(tokens_used: 6, model_used: held.embedding_model)
      expect(active.content_embeddings).to be_empty
      expect(held.content_embeddings.pluck(:embeddable_id)).to match_array(fragments.map(&:id))
    end

    it 'discards the last response after the reindex destination changes, while metering the original access', :aggregate_failures do
      package = use('openai_compatible', model: 'vectors-wanted')
      texts_for_reindex
      wire.on_request = lambda do |_call|
        next_operation
        package.update!(embedding_model: 'new-destination')
        nil
      end

      expect { Embeddings::OrganisationReindexer.call(organisation:, metered: true) }.to raise_error(factory::MissingCredentialError)
      expect(embedded.size).to eq(1)
      expect(ContentEmbedding.all).to be_empty
      expect(AiUsage.sole).to have_attributes(model_used: 'vectors-wanted', tokens_used: 3, metadata: include('fragment_count' => 0))
    end

    it 'does not send or recreate a fragment removed during the previous Vertex request' do
      use('google', model: 'vectors-wanted')
      first, removed = texts_for_reindex
      wire.on_request = lambda do |call|
        next_operation
        removed.destroy! if call[2].end_with?(':predict') && embedded.size == 1
        nil
      end

      result = Embeddings::OrganisationReindexer.call(organisation:, metered: true)
      expect(Fragment.ids).to eq([first.id])
      expect(embedded.size).to eq(1)
      expect(ContentEmbedding.pluck(:embeddable_id)).to eq([first.id])
      expect(result.fetch('Fragment')).to have_attributes(reindexed: 1, skipped: 1)
      expect(AiUsage.sole).to have_attributes(tokens_used: 3, metadata: include('fragment_count' => 1))
    end

    it 'discards a stale part of an OpenAI answer without shifting the remaining vectors or losing usage' do
      use('openai', model: 'vectors-wanted')
      changed, kept = texts_for_reindex
      wire.on_request = lambda do |_call|
        changed.update!(plain_text_content: 'Updated while away')
        { data: [1, 0].map { |index| { index:, embedding: Array.new(1536, index + 1.0) } }, usage: { total_tokens: 7 } }
      end

      result = Embeddings::OrganisationReindexer.call(organisation:, metered: true)
      expect(ContentEmbedding.pluck(:embeddable_id, :embedding).map { |id, vector| [id, vector.first] }).to eq([[kept.id, 2.0]])
      expect(result.fetch('Fragment')).to have_attributes(reindexed: 1, skipped: 1)
      expect(AiUsage.sole).to have_attributes(tokens_used: 7, metadata: include('fragment_count' => 1))
      wire.on_request = nil
      next_operation
      Embeddings::OrganisationReindexer.call(organisation:, metered: true)
      expect(ContentEmbedding.find_by!(embeddable_id: changed.id).source_hash).to eq(ContentEmbedding.source_hash_for(changed.plain_text_content))
    end

    it 'splits a standard OpenAI rebuild by input bytes and books all requests in one run' do
      use('openai', model: 'vectors-wanted')
      project = create(:project, organisation:)
      create_list(:project_capability, 40, project:, description: 'ä' * 4000)
      wire.on_request = lambda do |_call|
        next_operation
        nil
      end

      result = Embeddings::OrganisationReindexer.call(organisation:, metered: true)
      expect(result.fetch('ProjectCapability')).to have_attributes(reindexed: 40, skipped: 0)
      expect(embedded.size).to eq(2)
      expect(AiUsage.quota_counted.sole).to have_attributes(tokens_used: 6, metadata: include('fragment_count' => 40))
    end

    it 'stores and meters successful Vertex predictions so a retry resumes at the failed text', :aggregate_failures do
      use('google', model: 'vectors-wanted')
      first, second = texts_for_reindex
      wire.on_request = lambda do |call|
        next_operation
        wire.status = '503 Service Unavailable' if call[2].end_with?(':predict') && embedded.size == 2
        nil
      end

      reindex = -> { Embeddings::OrganisationReindexer.call(organisation:, metered: true) }
      expect { reindex.call }.to raise_error(Lalabase::Llm::Provider::Error, /503/)
      expect(embedded.map { |call| call[3] }).to eq([standard.fetch('google')] * 2)
      expect(ContentEmbedding.pluck(:embeddable_id)).to eq([first.id])
      expect(AiUsage.quota_counted.sole).to have_attributes(tokens_used: 3, model_used: standard.fetch('google'), metadata: include('fragment_count' => 1))

      wire.status = '200 OK'
      next_operation
      expect(reindex.call.fetch('Fragment')).to have_attributes(reindexed: 1, skipped: 1)
      expect(ContentEmbedding.pluck(:embeddable_id)).to match_array([first.id, second.id])
      expect(embedded.size).to eq(3)
      expect(AiUsage.quota_counted.sum(:tokens_used)).to eq(6)
    end

    {
      'an error body' => { error: { message: 'No model loaded' } },
      'an empty result reporting zero tokens' => { data: [], usage: { total_tokens: 0 } },
      'an answer for another input' => { data: [{ index: 1, embedding: Array.new(1536, 0.1) }] }
    }.each do |description, response|
      it "spends no quota on #{description} without billable usage", :aggregate_failures do
        use('openai_compatible', model: 'vectors-wanted')
        wire.on_request = ->(_) { response }
        expect { Lalabase::QueryEmbedding.embed('question', organisation) }.to raise_error(Lalabase::Llm::Provider::EmbeddingResponseError)

        note = create(:note, organisation:, project: create(:project, organisation:), content: 'Some words.')
        next_operation
        EmbeddingProcessingService.new(note).process
        expect(note.reload.embeddings_creation_flag).to be(false)
        expect(ContentEmbedding.all).to be_empty
        expect(AiUsage.quota_counted).to be_empty
      end
    end

    it 'still accepts an ordered response without position fields from a compatible endpoint' do
      use('openai_compatible', model: 'vectors-wanted')
      texts_for_reindex
      count = 2
      wire.on_request = ->(_call) { { data: Array.new(count) { { embedding: Array.new(1536, 0.1) } }, usage: { total_tokens: 7 } } }
      Embeddings::OrganisationReindexer.call(organisation:, metered: true)
      expect(ContentEmbedding.where(embedding_model: 'vectors-wanted').count).to eq(2)
      next_operation
      count = 1
      expect(Lalabase::QueryEmbedding.embed('one', organisation).length).to eq(1536)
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
