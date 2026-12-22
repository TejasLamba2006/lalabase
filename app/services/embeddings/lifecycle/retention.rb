# frozen_string_literal: true

# Removes the vectors of a generation nobody needs any more.
# Entry point: discard, disposable
module Embeddings
  class Lifecycle
    # One named generation of one organisation, and only what was cancelled
    # before it ever served. What serves, what was approved and what a return
    # may ask for stays, however old it is. The order, its attempts and the
    # generation itself stay as well: they say what was done, and that it can
    # never be started again.
    #
    # Nothing calls this by itself. It asks for a permission of its own, which
    # nobody has unless trusted code gives it. The withdrawal of a source is
    # something else: it needs none and takes the source out of every generation.
    class Retention
      # Rows in one transaction, alone with the sources of the organisation.
      SLICE = 1000
      Disposal = Data.define(:organisation_id, :generation_id)

      def initialize(store:)
        @store = store
      end

      # @return [Integer] rows removed, at most a slice
      def discard(generation_id)
        raise Refused, :missing_generation unless Lifecycle.uuid?(generation_id)

        @store.authority.authorize!(Disposal.new(@store.org.id, generation_id), action: :discard)
        refusal = refusals([generation_id]).fetch(generation_id, :missing_generation)
        raise Refused, refusal if refusal

        Vector.of(organisation_id: @store.org.id, generation_id:).order(:embeddable_type, :embeddable_id).limit(SLICE).delete_all
      end

      # Those of these generations that may go.
      def disposable(generation_ids)
        refusals(generation_ids).select { |_, refusal| refusal.nil? }.keys
      end

      private

      # Judged by everything that was ever ordered for a generation, and by
      # whether the outcome of a request is still open there.
      def refusals(generation_ids)
        orders = @store.history.where(target_generation_id: generation_ids).pluck(:target_generation_id, :state, :inflight_batch)
        orders.group_by(&:first).transform_values do |rows|
          next :protected if rows.any? { |_, state, _| state != 'aborted' }

          :unsettled if rows.any?(&:last)
        end
      end
    end
  end
end
