# frozen_string_literal: true

# Semantic search over the vectors of the access an organisation uses today.
# Entry point: embed, nearest, vectors, covers?
module Embeddings
  # What a reader searches with. Every reader takes `search_index:` and has
  # this one by default, so an entry point that names none works as before.
  # Another index is an object that trusted code built and handed over. No row,
  # no setting and no parameter of a request chooses one, and a reader never
  # falls back from the index it was given to this one.
  module StandardIndex
    module_function

    def embed(text, organisation, **)
      Lalabase::QueryEmbedding.embed(text, organisation, **)
    end

    def nearest(**)
      NearestNeighbors.call(**)
    end

    # Vectors of records already found, by id. A record without a row in the
    # current space is left out. The space is the one the query came from: a
    # similarity between two spaces would be a number without a meaning.
    def vectors(embeddable_type:, organisation:, ids:, query_vector:)
      space = Lalabase::Llm::Factory.search_space_for(organisation, vector: query_vector)
      ContentEmbedding.where(embeddable_type:, embeddable_id: ids, organisation_id: organisation.id, indexed: true, **space)
                      .pluck(:embeddable_id, :embedding).to_h
    end

    # Says nothing about gaps: the index health answers for those.
    def covers?(**)
      true
    end
  end
end
