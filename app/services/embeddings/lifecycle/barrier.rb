# frozen_string_literal: true

# One transaction-bound lock per organisation, in front of every other lock.
# Entry point: share, exclude
module Embeddings
  class Lifecycle
    # A change of a source, of its owner or of its release shares it before
    # the first row moves. The final comparison with the handover, the store of
    # an answer and the retention hold it alone. A lock on the organisation or
    # on existing sources cannot replace it: neither sees a first insert.
    module Barrier
      # How long the exclusive side waits, for this lock and every later one.
      # Changes of users queue behind it for that long.
      PATIENCE = '5s'

      SHARED = 'SELECT pg_advisory_xact_lock_shared(hashtextextended(?, 0))'
      ALONE = 'SELECT pg_advisory_xact_lock(hashtextextended(?, 0))'

      module_function

      # Several organisations always in the same order.
      def share(*organisation_ids)
        organisation_ids.uniq.sort.each { |id| take(SHARED, id) }
      end

      def exclude(organisation_id)
        connection = ApplicationRecord.connection
        connection.execute("SET LOCAL lock_timeout = #{connection.quote(PATIENCE)}")
        take(ALONE, organisation_id)
      end

      def take(statement, organisation_id)
        connection = ApplicationRecord.connection
        raise Refused, :transaction_required unless connection.transaction_open?

        connection.execute(ApplicationRecord.sanitize_sql_array([statement, "embedding_sources:#{organisation_id}"]))
      end
      private_class_method :take
    end
  end
end
