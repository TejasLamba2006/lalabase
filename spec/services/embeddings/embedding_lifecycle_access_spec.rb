# frozen_string_literal: true

require 'rails_helper'
require 'rake'

RSpec.describe 'Embedding access during maintenance', :ci_guard, :chat_wire, :real_transactions,
               :aggregate_failures, type: :job do
  let(:organisation) do
    create(:organisation, code_indexing_enabled: true, ai_provider: 'anthropic', ai_access_token: wire.key('chat'),
                          preferred_chat_model: 'claude-test')
  end
  let(:project) { create(:project, organisation:) }
  let(:content) { create(:project_capability, organisation:, project:) }
  let(:admin) { create(:user) }
  let(:standard) { create(:ai_credential, :active, :embedding_only, access_token: wire.key('default')) }
  let(:current) { publish('current') }
  let(:prior) { publish('prior') }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    ActsAsTenant.current_tenant = organisation
    allow(EmbeddingProcessingJob).to receive(:perform_later).and_call_original
    allow(ProjectIndexerJob).to receive(:perform_later).and_call_original
    clear_enqueued_jobs
  end

  def publish(label)
    credential = create(:ai_credential, :openai_compatible, :eu_company, access_token: wire.key(label),
                                                                         api_base: "https://#{label}.example.com/v1")
    create(:ai_package, :with_tiers, active: true, embedding_credential: credential,
                                     embedding_model: "vector-#{label}", embedding_dims: 1536)
  end

  def serve(package)
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
    Embeddings::EnsureSpace.call(organisation:).tap { |space| organisation.update!(active_embedding_space: space) }
  end

  def retained
    create(:embedding_space, organisation:, embedding_provider: 'openai_compatible', retired_at: 1.day.ago,
                             embedding_model: prior.embedding_model, ai_credential_id: prior.embedding_credential_id)
  end

  def stored(space, indexed: false)
    create(:content_embedding, organisation:, embeddable: content, indexed:, **space.triple,
                               source_hash: ContentEmbedding.source_hash_for(content.description))
  end

  def expect_quiet
    expect(enqueued_jobs.pluck(:job)).to be_empty
    expect(wire.calls).to be_empty
    expect(AiUsage.count).to be_zero
  end

  it 'does not initialize a room or revive any indexes with only chat enabled' do
    standard
    create(:project_repository, organisation:, project:)
    create(:note, organisation:, project:, create_embeddings: true, embeddings_creation_flag: nil)
    clear_enqueued_jobs
    result = Embeddings::ActivationBackfill.call(organisation)
    expect(result[:total_jobs]).to be_zero
    expect(organisation.reload.active_embedding_space_id).to be_nil
    expect(EmbeddingSpace.count).to be_zero
    expect_quiet
  end

  it 'does not let a stale instance recreate a revoked access during backfill' do
    organisation.update!(ai_package: current, ai_package_tier_key: 'fast')
    stale = Organisation.find(organisation.id)
    organisation.update!(ai_package: nil, ai_package_tier_key: nil)
    Embeddings::ActivationBackfill.call(stale)
    expect(organisation.reload.active_embedding_space_id).to be_nil
    expect(EmbeddingSpace.count).to be_zero
    expect_quiet
  end

  it 'initializes the selected destination once and indexes only outstanding content' do
    standard
    organisation.update!(ai_package: current, ai_package_tier_key: 'fast')
    note = create(:note, organisation:, project:, plain_text_version: 'Example', create_embeddings: true)
    clear_enqueued_jobs
    perform_enqueued_jobs(only: EmbeddingProcessingJob) do
      expect(Embeddings::ActivationBackfill.call(organisation)).to include(success: true, total_jobs: 1)
    end
    space = EmbeddingSpace.sole
    expect(organisation.reload.active_embedding_space_id).to eq(space.id)
    expect(space.ai_credential_id).to eq(current.embedding_credential_id)
    expect(ContentEmbedding.sole.embeddable_id).to eq(note.fragments.sole.id)
    expect(Embeddings::ActivationBackfill.call(organisation)).to include(success: true, total_jobs: 0)
    expect(wire.calls).to eq([%w[POST current.example.com /v1/embeddings vector-current current]])
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used)).to eq([['document_indexing', current.embedding_credential_id, 3]])
  end

  it 'does not interpret a different triple as an instruction to switch and reindex' do
    active = serve(prior)
    stored(active, indexed: true)
    organisation.update!(ai_package: current, ai_package_tier_key: 'fast')
    expect(Embeddings::SwitchProgress.call(organisation:).state).to eq(:none)
    Embeddings::SwitchWatcherJob.perform_now
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    expect(EmbeddingSpace.pluck(:id)).to eq([active.id])
    expect_quiet
    drain_enqueued_jobs
    expect_quiet
  end

  it 'drops a queued reindex when another target appeared without a confirmed switch' do
    active = serve(prior)
    content
    Embeddings::ReindexOrganisationJob.perform_later(organisation)
    organisation.update!(ai_package: current, ai_package_tier_key: 'fast')
    perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob)
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    expect(ContentEmbedding.count).to be_zero
    expect_quiet
  end

  it 'refuses a stale flip under lock after losing the selection' do
    active = serve(current)
    previous = retained
    stale = Organisation.find(organisation.id)
    organisation.update!(ai_package: nil, ai_package_tier_key: nil)
    result = Actors::FlipEmbeddingModel.call(organisation: stale, target_space: previous, current_user: nil)
    expect(result).not_to be_success
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    expect(previous.reload.retired_at).to be_present
    expect(active.reload.retired_at).to be_nil
    expect_quiet
  end

  it 'does not retire a previous room if it has since become the confirmed build target' do
    active = serve(current)
    previous = retained
    row = stored(previous, indexed: true)
    Embeddings::RetireSpaceJob.perform_later(organisation.id, previous.id)
    organisation.update!(ai_package: prior, ai_package_tier_key: 'fast')
    perform_enqueued_jobs(only: Embeddings::RetireSpaceJob)
    expect(row.reload).to be_indexed
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    expect_quiet
  end

  it 'reuses matching retained vectors on confirmed return and only pays for the delta' do
    active = serve(current)
    stored(active, indexed: true)
    previous = retained
    row = stored(previous)
    unchanged = row.slice(:id, :embedded_at, :source_hash)
    new_record = create(:project_capability, organisation:, project:)
    params = Actors::SelectAiPackage.selection_params(organisation, package: prior, tier_key: 'fast')
    expect(Actors::SelectAiPackage.call(organisation:, params:, current_user: admin)).to be_success
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    expect(enqueued_jobs.pluck(:job)).to include(Embeddings::ReindexOrganisationJob)
    perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob)
    expect(row.reload).to be_indexed
    expect(row.slice(*unchanged.keys)).to eq(unchanged)
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect(organisation.reload.active_embedding_space_id).to eq(previous.id)
    expect(previous.reload.retired_at).to be_nil
    expect(active.reload.retired_at).to be_present
    expect(previous.content_embeddings.where(indexed: true).pluck(:embeddable_id)).to contain_exactly(content.id, new_record.id)
    expect(wire.calls).to eq([%w[POST prior.example.com /v1/embeddings vector-prior prior]])
    expect(wire.requested_dimensions).to eq([nil])
    expect(AiUsage.sole.metadata['fragment_count']).to eq(1)
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['document_indexing', prior.embedding_credential_id, 3, 1]])
  end

  it 'does not expose still-indexed stale vectors on return before the delta finishes' do
    active = serve(current)
    previous = retained
    row = stored(previous, indexed: true)
    row.update_column(:source_hash, ContentEmbedding.source_hash_for('old description'))
    params = Actors::SelectAiPackage.selection_params(organisation, package: prior, tier_key: 'fast')
    expect(Actors::SelectAiPackage.call(organisation:, params:, current_user: admin)).to be_success
    # Run the watcher's retry and the original queue entry separately,
    # including both executions even if the test adapter cannot deduplicate.
    perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob) do
      Embeddings::SwitchWatcherJob.perform_now
    end
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob)
    expect(row.reload.source_hash).to eq(ContentEmbedding.source_hash_for(content.description))
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect(organisation.reload.active_embedding_space_id).to eq(previous.id)
    expect(wire.calls).to eq([%w[POST prior.example.com /v1/embeddings vector-prior prior]])
    expect(wire.requested_dimensions).to eq([nil])
    expect(AiUsage.sole.metadata['fragment_count']).to eq(1)
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['document_indexing', prior.embedding_credential_id, 3, 1]])
  end

  it 'does not let the former system default migration rewrite a model or reindex an unchosen destination' do
    standard
    organisation.update!(embedding_provider: 'openai', embedding_model: 'text-embedding-ada-002')
    content
    before = organisation.slice(:embedding_provider, :embedding_model, :updated_at)
    expect(Embeddings::DefaultModelMigrator.new.call.migrated).to be_zero
    expect(organisation.reload.slice(*before.keys)).to eq(before)
    expect(ContentEmbedding.count).to be_zero
    expect_quiet
  end

  it 'does not let a caller provide an adapter belonging to another organisation' do
    foreign = create(:organisation, ai_package: current, ai_package_tier_key: 'fast')
    provider = Lalabase::Llm::Factory.for_embeddings(foreign, space: :configured)
    content
    expect { Embeddings::OrganisationReindexer.call(organisation:, metered: true, provider:) }
      .to raise_error(ArgumentError, /unknown keyword/)
    expect(ContentEmbedding.count).to be_zero
    expect_quiet
  end

  it 'refuses to reindex directly through a held snapshot without explicit rollback' do
    serve(current)
    previous = retained
    content
    expect { Embeddings::OrganisationReindexer.call(organisation:, target_space: previous, metered: false) }
      .to raise_error(Lalabase::Llm::Provider::Error)
    expect(ContentEmbedding.count).to be_zero
    expect_quiet
  end

  def rollback(space)
    Rails.application.load_tasks unless Rake::Task.task_defined?('embeddings:rollback')
    task = Rake::Task['embeddings:rollback']
    task.reenable
    task.invoke(organisation.id, space.id)
  end

  it 'validates a rollback before it reactivates any vector' do
    active = serve(current)
    previous = retained
    row = stored(previous)
    prior.embedding_credential.update_column(:enabled, false)
    expect do
      expect { rollback(previous) }.to raise_error(Lalabase::Llm::Provider::Error)
    end.to output(/Checking access/).to_stdout
    expect(row.reload).not_to be_indexed
    expect(organisation.reload.active_embedding_space_id).to eq(active.id)
    expect_quiet
  end

  it 'permits an explicit rollback to a valid snapshot without rebilling unchanged vectors' do
    active = serve(current)
    previous = retained
    row = stored(previous)
    new_record = create(:project_capability, organisation:, project:)
    expect { rollback(previous) }.to output(/Flipped back/).to_stdout
    expect(row.reload).to be_indexed
    expect(organisation.reload.active_embedding_space_id).to eq(previous.id)
    expect(previous.content_embeddings.pluck(:embeddable_id)).to contain_exactly(content.id, new_record.id)
    expect(active.reload.retired_at).to be_present
    expect(wire.calls).to eq([%w[POST prior.example.com /v1/embeddings vector-prior prior]])
    expect(AiUsage.count).to be_zero
    Embeddings::SwitchWatcherJob.perform_now
    expect(organisation.reload.active_embedding_space_id).to eq(previous.id)
    expect(enqueued_jobs.pluck(:job)).not_to include(Embeddings::ReindexOrganisationJob)
    drain_enqueued_jobs
    expect { Lalabase::QueryEmbedding.embed('sample', organisation.reload) }
      .to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls.size).to eq(1)
    expect(AiUsage.count).to be_zero
  end

  it 'does not revive the original switch after an explicit rollback to its source' do
    original = serve(prior)
    row = stored(original, indexed: true)
    params = Actors::SelectAiPackage.selection_params(organisation, package: current, tier_key: 'fast')
    expect(Actors::SelectAiPackage.call(organisation:, params:, current_user: admin)).to be_success
    perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob)
    perform_enqueued_jobs(only: Embeddings::RetireSpaceJob) { Embeddings::SwitchWatcherJob.perform_now }
    expect(organisation.reload.active_embedding_space_id).not_to eq(original.id)
    expect(row.reload).not_to be_indexed

    expect { rollback(original) }.to output(/Flipped back/).to_stdout
    expect(organisation.reload.active_embedding_space_id).to eq(original.id)
    expect(row.reload).to be_indexed
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect(organisation.reload.active_embedding_space_id).to eq(original.id)
    expect(Lalabase::QueryEmbedding.embed('sample', organisation.reload).size).to eq(1536)
    expect(wire.calls).to eq([%w[POST current.example.com /v1/embeddings vector-current current],
                              %w[POST prior.example.com /v1/embeddings vector-prior prior]])
    expect(AiUsage.order(:created_at).pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['document_indexing', current.embedding_credential_id, 3, 1],
              ['semantic_search', prior.embedding_credential_id, 3, 1]])
  end

  it 'does not treat a chosen package as an implicit system default needing migration' do
    active = serve(current)
    content
    before = organisation.slice(:ai_package_id, :ai_package_tier_key, :embedding_model, :updated_at)
    expect(Embeddings::DefaultModelMigrator.new.call.migrated).to be_zero
    expect(organisation.reload.slice(*before.keys)).to eq(before)
    expect(organisation.active_embedding_space_id).to eq(active.id)
    expect(ContentEmbedding.count).to be_zero
    expect_quiet
  end
end
