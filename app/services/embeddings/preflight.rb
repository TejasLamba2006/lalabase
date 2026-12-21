# frozen_string_literal: true

# One local, repeatable snapshot. Only the aggregate report leaves the transaction.
module Embeddings
  module Preflight
    class InvalidOrganisation < StandardError; end
    class Unavailable < StandardError; end

    UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

    def self.call(organisation_id:)
      raise InvalidOrganisation unless organisation_id.is_a?(String) && UUID.match?(organisation_id)

      Rails.logger.silence do
        ApplicationRecord.uncached do
          ApplicationRecord.transaction(isolation: :repeatable_read) do
            ApplicationRecord.connection.execute('SET TRANSACTION READ ONLY')
            organisation = Organisation.find_by(id: organisation_id) || raise(InvalidOrganisation)
            ActsAsTenant.with_tenant(organisation) { Report.new(organisation:).build }
          end
        end
      end
    rescue InvalidOrganisation
      raise
    rescue StandardError
      raise Unavailable, cause: nil
    end

    class Report
      INCOMPLETE_FINDINGS = %i[page_count_mismatch page_count_unverified revision_unverified
                               symbol_count_mismatch symbol_count_unverified vision_missing].freeze

      def initialize(organisation:)
        @org = organisation
        @target = Destination.call(organisation:)
        @inventory = Inventory.new(organisation:, target: @target)
        @estimate = Estimate.new(organisation:, target: @target)
        @sources = Sources.new(organisation:, target: @target)
        @inputs = Coverage::TYPES.index_with { {} }
      end

      def build
        @sources.each_batch do |batch|
          @inventory.compare(batch)
          batch.each { |entry| record(entry) }
        end
        inventory = @inventory.report
        reasons = uncertainties
        estimate = quote(reasons)
        reasons << :empty_scope if estimate.dig(:total, :records).zero?
        blockers = @target.blockers + @estimate.blockers
        {
          organisation_id: @org.id, destination: @target.report,
          owners: @sources.owners, inputs: @inputs, findings: @sources.findings,
          inventory:, estimate:,
          blockers: blockers.uniq.sort, uncertainties: reasons.uniq.sort, status: status(blockers, reasons)
        }
      end

      private

      # A zero quote for the verified subset does not bound the price of
      # replacing missing or unverifiable inputs.
      def quote(reasons)
        estimate = @estimate.report
        return estimate unless reasons.intersect?(%i[incomplete_sources document_head_missing source_loss])

        pricing = estimate.fetch(:pricing)
        pricing = pricing.merge(basis: :no_ready_inputs) if estimate.dig(:total, :records).zero?
        estimate.merge(pricing:, overall_upper: estimate.fetch(:overall_upper).transform_values { nil })
      end

      def record(entry)
        counts = @inputs.fetch(entry.type)
        counts[entry.status] ||= Hash.new(0)
        counts[entry.status][entry.reason] += 1
        @estimate.add(entry) if entry.status == :ready
      end

      def uncertainties
        reasons = @target.uncertainties + @inventory.uncertainties + @estimate.uncertainties
        kinds = @inputs.values + @sources.owners.values
        incomplete = kinds.any? { |counts| counts[:repair].present? || counts[:unknown].present? }
        reasons << :incomplete_sources if incomplete || @sources.findings.keys.intersect?(INCOMPLETE_FINDINGS)
        reasons << :document_head_missing if @sources.findings[:document_head_missing].to_i.positive?
        reasons
      end

      def status(blockers, reasons)
        return :prohibited if blockers.any?
        return :clarify if reasons.any?

        :ready
      end
    end
  end
end
