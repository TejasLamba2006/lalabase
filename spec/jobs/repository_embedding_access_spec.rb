# frozen_string_literal: true

require 'rails_helper'
require 'open3'

RSpec.describe 'Repository embedding access', :ci_guard, :chat_wire, :real_transactions, :aggregate_failures, type: :job do
  let(:organisation) do
    create(:organisation, code_indexing_enabled: true, ai_provider: 'anthropic', ai_access_token: wire.key('chat'),
                          preferred_chat_model: 'claude-test', embedding_provider: 'openai', embedding_access_token: wire.key('own'),
                          embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
  end
  let(:project) { create(:project, organisation: organisation) }
  let(:repo) do
    create(:project_repository, project: project, organisation: organisation, full_name: 'example/widgets',
                                access_token: wire.key('repository'))
  end
  let(:index) { repo.project_index }
  let(:previous) { create(:code_symbol, project_repository: repo, file_path: 'widget.rb') }
  let(:base) { 'a' * 40 }
  let(:clones) { [] }
  let(:deletes) { [] }
  let(:embedding) { ['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'own'] }

  around do |example|
    Dir.mktmpdir do |directory|
      @source = directory
      example.run
    end
  end

  before do
    @previous_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    allow(ProjectIndexerJob).to receive(:perform_later).and_call_original
    ActsAsTenant.current_tenant = organisation
    # Substitute only the remote at the subprocess boundary. Real clone,
    # checkout, parser, database transaction and SDK on both job paths.
    File.write(File.join(@source, 'widget.rb'), 'class Widget; end')
    git('init', '-q', '-b', 'main')
    git('add', 'widget.rb')
    git('-c', 'user.email=test@example.com', '-c', 'user.name=Test', 'commit', '-qm', 'Fixture', '--no-gpg-sign')
    @head = git('rev-parse', 'HEAD').strip
    allow(Open3).to receive(:popen3).and_wrap_original do |original, *args, **opts, &block|
      if args.first(2) == %w[git clone]
        clones << :clone
        args[-2] = @source
      end
      original.call(*args, **opts, &block)
    ensure
      # GitCloner returns from the popen3 block on success.
      @after_clone&.call if args.first(2) == %w[git clone]
    end
    wire.on_request = lambda do |call|
      next unless call[1] == 'api.github.com'
      next({ sha: @head }) if call[2].end_with?('/commits/main')

      { files: [{ filename: 'widget.rb', status: 'modified' }] }
    end
    wire.reply = '{"capabilities":[]}'
    index.update!(last_indexed_commit: base)
    create(:content_embedding, embeddable: previous, organisation: organisation)
    expect(enqueued_jobs.pluck(:job)).to include(ProjectIndexerJob)
  end

  after { ActiveJob::Base.queue_adapter = @previous_adapter }

  def git(*args)
    output, status = Open3.capture2('git', '-C', @source, *args)
    raise 'Could not prepare local fixture' unless status.success?

    output
  end

  def enqueue(job)
    return if job == ProjectIndexerJob # after_create_commit enqueued the first run

    clear_enqueued_jobs
    RepoReindexJob.perform_later(repo, after_sha: @head)
  end

  def execute(job)
    observer = lambda do |event|
      deletes << :delete if event.payload[:sql].match?(/DELETE FROM "(code_symbols|content_embeddings)"/)
    end
    ActiveSupport::Notifications.subscribed(observer, 'sql.active_record') { perform_enqueued_jobs(only: job) }
  end

  def revoke_search
    organisation.update!(embedding_access_token: nil)
  end

  def expect_paused(job, calls: [], clone_count: 0)
    allow(Notifications::IndexOutcomeNotifier).to receive(:call)
    expect { execute(job) }.not_to raise_error
    # A pause is a failed index like any other: the connector hears of it once.
    expect(Notifications::IndexOutcomeNotifier).to have_received(:call).with(repository: repo, outcome: :failed).once
    expect(wire.calls).to eq(calls)
    expect(clones.size).to eq(clone_count)
    expect(deletes).to be_empty
    expect(repo.code_symbols.pluck(:id)).to eq([previous.id])
    expect(ContentEmbedding.where(embeddable: previous).count).to eq(1)
    expect(index.reload).to have_attributes(status: 'failed', last_indexed_commit: base)
    expect(index.error_message).to be_present
    expect(ProjectIndexRun.where(project_repository: repo).sole)
      .to have_attributes(status: 'failed', error_message: index.error_message)
    expect(enqueued_jobs.pluck(:job) & [ProjectIndexerJob, RepoReindexJob]).to be_empty
    expect(AiUsage.count).to be_zero
  end

  describe 'revocation during repository access' do
    let(:compare) { ['GET', 'api.github.com', "/repos/example/widgets/compare/#{base}...#{@head}", nil, 'repository'] }

    before { create(:ai_credential, :active, :not_metered, access_token: wire.key('standard')) }
    after { expect(organisation.reload.has_own_embedding_credentials?('openai')).to be(false) }

    it 'checks again after cloning before spending on the initial vision' do
      @after_clone = method(:revoke_search)

      expect_paused(ProjectIndexerJob, calls: [], clone_count: 1)
      expect(ProjectLayer4Vision.where(project:)).to be_empty
    end

    it 'checks again after cloning even when the project already has a vision' do
      create(:project_layer4_vision, project:, organisation:)
      @after_clone = method(:revoke_search)

      expect_paused(ProjectIndexerJob, calls: [], clone_count: 1)
    end

    it 'stops between an authorised vision embedding and the capabilities chat' do
      chat = ['POST', 'api.anthropic.com', '/v1/messages', 'claude-test', 'chat']
      wire.on_request = lambda do |call|
        revoke_search if call == embedding
        nil
      end

      expect_paused(ProjectIndexerJob, calls: [chat, embedding], clone_count: 1)
      expect(ProjectLayer4Vision.where(project:)).to be_empty
    end

    it 'does not compare or enqueue a full build after a manual head lookup loses access' do
      clear_enqueued_jobs
      RepoReindexJob.perform_later(repo, trigger: 'manual')
      wire.on_request = lambda do |call|
        next unless call[1] == 'api.github.com'

        revoke_search
        call[2].end_with?('/commits/main') ? { sha: @head } : { files: [] }
      end

      lookup = ['GET', 'api.github.com', '/repos/example/widgets/commits/main', nil, 'repository']
      expect_paused(RepoReindexJob, calls: [lookup], clone_count: 0)
    end

    [[], [{ filename: 'widget.rb', status: 'removed' }]].each do |files|
      it "stops after compare with #{files.size} affected file(s), even without a new symbol to embed" do
        enqueue(RepoReindexJob)
        wire.on_request = lambda do |call|
          next unless call[1] == 'api.github.com'

          revoke_search
          { files: files }
        end

        expect_paused(RepoReindexJob, calls: [compare], clone_count: 0)
      end
    end

    it 'checks again after the incremental clone before deleting either old record' do
      enqueue(RepoReindexJob)
      @after_clone = method(:revoke_search)

      expect_paused(RepoReindexJob, calls: [compare], clone_count: 1)
    end
  end

  it 'records a blocked manual reindex without fetching the head' do
    user = create(:user)
    clear_enqueued_jobs
    RepoReindexJob.perform_later(repo, trigger: 'manual', triggered_by_user_id: user.id)
    organisation.update!(embedding_access_token: nil)
    expect_paused(RepoReindexJob)
    expect(ProjectIndexRun.where(project_repository: repo).sole)
      .to have_attributes(trigger: 'manual', triggered_by_user_id: user.id, status: 'failed', error_message: index.error_message)
  end

  it 'clears the failure after a manual retry confirms all layers are current' do
    user = create(:user)
    index.update!(status: 'failed', error_message: 'Unavailable', layer_1_status: 'ready',
                  layer_3_status: 'ready', layer_4_status: 'ready')
    wire.on_request = ->(call) { call[2].end_with?('/commits/main') ? { sha: base } : { files: [] } }
    clear_enqueued_jobs
    RepoReindexJob.perform_later(repo, trigger: 'manual', triggered_by_user_id: user.id)
    execute(RepoReindexJob)
    expect(index.reload).to have_attributes(status: 'ready', last_indexed_commit: base, error_message: nil)
    expect(ProjectIndexRun.where(project_repository: repo).sole)
      .to have_attributes(trigger: 'manual', triggered_by_user_id: user.id, status: 'ready', files_count: 0)
    expect(wire.calls).to eq([['GET', 'api.github.com', '/repos/example/widgets/commits/main', nil, 'repository'],
                              ['GET', 'api.github.com', "/repos/example/widgets/compare/#{base}...#{base}", nil, 'repository']])
    expect([clones, deletes]).to all(be_empty)
    expect(repo.code_symbols.pluck(:id)).to eq([previous.id])
    expect(AiUsage.count).to be_zero
  end

  [ProjectIndexerJob, RepoReindexJob].each do |job|
    it "pauses #{job} before fetching or deleting and allows a later retry" do
      enqueue(job)
      organisation.update!(embedding_access_token: nil)
      expect_paused(job)
      organisation.update!(embedding_access_token: wire.key('own'))
      job == ProjectIndexerJob ? job.perform_later(repo) : enqueue(job)
      execute(job)
      expect(index.reload).to have_attributes(status: 'ready', last_indexed_commit: @head)
      expect(repo.code_symbols.pluck(:name)).to eq(['Widget'])
      expect(clones).to eq([:clone])
      expect(deletes).to include(:delete)
      expect(ContentEmbedding.where(embeddable: repo.code_symbols.sole).count).to eq(1)
      if job == ProjectIndexerJob
        chat = ['POST', 'api.anthropic.com', '/v1/messages', 'claude-test', 'chat']
        expect(wire.calls).to eq([chat, embedding, chat, embedding])
      else
        expect(wire.calls).to eq([['GET', 'api.github.com', "/repos/example/widgets/compare/#{base}...#{@head}", nil, 'repository'], embedding])
      end
    end

    it "does not spend on #{job} with a chat-only provider in the stored embedding fields" do
      create(:project_layer4_vision, project: project, organisation: organisation) if job == RepoReindexJob
      enqueue(job)
      organisation.update_columns(embedding_provider: 'anthropic')
      expect_paused(job)
    end

    it "does not spend on #{job} with a missing compatible endpoint" do
      enqueue(job)
      organisation.update_columns(embedding_provider: 'openai_compatible', embedding_api_base: nil, embedding_model: 'emb-test')
      expect_paused(job)
    end

    it "does not spend on #{job} with a service account without a regional target" do
      enqueue(job)
      organisation.update!(embedding_provider: 'google', embedding_access_token: wire.service_account,
                           embedding_model: 'gemini-embedding-001')
      expect_paused(job)
    end

    it "settles #{job} when a stored token becomes unreadable" do
      enqueue(job)
      Organisation.where(id: organisation.id).update_all("embedding_access_token = 'invalid-ciphertext'")
      expect { organisation.reload.embedding_access_token }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
      expect_paused(job)
    end

    [true, false].each do |bound|
      it "does not let #{job} use a #{bound ? 'pinned' : 'historical'} space after the choice was removed" do
        access = create(:ai_credential, :active, :not_metered, access_token: wire.key('standard'))
        space = create(:embedding_space, organisation: organisation, ai_credential_id: bound ? access.id : nil)
        enqueue(job)
        organisation.update!(embedding_provider: nil, embedding_access_token: nil, active_embedding_space: space)
        expect_paused(job)
        expect(organisation.reload.active_embedding_space_id).to eq(space.id)
      end
    end
  end
end
