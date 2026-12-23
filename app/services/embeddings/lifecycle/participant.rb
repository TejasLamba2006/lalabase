# frozen_string_literal: true

# Takes part in the changes of the sources for the generations of an organisation.
# Entry point: join, withdraw, deliver, accept, write
module Embeddings
  class Lifecycle
    # What it removes needs no permission: a source that is withdrawn is
    # withdrawn with the AI switched off, without an access and in a paused
    # build as well.
    class Participant < SourceChanges::Participant
      # place: what the work at hand was meant for. Without it nothing is sent.
      # jobs: the class that does what has to be done later. Without it nothing
      # is passed on.
      # before_sending: see Writer.
      def initialize(authority:, place: nil, jobs: nil, before_sending: nil, sent_fragments: nil)
        super()
        raise Refused, :missing_authority unless authority.is_a?(Authority)

        @authority = authority
        @place = place
        @jobs = jobs
        @before_sending = before_sending
        @sent_fragments = sent_fragments
      end

      # Why something could not be sent for the moment. Nothing left the process.
      attr_reader :deferred

      def join(organisation_ids)
        Barrier.share(*organisation_ids)
      end

      # Every generation of the organisation, whichever serves now.
      def withdraw(organisation_id, sources)
        sources.each do |source|
          Vector.unscoped.where(organisation_id:, embeddable_type: source.klass.name, embeddable_id: source.select(:id)).delete_all
        end
      end

      # The change is written. Whatever goes wrong from here on is a gap in the
      # index, and never a reason to call the change itself failed.
      def deliver(organisation_id, sources, again: {})
        Dispatch.call(organisation_id:, authority: @authority, jobs: @jobs, sources:, again:) if @jobs
      rescue StandardError => e
        Rails.error.report(Refused.new(:undelivered), handled: true, severity: :warning, source: 'embeddings.deliver',
                                                      context: { error: e.class.name, types: (sources.keys | again.keys).sort })
      end

      def accept(job, repository, arguments)
        work = WorkJob::REPOSITORY.key(job)
        return false unless @jobs && work

        # Anything else than a commit is looked up by the run itself.
        commit = arguments[:after_sha] if RepoReindexJob::COMMIT_SHA_PATTERN.match?(arguments[:after_sha].to_s)
        options = { 'trigger' => arguments.fetch(:trigger, work == 'index' ? 'initial' : 'push'), 'user_id' => arguments[:triggered_by_user_id] }
        message = Message.new(organisation_id: repository.organisation_id, role: 'local', work:, type: 'ProjectRepository',
                              inputs: [[repository.id, commit]], options:)
        ActiveRecord.after_all_transactions_commit { @jobs.enqueue_all([message]) }
        true
      end

      # What is refused stays without a vector, which is not a failure of the
      # work around it. A request that was answered badly is one. nil: this work
      # has no place, and says nothing about the vectors.
      def write(organisation_id, type, ids)
        return unless @place

        written = Writer.call(organisation_id:, authority: @authority, type:, ids:, place: @place,
                              before_sending: @before_sending, sent_ids: @sent_fragments)
        (ids - written).empty?
      rescue Deferred => e
        @deferred = e.reason
        false
      rescue Refused => e
        raise Lalabase::Llm::Provider::Error, 'The endpoint of the search index did not answer', cause: nil if UNANSWERED.include?(e.reason)
        # A message for a superseded generation cannot say anything about
        # the same words already filed in the generation that replaced it.
        return if e.reason == :stale

        false
      end
    end
  end
end
