# frozen_string_literal: true

# app/services/prompt_building_service.rb

class PromptBuildingService
  # Size of the retrieved context window (was an inline magic number).
  RELEVANT_FRAGMENTS_LIMIT = 15

  def initialize(question, organisation, search_index: Embeddings::StandardIndex)
    @question = question
    @organisation = organisation
    @search_index = search_index
  end

  def call
    # Generate the embedding of the question via the org's embedding provider.
    question_embedding = @search_index.embed(@question, @organisation)

    # Retrieve the most similar text fragments — org-wide, through the ONE read seam
    # over the content_embeddings sidecar (embedding v2 PR 4b).
    hits = @search_index.nearest(
      embeddable_type: 'Fragment', organisation: @organisation,
      query_vector: question_embedding, limit: RELEVANT_FRAGMENTS_LIMIT
    )

    # Build the context
    context = hits.map { |hit| hit.record.plain_text_content }.join("\n\n")

    # Build the prompt for ChatGPT
    Lalabase::Llm::Prompts.text('knowledge_question.with_context', context: context, question: @question)
  rescue StandardError => e
    # Any embedding/provider failure (auth, rate limit, missing credential, …)
    # degrades gracefully to a context-free prompt instead of failing the chat.
    Rails.logger.warn "Could not generate embeddings, falling back to simple prompt: #{e.message}"

    # Fallback: simple prompt without context
    Lalabase::Llm::Prompts.text('knowledge_question.without_context', question: @question)
  end
end
