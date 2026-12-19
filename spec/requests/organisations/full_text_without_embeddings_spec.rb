# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Full text without semantic ranking', :ci_guard, :real_transactions, :chat_wire, :aggregate_failures, type: :request do
  let(:organisation) do
    create(:organisation, ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-test')
  end
  let(:user) { create(:user) }
  let(:project) { create(:project, organisation: organisation) }
  let(:version) { document_version(project, 'Visible document') }
  let(:notice) { I18n.t('shared.ai.quota.search_degraded', locale: locale) }
  let(:locale) { :de }
  let(:standard) { create(:ai_credential, :active, :not_metered, access_token: wire.key('standard')) }
  let(:embedding) { ['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'chosen'] }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    allow(EmbeddingProcessingJob).to receive(:perform_later).and_call_original
    ActsAsTenant.current_tenant = organisation
    create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation), active: true)
    create(:project_permission, user: user, project: project, documents_access: 'read_write')
    sign_in user
    expect(organisation.ai_available_for?(:chat)).to be_available
  end

  def document_version(target, title)
    owner = target.organisation
    document = create(:document, organisation: owner, project: target)
    create(:document_version, document: document, organisation: owner, title: title,
                              plain_text_version: 'Mondkrater').tap { |record| document.update!(current_version: record) }
  end

  def index(record)
    perform_enqueued_jobs(only: EmbeddingProcessingJob) do
      EmbeddingProcessingJob.perform_later(record_class: DocumentVersion, record_id: record.id)
    end
    expect(enqueued_jobs.pluck(:job)).not_to include(EmbeddingProcessingJob)
  end

  def search(term)
    post organisation_power_search_path(organisation_id: organisation.id, locale: locale),
         params: { power_search_query: term }
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body).at_css('main').text.squish
  end

  def configure
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('chosen'),
                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
  end

  def expect_pending
    expect(version.reload.embeddings_creation_flag).to be_nil
    expect(version.embedding_creation_error).to be_nil
    expect(ContentEmbedding.count).to be_zero
    expect(AiUsage.count).to be_zero
    expect(wire.calls).to be_empty
  end

  it 'respects each area even when another area of the same project is readable' do
    other = create(:project, organisation: organisation)
    create(:project_permission, user: user, project: other, tickets_access: 'read_only')
    index(document_version(other, 'Restricted document'))
    ticket = create(:ticket, organisation: organisation, project: project, creator: user, title: 'Restricted ticket')
    note = create(:note, organisation: organisation, project: project, creator: user, title: 'Restricted note')
    [ticket, note].each do |item|
      create(:fragment, organisation: organisation, fragmentable: item, plain_text_content: 'Mondkrater')
    end
    index(version)
    expect(DocumentPolicy.new(user, version.document)).to be_show
    expect(TicketPolicy.new(user, ticket)).not_to be_show
    expect(NotePolicy.new(user, note)).not_to be_show
    results = search('Mondkrater')
    expect(results).to include(notice, 'Visible document')
    expect(results).not_to include('Restricted document')
    expect(results).not_to include('Restricted ticket')
    expect(results).not_to include('Restricted note')
    expect(wire.calls).to be_empty
  end

  %i[de en].each do |language|
    context "in #{language}" do
      let(:locale) { language }

      it 'shows the limitation and only readable hits, even across tenants' do
        index(version)
        index(document_version(create(:project, organisation: organisation), 'Restricted document'))
        ActsAsTenant.with_tenant(create(:organisation, :ai_disabled)) do
          index(document_version(create(:project, organisation: ActsAsTenant.current_tenant), 'Foreign document'))
        end
        results = search('Mondkrater')
        expect(results).to include(notice, 'Visible document')
        expect(results).not_to include('Restricted document')
        expect(results).not_to include('Foreign document')
        expect(wire.calls).to be_empty
        expect(AiUsage.count).to be_zero
      end

      it 'explains a paused backlog on both admin pages without offering a futile retry' do
        index(version)
        membership = Membership.find_by!(user: user, organisation: organisation)
        membership.update!(role: create(:admin_role, organisation: organisation))
        message = language == :de ? 'Semantische Indexierung pausiert' : 'Semantic indexing paused'
        get organisation_ai_sync_status_path(organisation, locale: language)
        expect(response).to have_http_status(:ok)
        page = Nokogiri::HTML(response.body)
        expect(page.at_css('[data-index-summary-state]')['data-index-summary-state']).to eq('paused')
        expect(page.at_css('[data-index-summary-state]').text).to include(message)
        expect(page.css('form').map { |form| form['action'] }).not_to include(reprocess_embeddings_organisation_ai_sync_status_path(organisation))
        get organisation_ai_overview_path(organisation, locale: language)
        expect(response).to have_http_status(:ok)
        expect(Nokogiri::HTML(response.body).at_css('main').text).to include(message)
        expect(wire.calls).to be_empty
      end

      it 'does not label an ordinary empty result as an outage' do
        configure
        expect(search('Mondkrater')).not_to include(notice)
        expect(wire.calls).to eq([embedding])
        expect(AiUsage.pluck(:action, :ai_credential_id)).to eq([['semantic_search', nil]])
      end
    end
  end

  it 'meters only the in-flight fragment and keeps the remaining work pending on withdrawal' do
    configure
    version.update!(plain_text_version: "#{'Mondkrater ' * 300}Ende. #{'Sternwarte ' * 300}Ende.")
    wire.on_request = lambda do |_call|
      organisation.update_column(:embedding_access_token, nil)
      nil
    end

    index(version)
    expect(version.reload.fragments.count).to eq(2)
    expect(ContentEmbedding.count).to be_zero
    expect(version.embeddings_creation_flag).to be_nil
    expect(version.embedding_creation_error).to be_nil
    expect(wire.calls).to eq([embedding])
    expect(AiUsage.pluck(:action, :tokens_used, :ai_credential_id)).to eq([['document_indexing', 3, nil]])
    expect(search('Sternwarte')).to include(notice, 'Visible document')
    expect(wire.calls).to eq([embedding])
  end

  it 'uses full text if search access is withdrawn during the query request' do
    configure
    index(version)
    expect(wire.calls).to eq([embedding])
    wire.on_request = lambda do |_call|
      organisation.update_column(:embedding_access_token, nil)
      nil
    end

    expect(search('Mondkrater')).to include(notice, 'Visible document')
    expect(wire.calls).to eq([embedding, embedding])
    expect(AiUsage.where(action: 'semantic_search').count).to eq(1)
    expect(search('Mondkrater')).to include(notice, 'Visible document')
    expect(wire.calls).to eq([embedding, embedding])
  end

  it 'checks a prepared vector search at execution after opt-out' do
    configure
    index(version)
    params = { embeddable_type: 'Fragment', organisation: organisation,
               query_vector: Array.new(1536, 0.1), limit: 1 }
    prepared = Embeddings::NearestNeighbors.new(**params)
    expect(Embeddings::NearestNeighbors.call(**params).map(&:record)).to eq([version.fragments.sole])
    Organisation.find(organisation.id).update_column(:ai_enabled, false)
    expect { prepared.call }.to raise_error(Lalabase::Llm::AiDisabledError)
    expect(wire.calls).to eq([embedding])
    expect(AiUsage.count).to eq(1)
  end

  it 'replaces stale text and vectors, then resumes once through the existing manual catch-up' do
    configure
    index(version)
    expect(wire.calls).to eq([embedding])
    expect(version.reload.embeddings_creation_flag).to be(true)
    expect(ContentEmbedding.sole.embeddable_id).to eq(version.fragments.sole.id)
    expect(AiUsage.pluck(:action, :ai_credential_id)).to eq([['document_indexing', nil]])
    organisation.update!(embedding_access_token: nil)
    version.update!(plain_text_version: 'Sternwarte')
    index(version)
    expect(search('Sternwarte')).to include(notice, 'Visible document')
    expect(search('Mondkrater')).not_to include('Visible document')
    expect(version.reload.embeddings_creation_flag).to be_nil
    expect(version.embedding_creation_error).to be_nil
    expect(ContentEmbedding.count).to be_zero
    expect(wire.calls).to eq([embedding])
    expect(AiUsage.count).to eq(1)
    expect(EmbeddingReprocessingService.new(organisation.reload).call).to include(success: false, total_jobs: 0)
    expect(enqueued_jobs.pluck(:job)).not_to include(EmbeddingProcessingJob)
    configure
    perform_enqueued_jobs(only: EmbeddingProcessingJob) do
      expect(EmbeddingReprocessingService.new(organisation.reload).call).to include(success: true, total_jobs: 1)
    end
    expect(version.reload.embeddings_creation_flag).to be(true)
    expect(ContentEmbedding.sole.embeddable_id).to eq(version.fragments.sole.id)
    expect(wire.calls).to eq([embedding, embedding])
    expect(AiUsage.count).to eq(2)
  end

  it 'only searches the current upload while preserving the previous version and its vector' do
    configure
    index(version)
    document = version.document
    old_fragment = version.fragments.sole
    organisation.update!(embedding_access_token: nil)
    allow(DocumentVersionProcessingJob).to receive(:perform_later).and_call_original
    Tempfile.open(['version', '.txt']) do |file|
      file.write('Sternwarte')
      file.rewind
      upload = ActionDispatch::Http::UploadedFile.new(tempfile: file, filename: 'version.txt', type: 'text/plain')
      params = { 'title' => 'Current upload', 'document_version_file' => upload, 'create_summary' => false }
      perform_enqueued_jobs(only: [DocumentVersionProcessingJob, EmbeddingProcessingJob]) do
        expect(Actors::SaveDocumentVersion.call(document: document, params: params, current_user: user)).to be_success
      end
    end
    current = document.reload.current_version
    expect(current).not_to eq(version)
    expect(current.fragments.sole.plain_text_content).to include('Sternwarte')
    expect(search('Sternwarte')).to include(notice, 'Current upload')
    expect(search('Mondkrater')).not_to include('Current upload')
    expect(Fragment.for_project_context(project).pluck(:id)).to eq([current.fragments.sole.id])
    expect(ContentEmbedding.sole.embeddable_id).to eq(old_fragment.id)
    expect(wire.calls).to eq([embedding])
    expect(AiUsage.count).to eq(1)
  end

  it 'keeps prior failures visible and withholds retry when access is now unavailable' do
    version.update!(embedding_creation_error: 'Previous error', embeddings_creation_flag: false)
    Membership.find_by!(user: user, organisation: organisation).update!(role: create(:admin_role, organisation: organisation))
    get organisation_ai_sync_status_path(organisation, locale: :de)
    summary = Nokogiri::HTML(response.body).at_css('[data-index-summary-state]')
    expect(summary.text).to include(I18n.t('views.organisations.ai_overview.index_summary.failed', count: 1, locale: :de))
    expect(summary.at_css('form')).to be_nil
    expect(summary.css('a').map { |link| link['href'] }).to include(organisation_ai_settings_path(organisation))
    expect(wire.calls).to be_empty
  end

  it 'keeps a changed document pending after AI was disabled' do
    configure
    index(version)
    expect(version.reload.embeddings_creation_flag).to be(true)
    organisation.update!(ai_enabled: false)
    version.update!(plain_text_version: 'Sternwarte')
    index(version)
    expect(version.reload.embeddings_creation_flag).to be_nil
    expect(version.embedding_creation_error).to be_nil
    expect(ContentEmbedding.count).to be_zero
    expect(search('Sternwarte')).to include('Visible document')
    expect(wire.calls).to eq([embedding])
    expect(AiUsage.count).to eq(1)
  end

  it 'does not schedule the backlog for a stored chat-only search provider' do
    organisation.update_columns(embedding_provider: 'anthropic', embedding_access_token: wire.key('unusable'))
    index(version)
    expect_pending
    expect(EmbeddingReprocessingService.new(organisation.reload).call).to include(success: false, total_jobs: 0)
    expect(enqueued_jobs.pluck(:job)).not_to include(EmbeddingProcessingJob)
  end

  it 'keeps full text and backlog status available after a stored token becomes unreadable' do
    configure
    Membership.find_by!(user: user, organisation: organisation).update!(role: create(:admin_role, organisation: organisation))
    Organisation.where(id: organisation.id).update_all("embedding_access_token = 'invalid-ciphertext'")
    expect { organisation.reload.embedding_access_token }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
    index(version)
    expect(search('Mondkrater')).to include(notice, 'Visible document')
    expect_pending
    get organisation_ai_sync_status_path(organisation, locale: :de)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include('Semantische Indexierung pausiert')
    get organisation_ai_overview_path(organisation, locale: :de)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include('Semantische Indexierung pausiert')
    expect(wire.calls).to be_empty
  end

  it 'does not promise semantic retrieval for a completed index after losing access' do
    configure
    index(version)
    organisation.update!(embedding_access_token: nil)
    Membership.find_by!(user: user, organisation: organisation).update!(role: create(:admin_role, organisation: organisation))
    get organisation_ai_sync_status_path(organisation, locale: :de)
    summary = Nokogiri::HTML(response.body).at_css('[data-index-summary-state]')
    expect(summary.text).not_to include('KI-Chat und semantische Suche finden sie')
    expect(summary.text).to include(I18n.t('views.organisations.ai_overview.index_summary.heading_clear', locale: :de))
    expect(wire.calls).to eq([embedding])
    expect(ContentEmbedding.count).to eq(1)
  end

  it 'marks exhausted quota as paused and suppresses retry until the budget returns' do
    metered = create(:ai_credential, :embedding_only, region: 'eu', access_token: wire.key('metered'))
    plan = create(:ai_package, :with_tiers, active: true, embedding_credential: metered,
                                            embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    organisation.update!(ai_package: plan, ai_package_tier_key: 'fast', ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    Membership.find_by!(user: user, organisation: organisation).update!(role: create(:admin_role, organisation: organisation))
    index(version)
    expect_pending
    get organisation_ai_sync_status_path(organisation, locale: :de)
    summary = Nokogiri::HTML(response.body).at_css('[data-index-summary-state]')
    expect(summary['data-index-summary-state']).to eq('paused')
    expect(summary.text).to include(I18n.t('services.embedding_reprocessing.quota_exhausted', locale: :de))
    expect(summary.at_css('form')).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'avoids repeated automatic attempts when there is no working access' do
    index(version)
    expect_pending
    perform_enqueued_jobs(only: [AiQuotaResumeJob, AiQuotaMonthlyResumeJob]) { AiQuotaMonthlyResumeJob.perform_later }
    expect(performed_jobs.pluck(:job)).to include(AiQuotaMonthlyResumeJob, AiQuotaResumeJob)
    expect(enqueued_jobs.pluck(:job)).not_to include(EmbeddingProcessingJob)
    expect(organisation.reload.active_embedding_space_id).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'removes text that was cleared instead of reporting a stale fragment as complete' do
    configure
    index(version)
    organisation.update!(embedding_access_token: nil)
    version.update!(plain_text_version: '')
    index(version)
    expect(version.reload.fragments).to be_empty
    expect(ContentEmbedding.count).to be_zero
    expect(search('Mondkrater')).not_to include('Visible document')
    expect(wire.calls).to eq([embedding])
  end

  [nil, '', '  '].each do |choice|
    it "does not index with the operator default when the provider is #{choice.inspect}" do
      standard
      organisation.update!(embedding_provider: choice)
      index(version)
      expect(version.fragments.count).to eq(1)
      expect_pending
    end

    it "does not send a query when the provider is #{choice.inspect}" do
      index(version)
      standard
      organisation.update!(embedding_provider: choice)
      expect(search('Mondkrater')).to include(notice, 'Visible document')
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
      expect(organisation.reload.active_embedding_space_id).to be_nil
    end
  end

  it 'does not infer a provider from a token and a model' do
    standard
    organisation.update!(embedding_access_token: wire.key('unassigned'), embedding_model: 'text-embedding-3-small')
    index(version)
    expect(search('Mondkrater')).to include(notice, 'Visible document')
    expect_pending
  end

  context 'when indexing eligibility changes after enqueue' do
    before { configure }

    def run_waiting_job
      expect(enqueued_jobs.pluck(:job).count(EmbeddingProcessingJob)).to eq(1)
      perform_enqueued_jobs(only: EmbeddingProcessingJob)
      expect(enqueued_jobs.pluck(:job)).not_to include(EmbeddingProcessingJob)
    end

    def expect_unindexed(record)
      expect(record.reload.embeddings_creation_flag).to be_nil
      expect(record.embedding_creation_error).to be_nil
      expect(record.fragments.count).to be_zero
      expect(ContentEmbedding.count).to be_zero
    end

    context 'with an attachment on a public comment' do
      let(:ticket) { create(:ticket, organisation: organisation, project: project, creator: user) }
      let(:comment) { create(:post, organisation: organisation, ticket: ticket, user: user, create_embeddings: false) }
      let(:attachment) { comment.post_documents.sole }

      def change_privacy(private_comment)
        params = { is_private: private_comment, visible_to_user_id: private_comment ? user.id : nil }
        expect(Actors::SavePost.call(ticket: ticket, current_user: user, id: comment.id, params: params)).to be_success
        expect(comment.reload.is_private?).to eq(private_comment)
      end

      def upload(text)
        allow(PostDocumentProcessingJob).to receive(:perform_later).and_call_original
        file = Rack::Test::UploadedFile.new(StringIO.new(text), 'text/plain', true, original_filename: 'attachment.txt')
        perform_enqueued_jobs(only: PostDocumentProcessingJob) do
          expect(Actors::SavePostDocuments.call(post: comment, files: [file])).to be_success
        end
        expect(attachment.plain_text_version).to be_present
      end

      it 'does not re-create a private attachment index and resumes when public again' do
        upload('Mondkrater')
        change_privacy(true)
        run_waiting_job
        expect_unindexed(attachment)
        expect(wire.calls).to be_empty
        expect(AiUsage.count).to be_zero

        change_privacy(false)
        run_waiting_job
        expect(attachment.reload.embeddings_creation_flag).to be(true)
        expect(ContentEmbedding.sole.embeddable_id).to eq(attachment.fragments.sole.id)
        expect(wire.calls).to eq([embedding])
        expect(AiUsage.pluck(:action)).to eq(['document_indexing'])
      end

      it 'stops after the in-flight call if the comment turns private between fragments' do
        upload("#{'Mondkrater ' * 200}. #{'Sternwarte ' * 200}.")
        # A catch-up over two locally indexed chunks. The first request
        # is already in flight when the comment's privacy changes.
        token = SecureRandom.uuid
        TextProcessingService.new(attachment.plain_text_version).split_text_into_fragments.each do |text|
          create(:fragment, fragmentable: attachment, organisation: organisation, version_token: token, plain_text_content: text)
        end
        wire.on_request = lambda do |_call|
          if wire.calls.one?
            expect(attachment.fragments.count).to eq(2)
            change_privacy(true)
          end
          nil
        end
        run_waiting_job
        expect(wire.calls).to eq([embedding])
        expect(AiUsage.pluck(:action)).to eq(['document_indexing'])
        expect_unindexed(attachment)
      end
    end

    it 'keeps the cleared status when a meeting loses both its text and its opt-in' do
      params = { title: 'Meeting', occurred_at: Time.current, create_embeddings: true, notes: 'Mondkrater' }
      meeting = Actors::SaveMeeting.call(project: project, current_user: user, params: params).resource
      expect(Actors::SaveMeeting.call(project: project, current_user: user, id: meeting.id,
                                      params: { create_embeddings: false, notes: nil })).to be_success
      run_waiting_job
      expect_unindexed(meeting)
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end

    it 'does not re-index a documentation page removed since enqueue' do
      set = create(:documentation_set, project: project, organisation: organisation)
      page = create(:documentation_page, documentation_set: set, organisation: organisation)
      EmbeddingProcessingJob.perform_later(record_class: DocumentationPage, record_id: page.id)
      page.update!(removed_at: Time.current)
      run_waiting_job
      expect_unindexed(page)
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end

    it 'leaves a superseded document version and its existing vector untouched' do
      fragment = create(:fragment, fragmentable: version, organisation: organisation, plain_text_content: 'Sternwarte')
      vector = create(:content_embedding, embeddable: fragment, organisation: organisation)
      EmbeddingProcessingJob.perform_later(record_class: DocumentVersion, record_id: version.id)
      replacement = create(:document_version, document: version.document, organisation: organisation)
      version.document.update!(current_version: replacement)
      run_waiting_job
      expect(version.reload.embeddings_creation_flag).to be_nil
      expect(version.fragments.pluck(:id)).to eq([fragment.id])
      expect(ContentEmbedding.pluck(:id)).to eq([vector.id])
      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end
  end
end
