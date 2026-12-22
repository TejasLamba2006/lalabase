# frozen_string_literal: true

require 'rails_helper'
require 'rake'
require_relative 'work_support'

# Everything that looks after the standard index by itself or by hand, in a
# process that takes part for the generations and could pass work on. It knows
# no order and no activation, so none of it may be read as a permission.
RSpec.describe 'Work of the standard index beside the generations', :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  let!(:activation) { activate }
  let(:order) { start(approve(kind: 'selection', package_id: publish('second').id)) }
  let(:note) { create(:note, organisation: org, project:, creator: admin, content: 'Never worked on.') }

  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?('embeddings:gc') }

  # Something waits everywhere: a record without a vector, a repository whose
  # first run never came, vectors in both generations, a build under way.
  before do
    note
    repo = create(:project_repository, project:)
    symbol = create(:code_symbol, project_repository: repo)
    capability = create(:project_capability, project:, description: 'Finds things')
    [activation.target_generation_id, order.target_generation_id].each { |id| store_vector(capability, direction(5), generation_id: id) }
    create(:content_embedding, organisation: org, embeddable: symbol, embedding_model: 'first', embedding_dims: 1536, embedding: direction(5))
    clear_enqueued_jobs
    # Both passes go over one kind of source after the other.
    { Embeddings::OrphanGc => :reclaim_per_org, Embeddings::OrganisationReindexer => :reindex_target }.each do |pass, kind|
      allow_any_instance_of(pass).to receive(kind).and_wrap_original do |method, *args, **options, &block|
        next_operation
        method.call(*args, **options, &block)
      end
    end
  end

  def generations
    sums = %w[embedding_generations embedding_transitions embedding_vectors].map do |table|
      "(SELECT md5(string_agg(row::text, '|' ORDER BY row::text)) FROM #{table} row)"
    end
    db.select_rows("SELECT #{sums.join(', ')}").sole
  end

  # A task that refuses ends the process, here the example alone.
  def run_task(name, *arguments)
    task = Rake::Task["embeddings:#{name}"].tap(&:reenable)
    refused = false
    expect do
      task.invoke(*arguments)
    rescue SystemExit
      refused = true
    end.to output.to_stdout.or(output.to_stderr)
    refused
  end

  def expect_nothing_passed_on(&)
    before = generations
    endpoint
    taking_part(&)
    expect(messages).to eq([])
    old = take
    old.each { |entry| work(entry) }
    expect(messages).to eq([])
    expect(generations).to eq(before)
    expect(wire.calls.map { |call| call[3] }.uniq - %w[first]).to eq([])
    old.pluck('job_class')
  end

  # What every one of them would have to change first.
  it 'would show a change of the sources' do
    before = generations
    taking_part { ProjectCapability.sole.update!(description: 'Finds other things') }
    expect(messages.pluck('type')).to eq(%w[ProjectCapability])
    expect(generations).not_to eq(before)
  end

  it 'catches up after the AI was switched on or the quota came back, for the standard index alone' do
    [-> { Embeddings::ActivationBackfill.call(org) }, -> { AiQuotaResumeJob.perform_now(org) }, -> { EmbeddingReprocessingService.new(org).call }].each do |run|
      expect(expect_nothing_passed_on(&run)).to eq(%w[EmbeddingProcessingJob])
      expect(Fragment.sole.plain_text_content).to eq('Never worked on.')
      expect(note.reload.embeddings_creation_flag).to be_nil
    end
    expect(ProjectIndexerJob).to have_received(:perform_later).with(ProjectRepository.sole).at_least(:twice)
    expect(wire.calls).to eq([])
  end

  it 'resumes all organisations at the turn of the month without asking for a generation' do
    expect(expect_nothing_passed_on { AiQuotaMonthlyResumeJob.perform_now }).to eq(%w[AiQuotaResumeJob])
  end

  it 'finishes and retires switches of the standard index' do
    space = Embeddings::EnsureSpace.call(organisation: org)
    org.update_column(:active_embedding_space_id, space.id)
    retired = create(:embedding_space, organisation: org, embedding_model: 'earlier')
    kept = create(:content_embedding, organisation: org, embeddable: CodeSymbol.sole, **retired.triple, embedding: direction(5, dims: retired.embedding_dims))
    expect_nothing_passed_on { Embeddings::SwitchWatcherJob.perform_now }
    expect_nothing_passed_on { Embeddings::ReindexOrganisationJob.perform_now(org) }
    expect_nothing_passed_on { Embeddings::RetireSpaceJob.perform_now(org.id, retired.id) }
    expect(kept.reload.indexed).to be(false)
  end

  it 'clears away what the standard index left, with both switches armed' do
    allow(ENV).to receive(:[]).and_call_original
    [Embeddings::OrphanGcJob::ENFORCE_ENV, Embeddings::OrphanGcJob::RETENTION_ENFORCE_ENV].each { |name| allow(ENV).to receive(:[]).with(name).and_return('1') }
    lost = ContentEmbedding.sole
    lost.update_column(:embeddable_id, SecureRandom.uuid)
    expect_nothing_passed_on { Embeddings::OrphanGcJob.perform_now }
    expect(ContentEmbedding.exists?(lost.id)).to be(false)
  end

  it 'follows an operator who runs its tasks by hand' do
    refused = %i[backfill_spaces reindex build_target flip rollback gc status].select do |name|
      result = nil
      arguments = [org.id, (org.reload.active_embedding_space_id if name == :rollback)].compact
      expect_nothing_passed_on { result = run_task(name, *arguments) }
      result
    end
    # The standard index has one space, which serves already.
    expect(refused).to eq(%i[flip rollback])
    expect(ContentEmbedding.where(embedding_model: 'first').distinct.pluck(:embeddable_type)).to match_array(%w[CodeSymbol ProjectCapability])
  end

  it 'indexes everything for the records it opens, and leaves those nobody ever worked on to the standard index' do
    closed = create(:note, organisation: org, project:, creator: admin, content: 'Closed.', create_embeddings: false)
    taking_part { Indexing::IndexEverything.call(organisation: org) }
    expect(messages.map { |message| message['inputs'].sole.first }).to eq([closed.id])
    expect(queued(EmbeddingProcessingJob).size).to eq(2)
  end
end
