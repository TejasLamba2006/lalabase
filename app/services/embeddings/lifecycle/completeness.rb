# frozen_string_literal: true

# Compare permitted current inputs with a single target generation.
# Entry point: verify!
module Embeddings
  class Lifecycle
    # Current local comparison under an independently attested barrier. A
    # count, a prior report and the ready state are all insufficient.
    class Completeness
      Evidence = Data.define(:order, :action, :fingerprint)

      def initialize(org:, order:, target:, cuts:)
        @order = order
        @census = Census.new(org:, target:, generation_ids: [order.target_generation_id], cuts:)
        @digest = Digest::SHA256.new
      end

      def verify!(evidence, action:)
        raise Refused, :unverified unless evidence.is_a?(Evidence) && evidence.order == @order && evidence.action == action

        counted = @census.count { |type, inputs| note(type, inputs) }.fetch(@order.target_generation_id)
        raise Refused, :unverified if @census.unresolved?
        raise Refused, :drift unless @digest.hexdigest == evidence.fingerprint

        counted.each_value do |counts|
          raise Refused, :incomplete unless counts[:physical] == counts[:matching] && counts[:missing].zero?
        end
      end

      private

      def note(type, inputs)
        inputs.each do |input|
          raise Refused, :unverified if Census::UNRESOLVED.include?(input.status)

          @digest << [type, input.id, input.assignment, input.source_hash].to_json if input.status == :ready
        end
      end
    end
  end
end
