# frozen_string_literal: true

# What somebody who takes part in the changes of the sources has to answer.
# Entry point: join, withdraw, deliver, accept, write
module Embeddings
  module SourceChanges
    class Participant
      # Inside the transaction, in front of its first change.
      def join(_organisation_ids)
        raise NotImplementedError
      end

      # Inside the transaction, while the sources still stand: remove what was
      # made from them. `sources` are relations on the classes that carry a
      # vector.
      def withdraw(_organisation_id, _sources)
        raise NotImplementedError
      end

      # After the outermost commit: these records need a new look.
      def deliver(_organisation_id, _type, _ids)
        raise NotImplementedError
      end

      # A job of the standard index is about to be enqueued. True when it was
      # taken over and must not be.
      def accept(_job)
        raise NotImplementedError
      end

      # Now, outside a transaction. True when each of them has its vector.
      def write(_organisation_id, _type, _ids)
        raise NotImplementedError
      end
    end
  end
end
