# frozen_string_literal: true

require 'rails_helper'
require_relative '../../migrations/embedding_schema_helpers'

RSpec.describe 'Existing search entry points', :ci_guard, :chat_wire, :real_transactions, type: :job do
  include EmbeddingSchemaHelpers

  let(:credential) do
    create(:ai_credential, :openai_compatible, :eu_company, region: 'eu', access_token: wire.key('selected'),
                                                            api_base: 'https://vectors.example.com/v1')
  end
  let(:package) { publish('original') }
  let(:organisation) { create(:organisation, ai_package: package, ai_package_tier_key: 'fast', code_indexing_enabled: true) }
  let(:project) { create(:project, organisation:) }
  let(:content) { create(:project_capability, organisation:, project:) }
  let(:admin) { create(:user) }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    ActsAsTenant.current_tenant = organisation
    allow(EmbeddingProcessingJob).to receive(:perform_later).and_call_original
    allow(ProjectIndexerJob).to receive(:perform_later).and_call_original
    content
  end

  def publish(model)
    create(:ai_package, :with_tiers, active: true, embedding_credential: credential,
                                     embedding_model: model, embedding_dims: 1536)
  end

  def choose(target, tier)
    params = Actors::SelectAiPackage.selection_params(organisation, package: target, tier_key: tier)
    expect(Actors::SelectAiPackage.call(organisation:, params:, current_user: admin).success?).to be(true)
  end

  def start_build(target, from: nil)
    approval = { package_id: nil, scope: 'full', unit: 'credits', estimated_units: 1, price_basis: SecureRandom.uuid, keep_source: false }
    id = insert_row(:embedding_transitions, organisation_id: organisation.id, target_generation_id: target,
                                            kind: from ? 'operator' : 'cutover', from_activation_id: from,
                                            approver_kind: 'operator', approved_by_id: SecureRandom.uuid,
                                            approval:, limit_units: 1, approved_at: Time.current)
    db.execute("UPDATE embedding_transitions SET state = 'building', attempt = 1 WHERE id = #{db.quote(id)}")
    id
  end

  def seed_generations
    target = generation(organisation)
    activation = start_build(target)
    insert_row(:embedding_vectors, organisation_id: organisation.id, generation_id: target,
                                   embeddable_type: 'ProjectCapability', embeddable_id: content.id,
                                   embedding_dims: 768, embedding: Array.new(768, 0.1).to_json,
                                   source_hash: ContentEmbedding.source_hash_for(content.description), embedded_at: Time.current)
    db.execute("UPDATE embedding_transitions SET state = 'ready' WHERE id = #{db.quote(activation)}")
    db.execute("UPDATE embedding_transitions SET state = 'completed', finished_at = now() WHERE id = #{db.quote(activation)}")
    start_build(generation(organisation, embedding_model: 'pending'), from: activation)
  end

  # Capture table names only. A read of the activation is already a regression,
  # even if it happens to leave the pointer, vectors and jobs untouched.
  def observe_legacy_path(&)
    clear_enqueued_jobs
    wire.calls.clear
    wire.requested_dimensions.clear
    tables = Set.new
    observe = lambda do |*args|
      tables.merge(args.last.fetch(:sql).scan(/\bembedding_(?:spaces|generations|transitions|vectors)\b/i))
    end
    ActiveSupport::Notifications.subscribed(observe, 'sql.active_record', &)
    expect(tables).to contain_exactly('embedding_spaces')
    expect(enqueued_jobs.pluck(:job)).to be_empty
  end

  def install_pointer
    space = Embeddings::EnsureSpace.call(organisation:)
    organisation.update!(active_embedding_space: space)
    space
  end

  [false, true].each do |populated|
    context(populated ? 'with an activation and a running build' : 'with empty generation tables') do
      before { seed_generations if populated }

      it 'still initializes the selected space, indexes a note and searches through the existing provider' do
        note = create(:note, organisation:, project:, create_embeddings: true, plain_text_version: 'Example')
        observe_legacy_path do
          expect(Embeddings::ActivationBackfill.call(organisation)).to include(success: true, total_jobs: 1)
          expect(enqueued_jobs.pluck(:job)).to eq([EmbeddingProcessingJob])
          perform_enqueued_jobs(only: EmbeddingProcessingJob)
          vector = Lalabase::QueryEmbedding.embed('example', organisation.reload)
          expect(Lalabase::Llm::Factory.search_space_for(organisation, vector:)).to eq(EmbeddingSpace.sole.triple)
        end
        expect(organisation.reload.active_embedding_space_id).to eq(EmbeddingSpace.sole.id)
        expect(ContentEmbedding.sole.embeddable_id).to eq(note.fragments.sole.id)
        expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings original selected]] * 2)
        expect(wire.requested_dimensions).to eq([nil, nil])
        expect(AiUsage.pluck(:action)).to contain_exactly('document_indexing', 'semantic_search')
      end

      it 'keeps preview, tier changes and equivalent packages free of rebuilds across a fresh lookup' do
        original = install_pointer
        equivalent = publish('original')
        admin
        observe_legacy_path do
          expect(Embeddings::SwitchEstimate.call!(organisation:).records).to eq(1)
          expect(Embeddings::IndexHealth.call(organisation:, with_space: true).space).to eq(original.triple)
          choose(package, 'thorough')
          expect(organisation.reload.ai_package_tier_key).to eq('thorough')
          choose(equivalent, 'fast')
          expect(organisation.reload.ai_package_id).to eq(equivalent.id)
          expect(Embeddings::SwitchProgress.call(organisation: Organisation.find(organisation.id)).state).to eq(:none)
          Embeddings::SwitchWatcherJob.perform_now
        end
        expect(organisation.reload.active_embedding_space_id).to eq(original.id)
        expect(EmbeddingSpace.pluck(:id)).to eq([original.id])
        expect(wire.calls).to be_empty
        expect(AiUsage.count).to be_zero
      end

      it 'does not treat a changed configuration or a delayed job as a confirmed switch after retention' do
        original = install_pointer
        organisation.update!(embedding_retention_limit: 1)
        retired = create(:embedding_space, organisation:, embedding_model: 'discarded', retired_at: 1.day.ago)
        create(:content_embedding, organisation:, embeddable: content, **retired.triple)
        package.update_column(:embedding_model, 'proposed')
        observe_legacy_path do
          # Exercise the space retention pass independently of the orphan scans.
          expect(Embeddings::OrphanGc.new(organisation:).send(:sweep_retention)).to eq([1, 1])
          Embeddings::SwitchWatcherJob.perform_now
          Embeddings::ReindexOrganisationJob.perform_now(organisation)
          expect(Embeddings::SwitchProgress.call(organisation: organisation.reload).state).to eq(:none)
        end
        expect(organisation.reload.active_embedding_space_id).to eq(original.id)
        expect(EmbeddingSpace.pluck(:id)).to eq([original.id])
        expect(ContentEmbedding.count).to be_zero
        expect(wire.calls).to be_empty
        expect(AiUsage.count).to be_zero
      end

      it 'still stages, meters, switches and retires only the selected legacy spaces' do
        original = install_pointer
        create(:content_embedding, organisation:, embeddable: content, **original.triple)
        target = publish('replacement')
        admin
        observe_legacy_path do
          choose(target, 'fast')
          expect(organisation.reload.active_embedding_space_id).to eq(original.id)
          expect(Embeddings::SwitchProgress.call(organisation:).state).to eq(:building)
          expect(wire.calls).to be_empty
          expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob])
          perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob)
          expect(Embeddings::SwitchProgress.call(organisation:).state).to eq(:awaiting_flip)
          Embeddings::SwitchWatcherJob.perform_now
          expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::RetireSpaceJob])
          perform_enqueued_jobs(only: Embeddings::RetireSpaceJob)
        end
        expect(organisation.reload.active_embedding_space_id).to eq(EmbeddingSpace.find_by!(embedding_model: 'replacement').id)
        expect(original.reload.retired_at).to be_present
        expect(ContentEmbedding.where(indexed: true).pluck(:embedding_model)).to eq(['replacement'])
        expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings replacement selected]])
        expect(AiUsage.pluck(:action, :ai_credential_id)).to eq([['document_indexing', credential.id]])
      end
    end
  end
end

RSpec.describe 'Embedding lifecycle integration boundary', :ci_guard do
  it 'keeps the lifecycle and its adapter hooks out of application entry points and maintenance tasks' do
    files = Dir.glob('{app,lib,config}/**/*.{rb,rake,erb,yml}', base: Rails.root)
    expect(files).to include('app/jobs/embeddings/switch_watcher_job.rb', 'lib/tasks/embeddings.rake', 'config/routes.rb')
    references = /\bEmbeddings\s*::\s*Lifecycle\b|\bLifecycle\s*(?:\.|::)|\b(?:generation_target|embed_generation)\b/
    callers = files.select do |file|
      next if file == 'app/services/lalabase/llm/factory.rb'
      next if file == 'app/services/embeddings/lifecycle.rb' || file.start_with?('app/services/embeddings/lifecycle/')

      Rails.root.join(file).each_line.any? { |line| !line.lstrip.start_with?('#') && line.match?(references) }
    end
    expect(callers).to be_empty
  end
end
