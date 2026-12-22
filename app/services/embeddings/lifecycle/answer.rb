# frozen_string_literal: true

# Exactly one usable vector per input, or nothing.
# Entry point: vectors!
module Embeddings
  class Lifecycle
    # A paid answer can be short, hold nulls or come in another size.
    module Answer
      module_function

      def vectors!(result, inputs:, dims:)
        vectors = result.vectors
        raise Refused, :invalid_answer unless vectors.is_a?(Array) && vectors.size == inputs && vectors.all? { |vector| usable?(vector, dims) }

        vectors
      end

      def usable?(vector, dims)
        vector.is_a?(Array) && vector.size == dims && vector.all? { |value| value.is_a?(Numeric) && value.real? && value.finite? }
      end
      private_class_method :usable?
    end
  end
end
