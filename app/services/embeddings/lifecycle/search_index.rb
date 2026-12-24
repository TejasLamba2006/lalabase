# frozen_string_literal: true

# The `search_index:` of the readers over the generation that may serve now.
# Entry point: embed, nearest, vectors, covers?
module Embeddings
  class Lifecycle
    # Built by trusted code for one organisation, together with the authority
    # that vouches for its access. It answers from the activated generation or
    # refuses. It never reads the vectors of the standard index.
    class SearchIndex
      # What a reader gets for its text. The values serve a similarity and
      # nothing else: which generation they belong to is known to the index that
      # issued them, by identity. A copy, an array or an object somebody put
      # together has no entry there.
      class Query
        delegate :empty?, :length, to: :@values

        def initialize(values:)
          @values = values.freeze
        end

        def to_a = @values

        def inspect = '#<Query>'
      end
      private_constant :Query

      Issued = Data.define(:route, :shown) do
        # A caller can use one query for several overlapping scopes. A
        # second lookup must not silently replace the first hit's version.
        def verify!(type, id, hash)
          previous = shown[[type, id]]
          raise Refused, :stale if previous && previous != hash
        end
      end
      private_constant :Issued

      def initialize(organisation_id:, authority:)
        @organisation_id = organisation_id
        @lifecycle = Lifecycle.new(organisation_id:, authority:)
        @issued = {}.compare_by_identity
      end

      def embed(text, organisation, provider: nil)
        raise ArgumentError, 'a generation is searched through its own access' if provider

        serving(organisation) do
          route = @lifecycle.resolve.reader
          raise Refused, route.reason if route.reason

          answer = @lifecycle.embed(route:, input: text.to_s[0, Lalabase::QueryEmbedding::MAX_QUERY_LENGTH])
          query = Query.new(values: answer.vectors.sole)
          @issued[query] = Issued.new(route, {})
          query
        end
      end

      # The rows are loaded here, never handed out as a statement that could
      # run after the permission ended. Loading them takes a moment, so what is
      # returned is asked for once more, in a transaction of its own.
      def nearest(embeddable_type:, organisation:, query_vector:, limit:, scope: nil, with_vectors: false)
        serving(organisation) do
          issued = issued!(query_vector)
          options = { embeddable_type:, query_vector: query_vector.to_a, limit:, scope:, with_vectors: }
          hits = read(issued) { |org, place| Neighbors.call(organisation: org, **place, **options) }
          next hits if hits.empty?

          confirmed = source_hashes(issued, scope || embeddable_type.constantize.all, hits.map { |hit| hit.record.id })
          column = SourceChanges::Tree::TEXTS.fetch(embeddable_type)
          matching = hits.select { |hit| confirmed[hit.record.id] == ContentEmbedding.source_hash_for(hit.record.public_send(column)) }
          # Remember this whole result only after every overlap agrees.
          versions = matching.to_h do |hit|
            id = hit.record.id
            hash = confirmed.fetch(id)
            issued.verify!(embeddable_type, id, hash)
            [[embeddable_type, id], hash]
          end
          issued.shown.merge!(versions)
          matching
        end
      end

      # Vectors of records found by any means, also by words alone. A record
      # that nearest returned for this query may have been withdrawn or
      # reindexed under the same id. The caller's list then mixes two states.
      def vectors(embeddable_type:, organisation:, ids:, query_vector:)
        serving(organisation) do
          issued = issued!(query_vector)
          sources = embeddable_type.constantize.all
          found = held(issued, sources, ids) { |rows| rows.pluck(:id, 'embedding_vectors.source_hash', 'embedding_vectors.embedding') }
          remaining = source_hashes(issued, sources, ids)
          ids.each { |id| issued.verify!(embeddable_type, id, remaining[id]) }

          found.each_with_object({}) do |(id, hash, vector), values|
            values[id] = vector_type.deserialize(vector) if remaining[id] == hash
          end
        end
      end

      # Whether every source in the scope has a vector here. Without that, no
      # hit means "not compared" as well as "nothing similar".
      # owners: the records whose fragments the scope is about. One that was not
      # cut into fragments yet is nowhere in the scope, and was not compared.
      def covers?(embeddable_type:, organisation:, query_vector:, scope: nil, owners: nil)
        serving(organisation) do
          sources = scope || embeddable_type.constantize.all
          read(issued!(query_vector)) do |org, place|
            readable = Readable.call(sources: sources.klass.all, org:, **place)
            sources.where(organisation_id: org.id).where.not(id: readable.select(:id)).none? &&
              (owners.nil? || owners.where(organisation_id: org.id).where.missing(:fragments).none?)
          end
        end
      end

      private

      def issued!(query)
        @issued.fetch(query) { raise Refused, :unbound_query }
      end

      def read(issued)
        route = issued.route
        @lifecycle.read(route) { |store| yield store.org, { generation_id: route.generation_id, dims: route.target.dims } }
      end

      # Which of these records may still answer. The block loads its rows
      # inside the transaction.
      def held(issued, sources, ids)
        bare = sources.except(:includes, :preload, :eager_load, :order, :limit, :offset).where(id: ids)
        read(issued) { |org, place| yield Readable.call(sources: bare, org:, **place) }
      end

      def source_hashes(issued, sources, ids)
        held(issued, sources, ids) { |rows| rows.pluck(:id, 'embedding_vectors.source_hash').to_h }
      end

      def vector_type
        ContentEmbedding.type_for_attribute('embedding')
      end

      # The errors the readers already know, each with its local way out.
      def serving(organisation)
        raise Refused, :invalid_organisation unless organisation&.id == @organisation_id

        yield
      rescue Refused => e
        raise reader_error(e.reason), cause: nil
      end

      def reader_error(reason)
        case reason
        when :ai_disabled then Lalabase::Llm::AiDisabledError.new
        when :quota then Lalabase::Llm::QuotaExceededError.new
        when *UNANSWERED, :not_sent then Lalabase::Llm::Provider::Error.new('Semantic search did not answer')
        when :local then Lalabase::Llm::Factory::MissingCredentialError.new(reason: :not_configured)
        else Lalabase::Llm::Factory::MissingCredentialError.new(reason: :access_changed)
        end
      end
    end
  end
end
