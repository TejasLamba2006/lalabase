# frozen_string_literal: true

# Measure every ready input once, independently of any retained vectors.
# Entry point: add, report
module Embeddings
  module Preflight
    class Estimate
      # Planning assumptions, not discovered endpoint capabilities. A compatible
      # deployment can use the same name with an entirely different tokenizer.
      OPENAI_BPE_MODELS = %w[text-embedding-ada-002 text-embedding-3-small text-embedding-3-large].freeze
      OPENAI_INPUT_SCREEN = 8191
      OPENAI_BATCH_SCREEN = 300_000
      VERTEX_INPUT_SCREEN = 2048

      def initialize(organisation:, target:)
        @target = target
        @pricing = Pricing.new(organisation:, target:)
        @volumes = OrganisationReindexer::TARGETS.to_h do |spec|
          [spec.fetch(:model), Volume.new(batch_size:, batch_screen:, input_screen:)]
        end
      end

      def add(entry)
        @report = nil
        @volumes.fetch(entry.type).add(entry)
      end

      def report
        @report ||= begin
          by_type = @volumes.transform_values(&:report)
          total = totals(by_type.values)
          # A byte-pair merge can only reduce the byte count. Conditional
          # on one encoding of exactly the supplied UTF-8 bytes per input.
          upper_tokens = total[:bytes] if total[:records].zero? || openai_bpe?
          costs = @pricing.report(tokens: total[:tokens], upper_tokens:)
          costs.merge(by_type:, total:, assumptions: assumptions)
        end
      end

      def blockers
        report[:quota][:state] == :exhausted ? [:quota_exhausted] : []
      end

      def uncertainties
        return [] if report[:total][:records].zero?

        reasons = [:unbounded_follow_up]
        reasons << :price_unavailable if report[:pricing][:basis] == :unknown
        reasons << :external_price if report[:pricing][:basis] == :external
        reasons << :input_limit_risk if report[:total][:input_risks]&.positive?
        reasons << :input_limits_unknown unless input_screen
        remaining = report[:quota][:remaining_to_limit]
        reasons << :quota_shortfall if remaining && report[:pricing][:quota_credits] > remaining
        reasons
      end

      private

      def totals(volumes)
        total = volumes.first.keys.index_with do |key|
          values = volumes.pluck(key)
          values.sum unless values.include?(nil)
        end
        total.merge(raw_vector_bytes: raw_bytes(total[:records]))
      end

      def raw_bytes(records)
        return 0 if records.zero?
        return unless Organisation::SUPPORTED_DIMS.include?(@target.dims)

        4 * @target.dims * records
      end

      def openai_bpe?
        @target.provider == AiCredential::PROVIDER_OPENAI && OPENAI_BPE_MODELS.include?(@target.model)
      end

      def input_screen
        return OPENAI_INPUT_SCREEN if openai_bpe?
        return unless @target.provider == AiCredential::PROVIDER_GOOGLE

        VERTEX_INPUT_SCREEN if @target.model == Lalabase::Llm::GoogleVertexProvider::DEFAULT_EMBEDDING_MODEL
      end

      def batch_screen
        OPENAI_BATCH_SCREEN if openai_bpe?
      end

      def batch_size
        case @target.provider
        when AiCredential::PROVIDER_GOOGLE then 1
        when AiCredential::PROVIDER_OPENAI, AiCredential::PROVIDER_OPENAI_COMPATIBLE
          OrganisationReindexer::BATCH_SIZE
        end
      end

      def assumptions
        { target: :configured, scope: :ready_inputs, characters_per_token: SwitchEstimate::CHARS_PER_TOKEN, rounding: :per_input,
          texts_per_request: batch_size, input_screen_bytes: input_screen, request_screen_bytes: batch_screen,
          upper_token_basis: openai_bpe? ? :utf8_byte_pairs : :unknown, bookings: :one_per_run,
          retries: :excluded, follow_up: :excluded, additional_storage: %i[tables indexes reserves wal backups] }
      end

      # A partially filled request survives database batch boundaries. Keep
      # one accumulator per source type, even for an empty type.
      class Volume
        def initialize(batch_size:, batch_screen:, input_screen:)
          @batch_size = batch_size
          @batch_screen = batch_screen
          @input_screen = input_screen
          @batch_count = @batch_bytes = 0
          @counts = { records: 0, characters: 0, bytes: 0, tokens: 0, requests: 0, input_risks: 0 }
        end

        def add(entry)
          @counts[:records] += 1
          @counts[:characters] += entry.characters
          @counts[:bytes] += entry.bytes
          @counts[:tokens] += entry.characters.ceildiv(SwitchEstimate::CHARS_PER_TOKEN)
          @counts[:input_risks] += 1 if @input_screen && entry.bytes > @input_screen
          count_request(entry.bytes) if @batch_size
        end

        def report
          counts = @counts.dup
          return counts if counts[:records].zero?

          counts[:requests] = nil unless @batch_size
          counts[:input_risks] = nil unless @input_screen
          counts
        end

        private

        def count_request(bytes)
          if @batch_count.zero? || @batch_count == @batch_size || (@batch_screen && @batch_bytes + bytes > @batch_screen)
            @counts[:requests] += 1
            @batch_count = @batch_bytes = 0
          end
          @batch_count += 1
          @batch_bytes += bytes
        end
      end
    end
  end
end
