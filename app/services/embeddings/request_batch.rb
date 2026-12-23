# frozen_string_literal: true

# Split a list of inputs before claiming a reservation or sending a request.
# Entry point: split
module Embeddings
  module RequestBatch
    class InputTooLarge < Lalabase::Llm::Provider::Error; end

    # OpenAI's limit is in tokens. As in preflight, UTF-8 bytes give a
    # conservative upper bound for byte-pair encodings. Never split a text
    # itself: that would change the meaning of its vector.
    OPENAI_BYTES = 300_000

    def self.split(inputs, provider:)
      return [] if inputs.empty?

      limit = Lalabase::Llm::Factory.texts_per_embedding_request(provider)
      return inputs.each_slice(limit).to_a if limit
      return [inputs] unless provider == AiCredential::PROVIDER_OPENAI

      bytes = 0
      inputs.slice_before do |input|
        size = yield(input)
        raise InputTooLarge, 'One embedding input exceeds the OpenAI request budget' if size > OPENAI_BYTES

        full = bytes + size > OPENAI_BYTES
        bytes = full ? size : bytes + size
        full
      end.to_a
    end
  end
end
