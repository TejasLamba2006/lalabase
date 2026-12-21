# frozen_string_literal: true

# Compare permitted current inputs with a single target generation.
# Entry point: verify!
module Embeddings
  class Lifecycle
    # Current local comparison under an independently attested barrier. A
    # count, a prior report and the ready state are all insufficient.
    class Completeness
      Evidence = Data.define(:order, :action, :fingerprint)

      class Vector < ApplicationRecord
        self.table_name = 'embedding_vectors'
        acts_as_tenant :organisation
      end
      private_constant :Vector

      def initialize(org:, order:, target:)
        @order = order
        @vectors = Vector.where(organisation_id: org.id, generation_id: order.target_generation_id).readonly
        @sources = Preflight::Sources.new(organisation: org, target:)
        @coverage = Preflight::Coverage.new
        @expected = Hash.new(0)
        @digest = Digest::SHA256.new
      end

      def verify!(evidence, action:)
        raise Refused, :unverified unless evidence.is_a?(Evidence) && evidence.order == @order && evidence.action == action

        @vectors.group(:embeddable_type).count.each { |type, count| @coverage.physical(type, count, nil) }
        @sources.each_batch { |batch| compare(batch) }
        unresolved = Preflight::Report::INCOMPLETE_FINDINGS + [:document_head_missing]
        raise Refused, :unverified if @sources.findings.keys.intersect?(unresolved) ||
                                      @sources.owners.values.any? { |counts| counts.key?(:repair) || counts.key?(:unknown) }
        raise Refused, :drift unless @digest.hexdigest == evidence.fingerprint

        @coverage.report(@expected).each_value do |counts|
          raise Refused, :incomplete unless counts[:physical] == counts[:matching] && counts[:missing].zero?
        end
      end

      private

      def compare(batch)
        batch.group_by(&:type).each do |type, entries|
          by_id = entries.index_by(&:id)
          entries.each do |entry|
            raise Refused, :unverified if %i[unknown repair].include?(entry.status)
            next unless entry.status == :ready

            @expected[type] += 1
            @digest << [type, entry.id, entry.assignment, entry.source_hash].to_json
          end
          @vectors.where(embeddable_type: type, embeddable_id: by_id.keys).pluck(:embeddable_id, :source_hash).each do |id, hash|
            @coverage.compare(by_id.fetch(id), hash, true)
          end
        end
      end
    end
  end
end
