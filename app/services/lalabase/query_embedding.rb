# frozen_string_literal: true

module Lalabase
  # Embeds a free-text query for pgvector search, with a length cap applied
  # before the API call. Shared by ProjectRag::Retriever (baseline retrieval)
  # and Tools::SearchCodeSymbols (mid-answer drill-down) so the cap + the
  # provider resolution live in ONE place instead of two near-identical helpers
  # with two separately-named 8000 constants.
  module QueryEmbedding
    # OpenAI-family embedding models cap around 8191 tokens; 8000 chars (~2k
    # tokens) is a safe, provider-agnostic ceiling that also caps cost/latency on
    # pathologically long queries.
    MAX_QUERY_LENGTH = 8000

    # Carry the origin only for the life of this query. The same number of
    # dimensions does not imply the same deployment, even within one tenant.
    class Vector < Array
      attr_reader :source_key

      def initialize(values, source_key)
        super(values)
        @source_key = source_key
      end
    end

    module_function

    # @param provider [#embed_with_usage, nil] inject for tests / reuse; defaults
    #   to the org's authorised search provider.
    # @return [Array<Float>] the query embedding (metering is a side effect).
    def embed(query, organisation, provider: nil)
      provider ||= Lalabase::Llm::Factory.for_feature(:semantic_search, organisation, space: :active)
      source_key = provider.verify_search_access!(organisation)
      model = active_model(provider.organisation)
      matches_query = true
      result = provider.embed_with_usage(text: query.to_s[0, MAX_QUERY_LENGTH], model: model) do |positions|
        matches_query = Lalabase::Llm::Provider.embedding_positions_match?(positions, count: 1, allow_missing: true)
      end
      # Carry reported usage through validation failures just as the adapter
      # does for an answer with the wrong dimensions.
      tokens = result[:total_tokens]
      raise Lalabase::Llm::Provider::InvalidEmbeddingError.new('Expected one embedding for the query', total_tokens: tokens) unless matches_query

      # Even a vector of the right length may contain nulls.
      vector = result[:embedding]
      valid = vector.is_a?(Array) && vector.all? { |value| value.is_a?(Numeric) && value.finite? }
      raise Lalabase::Llm::Provider::InvalidEmbeddingError.new('Invalid query embedding values', total_tokens: tokens) unless valid

      record_usage(organisation, provider, model, tokens)
      Vector.new(vector, source_key)
    rescue Lalabase::Llm::Provider::EmbeddingResponseError => e
      record_usage(organisation, provider, model, e.total_tokens) if e.total_tokens
      raise
    end

    # ONE metering row per search query (decision 1A, test 12). Best-effort —
    # record_embedding never raises, so a metering hiccup can't break search.
    def record_usage(organisation, provider, model, total_tokens)
      Lalabase::Llm::UsageTracking.record_embedding(
        organisation:, provider:, total_tokens:, action: Lalabase::Llm::ActionRegistry::SEMANTIC_SEARCH,
        model:, call_type: 'semantic_search'
      )
    end
    private_class_method :record_usage

    # The model of the org's ACTIVE space, passed explicitly to the embed call.
    #
    # The rows that are read belong to that space, so the query has to come from
    # its model and from no other one. A provider sends the model it was built
    # with, and `provider:` can be handed in: one built for another space would
    # select the right ROWS and compare them with a vector of the wrong MODEL (the
    # 2026-07-30 production incident). Pinned by a spec on the OPENAI path.
    def active_model(organisation)
      Lalabase::Llm::Factory.embedding_space_for(organisation, space: :active)[:embedding_model]
    end
  end
end
