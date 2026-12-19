# frozen_string_literal: true

require 'rails_helper'

# The access page and the opt-in must agree with the first real request.
# Only the network boundary is replaced. Activation runs its normal backfill.
RSpec.describe 'Independent search access', :ci_guard, :chat_wire, :real_transactions, :aggregate_failures, type: :request do
  let(:organisation) { create(:organisation, :ai_disabled) }
  let(:locale) { 'de' }
  let(:admin) { create(:user, language_preference: locale) }
  let(:standard) { create(:ai_credential, :active, :embedding_only, access_token: wire.key('other'), display_name: 'Other service') }
  let(:own_path) { organisation_ai_configuration_path(organisation) }
  let(:activation_path) { activate_organisation_ai_settings_path(organisation) }
  let(:access_path) { organisation_ai_settings_path(organisation, package_mode: 'custom') }
  let(:package_path) { organisation_ai_settings_path(organisation, package_mode: 'packages') }
  let(:overview_path) { organisation_ai_overview_path(organisation) }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    ActsAsTenant.current_tenant = organisation
    create(:membership, organisation:, user: admin, role: create(:admin_role, organisation:), active: true)
    allow(EmbeddingProcessingJob).to receive(:perform_later).and_call_original
    allow(ProjectIndexerJob).to receive(:perform_later).and_call_original
    sign_in admin
    clear_enqueued_jobs
  end

  def view(path)
    # Compare independent requests without combining their equivalent layout reads.
    Prosopite.finish
    Prosopite.scan
    get path
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body).at_css('main')
  end

  def own_chat
    organisation.update!(ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-test')
  end

  def search_recipients(page)
    page.css('li').map { |item| item.text.squish }.grep(/\ASemantische Suche\b/)
  end

  def expect_no_backfill
    expect(enqueued_jobs.pluck(:job) & [EmbeddingProcessingJob, ProjectIndexerJob, Embeddings::ReindexOrganisationJob]).to be_empty
    expect(wire.calls).to be_empty
    expect(AiUsage.count).to be_zero
    expect(ContentEmbedding.count).to be_zero
  end

  { 'de' => 'Semantische Suche nicht eingerichtet', 'en' => 'Semantic search is not set up' }.each do |language, notice|
    context "in #{language}" do
      let(:locale) { language }

      it 'shows the full-text alternative and package link before and after activating chat alone' do
        own_chat
        space = create(:embedding_space, organisation:, ai_credential_id: standard.id)
        organisation.update!(active_embedding_space: space)
        project = create(:project, organisation:)
        create(:note, organisation:, project:, create_embeddings: true, plain_text_version: 'Example')
        original = organisation.reload.attributes
        stored = space.attributes
        clear_enqueued_jobs
        [view(access_path), view(overview_path).at_css('#ai_activation')].each do |page|
          expect(page.text.squish).to include(notice, 'Anthropic')
          expect(page.text).to match(/Volltext|full[- ]text/i)
          expect(page.text).not_to match(/OpenAI|Other service/)
          expect(page.css('a').map { |link| link['href'] }).to include(package_path)
        end
        expect(organisation.reload.attributes == original).to be(true)
        expect_no_backfill

        post activation_path
        expect(response).to redirect_to(overview_path)
        expect(organisation.reload.ai_enabled?).to be(true)
        expect(organisation.ai_available_for?(:chat)).to be_available
        expect(organisation.ai_available_for?(:semantic_search)).not_to be_available
        expect(organisation.active_embedding_space).to eq(space)
        expect(space.reload.attributes == stored).to be(true)
        expect(EmbeddingSpace.count).to eq(1)
        expect(view(overview_path).at_css('#ai_activation').text).to include(notice)
        expect(view(access_path).text).to include(notice)
        expect_no_backfill
      end

      it 'identifies a chosen but unusable search access without promising a recipient' do
        own_chat
        standard
        organisation.update_columns(embedding_provider: 'openai_compatible', embedding_api_base: nil,
                                    embedding_access_token: wire.key('blocked'), embedding_model: 'unavailable-vector')
        problem = locale == 'de' ? 'Semantische Suche nicht verfügbar' : 'Semantic search is unavailable'
        [view(access_path), view(overview_path).at_css('#ai_activation')].each do |page|
          expect(page.text).to include(problem, 'Anthropic')
          expect(page.text).not_to include(notice)
          expect(page.text).not_to match(/OpenAI|Other service/)
        end
        expect_no_backfill
      end
    end
  end

  it 'discloses missing search on the chat form and never offers to edit the search key there' do
    standard
    own_chat
    original = organisation.reload.attributes
    page = view(own_path)
    expect(page.text).to include('Semantische Suche nicht eingerichtet', 'Volltextsuche')
    expect(page.css('a').map { |link| link['href'] }).to include(package_path)
    expect(page.css('[name*="embedding"]')).to be_empty
    expect(organisation.reload.attributes == original).to be(true)
    expect(wire.calls).to eq([['GET', 'api.anthropic.com', '/v1/models', nil, 'chat']])
    expect(AiUsage.count).to be_zero
  end

  it 'preserves an independent search when saving chat and ignores submitted search fields' do
    standard
    organisation.update!(embedding_provider: 'openai_compatible', embedding_api_base: 'https://vectors.example.com/v1',
                         embedding_access_token: wire.key('chosen'), embedding_model: 'own-vector', embedding_dims: 1536)
    original = organisation.reload.attributes.select { |name, _| name.start_with?('embedding_') }
    expect(original.keys).to include('embedding_access_token', 'embedding_provider')
    patch own_path, params: { ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-test',
                              embedding_provider: 'openai', embedding_access_token: wire.key('other') }
    expect(response).to redirect_to(own_path)
    expect(organisation.reload.attributes.slice(*original.keys) == original).to be(true)
    expect(organisation.ai_provider).to eq('anthropic')
    expect(wire.calls).to be_empty
    post activation_path
    expect(organisation.reload.ai_available_for?(:chat)).to be_available
    expect(Lalabase::QueryEmbedding.embed('example', organisation).size).to eq(1536)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings own-vector chosen]])
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used)).to eq([['semantic_search', nil, 3]])
  end

  [true, false].each do |pinned|
    it "does not allow activation on the strength of a #{pinned ? 'pinned' : 'historical'} space alone" do
      standard
      space = create(:embedding_space, organisation:, ai_credential_id: pinned ? standard.id : nil)
      organisation.update!(active_embedding_space: space)
      original = organisation.reload.attributes
      page = view(overview_path)
      expect(page.at_css('#ai_activation').text).not_to match(/OpenAI|Other service/)
      expect(page.css('form').map { |form| form['action'] }).not_to include(activation_path)
      post activation_path
      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      expect(organisation.reload.attributes == original).to be(true)
      expect(Activity.where(action: 'ai_activated')).to be_empty
      expect_no_backfill
    end
  end

  it 'allows dictation alone without activating an operator search default' do
    standard
    create(:ai_credential, :speech, display_name: 'Voice service')
    page = view(overview_path)
    expect(page.at_css('#ai_activation').text).to include('Diktat', 'Voice service', 'Für den Chat fehlt', 'Semantische Suche nicht eingerichtet')
    expect(page.at_css('#ai_activation').text).not_to match(/OpenAI|Other service/)
    post activation_path
    expect(response).to redirect_to(overview_path)
    expect(organisation.reload.ai_available_for?(:dictation)).to be_available
    expect(organisation.ai_available_for?(:chat)).not_to be_available
    expect(organisation.ai_available_for?(:semantic_search)).not_to be_available
    expect(organisation.active_embedding_space_id).to be_nil
    expect(EmbeddingSpace.count).to be_zero
    expect_no_backfill
  end

  it 'keeps a separately configured search usable without chat and shows only its host' do
    standard
    organisation.update!(embedding_provider: 'openai_compatible', embedding_api_base: 'https://vectors.example.com/private/v1',
                         embedding_access_token: wire.key('chosen'), embedding_model: 'own-vector', embedding_dims: 1536)
    overview = view(overview_path)
    expect(overview.at_css('#ai_overview_rows').text).to include('Chat nicht eingerichtet')
    [view(access_path), overview.at_css('#ai_activation')].each do |page|
      expect(search_recipients(page)).to eq(['Semantische Suche, Indexierung · vectors.example.com · Verarbeitungsort unbekannt'])
      expect(page.text).not_to match(%r{private/v1|Other service|OpenAI})
    end
    expect(wire.calls).to be_empty
    post activation_path
    expect(response).to redirect_to(overview_path)
    expect(organisation.reload.ai_available_for?(:chat)).not_to be_available
    expect(organisation.ai_available_for?(:semantic_search)).to be_available
    expect(organisation.active_embedding_space_id).to eq(EmbeddingSpace.sole.id)
    expect(Lalabase::QueryEmbedding.embed('example', organisation).size).to eq(1536)
    expect(wire.calls).to eq([%w[POST vectors.example.com /private/v1/embeddings own-vector chosen]])
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used)).to eq([['semantic_search', nil, 3]])
  end

  it 'distinguishes identical public labels by endpoint and shows the known region of the package access' do
    chosen = create(:ai_credential, :openai_compatible, :eu_company, :embedding_only, api_base: 'https://chosen.example.com/v1',
                                                                                      display_name: 'Vector service', access_token: wire.key('chosen'))
    create(:ai_credential, :openai_compatible, :active, :embedding_only, api_base: 'https://other.example.com/v1',
                                                                         display_name: 'Vector service', access_token: wire.key('other'))
    package = create(:ai_package, :with_tiers, embedding_credential: chosen, embedding_model: 'package-vector',
                                               embedding_dims: 1536, active: true)
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
    [view(access_path), view(overview_path).at_css('#ai_activation')].each do |page|
      expect(search_recipients(page)).to eq(['Semantische Suche, Indexierung · Vector service (chosen.example.com) · Verarbeitungsort EU'])
      expect(page.text).not_to include('other.example.com')
    end
    expect(wire.calls).to be_empty
    post activation_path
    expect(response).to redirect_to(overview_path)
    expect(Lalabase::QueryEmbedding.embed('example', organisation.reload).size).to eq(1536)
    expect(wire.calls).to eq([%w[POST chosen.example.com /v1/embeddings package-vector chosen]])
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used)).to eq([['semantic_search', chosen.id, 3]])
  end
end
