# frozen_string_literal: true

# Takes part in the changes of the sources for the generations of an organisation.
# Entry point: join, withdraw, deliver, accept, write
module Embeddings
  class Lifecycle
    # What it removes needs no permission: a source that is withdrawn is
    # withdrawn with the AI switched off, without an access and in a paused
    # build as well.
    class Participant < SourceChanges::Participant
      def initialize(authority:)
        super()
        raise Refused, :missing_authority unless authority.is_a?(Authority)

        @authority = authority
      end

      def join(organisation_ids)
        Barrier.share(*organisation_ids)
      end

      # Every generation of the organisation, whichever serves now.
      def withdraw(organisation_id, sources)
        sources.each do |source|
          Vector.unscoped.where(organisation_id:, embeddable_type: source.klass.name, embeddable_id: source.select(:id)).delete_all
        end
      end
    end
  end
end
