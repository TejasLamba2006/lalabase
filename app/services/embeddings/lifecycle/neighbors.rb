# frozen_string_literal: true

# Nearest neighbours inside one generation.
# Entry point: call
module Embeddings
  class Lifecycle
    # Metric, casts, ordering and shape of a hit are those of the standard
    # search. What differs is where the vectors come from and that a short
    # answer is never taken for the whole one.
    #
    # The ANN indexes hold the vectors of every organisation and generation.
    # Such a scan hands out its nearest candidates first and the conditions
    # drop rows afterwards, so a small stock among many foreign neighbours
    # could come back short or empty. Then the same rows are ranked exactly, in
    # full precision, by an expression no ANN index can serve.
    class Neighbors < NearestNeighbors
      VECTORS = 'embedding_vectors'
      ANN_TYPES = %w[Fragment CodeSymbol].freeze
      # More candidates than hits, within what pgvector accepts.
      EF_SEARCH = (100..1000)

      # generation_id and dims from a route that was confirmed in the same
      # transaction this runs in.
      def initialize(generation_id:, dims:, limit:, **)
        super(limit:, ef_search: (Integer(limit) * 4).clamp(EF_SEARCH), **)
        @generation_id = generation_id
        @dims = dims
        @exact = ANN_TYPES.exclude?(@embeddable_type)
      end

      def call
        hits = super
        return hits if @exact || hits.size == @limit

        @exact = true
        super
      end

      private

      attr_reader :dims

      def open_space; end

      def readable(sources)
        Readable.call(sources:, org: @organisation, generation_id: @generation_id, dims:)
      end

      def order_expression
        return super unless @exact

        literal = klass.connection.quote("[#{@query_vector.join(',')}]")
        "embedding_vectors.embedding #{operator} #{literal}::vector"
      end
    end
  end
end
