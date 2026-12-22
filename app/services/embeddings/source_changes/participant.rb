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

      # Once after the outermost commit: these records need a new look.
      # `sources` are type => ids. `again` are those that stayed what they were,
      # see SourceChanges.look_again. Must not raise, the change is written.
      def deliver(_organisation_id, _sources, again: {})
        raise NotImplementedError
      end

      # A run over a repository that changed is asked for. True when it was
      # taken over, false when the job itself has to be enqueued.
      def accept(_job, _repository, _arguments)
        raise NotImplementedError
      end

      # Now, outside a transaction. True when each of them has its vector, nil
      # when that is not for this work to say.
      def write(_organisation_id, _type, _ids)
        raise NotImplementedError
      end
    end
  end
end
