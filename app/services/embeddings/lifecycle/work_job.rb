# frozen_string_literal: true

# Does one piece of work out of the queue, for the place its message names or not at all.
# Entry point: perform
module Embeddings
  class Lifecycle
    # Trusts nobody by itself: then a record is cut into fragments, and nothing
    # is sent. Trusted code names a class of its own that overrides #authority,
    # and hands it to a Participant. Nothing else ever puts one of these into
    # the queue.
    #
    # Only the unsent part of a message may be tried again. What
    # came of a request that brought no answer is unknown, and a refusal does
    # not pass by itself. Both leave a gap, which is shown. A worker that is gone
    # in the middle of a request cannot say so any more: the job is marked in
    # front of it, and whoever has the queue try that job again sends nothing.
    class WorkJob < ApplicationJob
      ATTEMPTS = 6
      SENT = 'sent'
      REPOSITORY = { 'index' => ProjectIndexerJob, 'reindex' => RepoReindexJob }.freeze

      self.log_arguments = false
      queue_as { REPOSITORY.key?(arguments.first.try(:[], 'work')) ? :indexing : :default }

      retry_on(Deferred, wait: :polynomially_longer, attempts: ATTEMPTS) { |job, error| job.leave(error.reason) }

      def self.enqueue_all(messages)
        ActiveJob.perform_all_later(messages.map { |message| new(message.payload) })
      end

      # By the one who started or resumed the order, and by nobody else.
      def self.build(order)
        enqueue_all([Message.new(organisation_id: order.organisation_id, role: 'build', place: Place.for(order), work: 'build')])
      end

      # An owner message names a record, not its fragments. A retry needs
      # the ids already sent even when the answer could not be filed.
      def serialize
        super.tap { |data| data['sent_fragments'] = @sent_fragments.to_a if @sent_fragments.present? }
      end

      def deserialize(job_data)
        super
        @sent = job_data[SENT]
        @sent_fragments = job_data['sent_fragments']&.to_set
      end

      def perform(payload)
        return leave(:sent_before) if @sent

        message = Message.parse(payload)
        organisation = Organisation.find_by(id: message.organisation_id) || raise(Refused, :invalid_organisation)
        ActsAsTenant.with_tenant(organisation) { work_on(message) }
      rescue Deferred
        raise
      rescue Refused => e
        leave(e.reason)
      end

      def leave(reason)
        Rails.logger.info("#{self.class.name}: nothing more to send (#{reason})")
      end

      private

      # What is permitted for this organisation, as trusted code knows it.
      def authority(_organisation_id) = Authority.new

      def work_on(message)
        case message.work
        when 'build' then build(message)
        when 'content' then message.owner? ? process(message) : write(message)
        else read(message)
        end
      end

      def build(message)
        pass = Build.new(**address(message), after: message.options['after'])
        pass.call
      rescue Deferred
        self.arguments = [message.with(options: { 'after' => pass.after }).payload] if pass.after
        raise
      end

      def write(message)
        writer = Writer.new(**address(message), type: message.type, ids: message.ids, hashes: message.inputs.to_h, before_sending: method(:mark_as_sent))
        writer.call
      rescue Deferred
        remaining = message.inputs.reject { |id, _| writer.sent_ids.include?(id) }
        self.arguments = [message.with(inputs: remaining).payload]
        raise
      end

      # In the row of the queue, which outlives the worker. A job that is put off
      # goes into a new one without the mark. Sent inputs are left out.
      def mark_as_sent
        row = SolidQueue::Job.find_by(id: provider_job_id) if provider_job_id
        row&.update!(arguments: row.arguments.merge(SENT => true))
      end

      def address(message)
        { organisation_id: message.organisation_id, authority: authority(message.organisation_id), place: message.place }
      end

      # The fragments in any case. The vectors only while the text is still the
      # one the message was written for: a newer one has a message of its own.
      def process(message)
        id, checksum = message.inputs.sole
        record = message.type.constantize.find_by(id:)
        return unless record

        taking_part(message, place: message.place) { EmbeddingProcessingService.new(record).process(expected_hash: checksum) }
      end

      # What the run changes brings messages of its own along.
      def read(message)
        id, commit = message.inputs.sole
        repository = ProjectRepository.find_by(id:)
        return unless repository

        arguments = { trigger: message.options['trigger'] }
        arguments.update(after_sha: commit, triggered_by_user_id: message.options['user_id']) if message.work == 'reindex'
        taking_part(message) { REPOSITORY.fetch(message.work).new.perform(repository, **arguments) }
      end

      def taking_part(message, place: nil, &)
        @sent_fragments ||= Set.new if message.owner?
        participant = Participant.new(authority: authority(message.organisation_id), jobs: self.class, place:,
                                      before_sending: method(:mark_as_sent), sent_fragments: @sent_fragments)
        SourceChanges.with(participant, &)
        raise Deferred, participant.deferred if participant.deferred
      end
    end
  end
end
