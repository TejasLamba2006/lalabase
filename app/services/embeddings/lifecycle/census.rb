# frozen_string_literal: true

# One pass over the sources of an organisation beside the vectors of named generations.
# Entry point: each_group, count
module Embeddings
  class Lifecycle
    # The comparison every step relies on: what is missing for a build, whether
    # a target is complete, and what a status shows. Nothing but identities,
    # hashes and counters is kept, and no vector is ever read. Each generation
    # is counted by itself: the same input may stand in several.
    class Census
      UNRESOLVED = %i[unknown repair].freeze
      UNRESOLVED_FINDINGS = [*Preflight::Report::INCOMPLETE_FINDINGS, :document_head_missing].freeze

      delegate :owners, :findings, to: :@sources

      def initialize(org:, target:, generation_ids:, cuts: Preflight::Cuts.new)
        @generation_ids = generation_ids
        @vectors = Vector.where(organisation_id: org.id, generation_id: generation_ids).readonly
        @sources = Preflight::Sources.new(organisation: org, target:, cuts:)
      end

      # Yields a type, some of its inputs and for each generation the input id
      # => hash of the text its vector was made from.
      def each_group
        @sources.each_batch do |batch|
          batch.group_by(&:type).each do |type, inputs|
            kept = @generation_ids.index_with { {} }
            rows = @vectors.where(embeddable_type: type, embeddable_id: inputs.map(&:id)) if @generation_ids.any?
            rows&.pluck(:generation_id, :embeddable_id, :source_hash)&.each { |generation_id, id, hash| kept[generation_id][id] = hash }
            yield type, inputs, kept
          end
        end
      end

      # The block sees every group as it passes.
      # @return [Hash] generation id => type => counters, see Preflight::Coverage
      def count
        coverage = @generation_ids.index_with { Preflight::Coverage.new }
        expected = Hash.new(0)
        @vectors.group(:generation_id, :embeddable_type).count.each { |(id, type), rows| coverage.fetch(id).physical(type, rows, nil) } if @generation_ids.any?
        each_group do |type, inputs, kept|
          expected[type] += inputs.count { |input| input.status == :ready }
          kept.each do |id, hashes|
            inputs.each { |input| coverage.fetch(id).compare(input, hashes[input.id], true) if hashes.key?(input.id) }
          end
          yield type, inputs if block_given?
        end
        coverage.transform_values { |counted| counted.report(expected).each { |type, counts| counts[:expected] = expected[type] } }
      end

      # After a pass: whether something about the stock itself is unclear.
      def unresolved?
        findings.keys.intersect?(UNRESOLVED_FINDINGS) || owners.values.any? { |counts| counts.keys.intersect?(UNRESOLVED) }
      end
    end
  end
end
