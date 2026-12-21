# frozen_string_literal: true

# A conditional quote at the selected credential's current tariff. Never
# look up a provider default, reserve a budget or attribute usage.
# Entry point: report
module Embeddings
  module Preflight
    class Pricing
      ACTION = Lalabase::Llm::ActionRegistry::DOCUMENT_INDEXING
      TARIFF = Lalabase::Llm::ActionRegistry::ACTIONS.fetch(ACTION)

      def initialize(organisation:, target:)
        @organisation = organisation
        @target = target
      end

      def report(tokens:, upper_tokens:)
        # Neither the number of retries nor later changes have a hard cap.
        # With no work there are no requests and no minimum booking.
        overall = tokens.zero? ? 0 : nil
        { pricing: amounts(tokens, estimate: true).merge(action: ACTION, basis: tokens.zero? ? :empty : basis),
          single_pass_upper: amounts(upper_tokens).merge(tokens: upper_tokens),
          overall_upper: amounts(overall), quota: quota }
      end

      private

      def credential
        candidate = @target.credential
        return unless candidate && @target.kind == 'system' && candidate.provider == @target.provider
        return unless AiCredentialPricing::EMBEDDING_PURPOSES.include?(candidate.purpose)

        candidate
      end

      def basis
        return :external if @target.kind == 'own'
        return :unknown if @target.model.blank? || !credential

        price = credential.embedding_cost_per_1m_cents
        return :unknown if price.nil? || price.negative?
        return :credential if price.positive?

        # A quota credential requires a positive price, even on legacy data.
        credential.included_in_quota? ? :unknown : :zero_rate
      end

      def amounts(tokens, estimate: false)
        # One usage row per metered run. Read the registry's block rule
        # directly so even very large upper bounds never pass through Float.
        credits = tokens.ceildiv(TARIFF.fetch(:per_tokens)) * TARIFF.fetch(:credits) if tokens
        cost = micro_eur(tokens)
        { credits:, quota_credits: quota_credits(credits), micro_eur: estimate ? cost&.to_s('F') : cost&.ceil }
      end

      def micro_eur(tokens)
        return BigDecimal(0) if tokens&.zero? || basis == :zero_rate
        return unless tokens && basis == :credential

        Lalabase::Llm::CostCalculator.embedding_cents(credential:, tokens:) * 10_000
      end

      def quota_credits(credits)
        return 0 if credits&.zero? || quota[:state] == :not_counted

        credits unless quota[:state] == :unknown
      end

      def quota
        @quota ||= current_quota
      end

      def current_quota
        return { state: :not_counted } if @target.kind == 'own' || (credential && !credential.included_in_quota?)
        return { state: :unknown } unless credential

        ledger = Lalabase::Llm::QuotaLedger.for(@organisation)
        { state: ledger.state, used: ledger.used, budget: ledger.budget, buffer: ledger.buffer,
          remaining_to_limit: [ledger.hard_limit - ledger.used, 0].max }
      end
    end
  end
end
