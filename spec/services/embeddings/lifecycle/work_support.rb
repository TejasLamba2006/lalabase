# frozen_string_literal: true

require_relative 'data_support'

# The one job class that is trusted, and only in the examples that name it.
class GenerationWork < Embeddings::Lifecycle::WorkJob
  class << self
    attr_accessor :grants
  end

  private

  def authority(organisation_id)
    self.class.grants&.fetch(organisation_id) { super }
  end
end

# An application in which every process takes part: the writes of the web and
# the jobs, each job on its own and from what the queue kept of it.
RSpec.shared_context 'generation work' do
  include_context 'generation data'

  around { |example| with_test_queue_adapter { example.run } }

  before do
    GenerationWork.grants = { org.id => authority }
    allow(EmbeddingProcessingJob).to receive(:perform_later).and_call_original
  end

  after { GenerationWork.grants = nil }

  # What a change is written in.
  def taking_part(jobs: GenerationWork, &)
    next_operation
    Embeddings::SourceChanges.with(Embeddings::Lifecycle::Participant.new(authority:, jobs:), &)
  ensure
    next_operation
  end

  # A job of the queue as another process gets it: text, and no object.
  def queued(job = nil)
    jobs = enqueued_jobs.map { |entry| JSON.parse(entry.select { |key, _| key.is_a?(String) }.to_json) }
    job ? jobs.select { |entry| entry['job_class'] == job.name } : jobs
  end

  # The message as the job gets it, without the marks the queue adds.
  def messages = queued(GenerationWork).map { |entry| ActiveJob::Arguments.deserialize(entry['arguments']).sole }

  def take(job = nil)
    queued(job).tap { |jobs| enqueued_jobs.reject! { |entry| jobs.any? { |taken| taken['job_id'] == entry['job_id'] } } }
  end

  # An old job knows no place, so its worker passes nothing on.
  def work(entry)
    next_operation
    ActsAsTenant.with_tenant(nil) do
      Embeddings::SourceChanges.with(Embeddings::Lifecycle::Participant.new(authority:)) { ActiveJob::Base.execute(entry) }
    end
  ensure
    next_operation
  end

  def work_off(rounds: 12)
    rounds.times do
      jobs = take
      return if jobs.empty?

      jobs.each { |entry| work(entry) }
    end
    raise "still queued: #{queued.pluck('job_class').tally}"
  end

  def saved(actor, **)
    result = actor.call(**)
    raise "refused: #{result.errors.inspect}" unless result.success?
  end

  def save_note(text, **options)
    note = Actors::SaveNote.new(project:, params: { title: 'Note', content: text, create_embeddings: true }, current_user: admin, **options)
    taking_part { note.call }
    note.record
  end

  # The hashes of the texts that have a vector there.
  def filed(generation_id, type: 'Fragment') = stored(generation_id, type:).values.map(&:first)
end
