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
      def initialize(authority:, place: nil)
        super()
        raise Refused, :missing_authority unless authority.is_a?(Authority)

        @authority = authority
        @place = place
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

      # What is refused stays without a vector, which is not a failure of the
      # work around it. A request that was answered badly is one.
      def write(organisation_id, type, ids)
        return false unless @place

        (ids - Writer.call(organisation_id:, authority: @authority, type:, ids:, place: @place)).empty?
      rescue Deferred => e
        @deferred = e.reason
        false
      rescue Refused => e
        raise Lalabase::Llm::Provider::Error, 'The endpoint of the search index did not answer', cause: nil if UNANSWERED.include?(e.reason)

        false
      end
    end
  end
end
