# frozen_string_literal: true

# Exactly one usable vector per input, or nothing.
# Entry point: validate!
module Embeddings
  class Lifecycle
    # A paid answer can be short, hold nulls or come in another size.
    module Answer
      module_function

      def validate!(vectors, inputs:, dims:)
        raise Refused, :invalid_answer unless vectors.is_a?(Array) && vectors.size == inputs && vectors.all? { |vector| usable?(vector, dims) }
      end

      def usable?(vector, dims)
        return false unless vector.is_a?(Array) && vector.size == dims

        # A direction must survive the precision used by the index. In
        # particular, a finite Ruby vector can have a NaN cosine distance.
        peak = 0.0
        squared_length = 0.0
        vector.each do |value|
          return false unless value.is_a?(Numeric) && value.real? && value.finite?

          magnitude = value.to_f.abs
          peak = magnitude if magnitude > peak
          squared_length += magnitude * magnitude
        end

        peak = single_precision(peak)
        if NearestNeighbors::INDEX_CAST_TYPE.fetch(dims) == 'halfvec'
          # Binary16 rounds these two midpoints to zero and infinity.
          return peak > 2.0**-25 && peak < 65_520
        end

        # pgvector accumulates squared components in single precision.
        single_precision(peak * peak).positive? && single_precision(squared_length).finite?
      end

      def single_precision(value) = [value].pack('f').unpack1('f')
      private_class_method :usable?, :single_precision
    end
  end
end
