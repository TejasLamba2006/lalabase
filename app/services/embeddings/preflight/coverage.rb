# frozen_string_literal: true

# Compare the two sets in one snapshot, keeping only counters per space and type.
# Entry point: physical, compare, report
module Embeddings
  module Preflight
    class Coverage
      TYPES = OrganisationReindexer::TARGETS.pluck(:model).freeze

      def initialize
        @counts = TYPES.index_with { Hash.new(0) }
      end

      # Start with every physical row unmatched. A source visit can account
      # for it at most once (unique key within this space or generation).
      def physical(type, count, indexed)
        values = @counts.fetch(type) { @counts[:unknown_type] ||= Hash.new(0) }
        values[:physical] += count
        values[:indexed] += indexed if indexed
      end

      def compare(source, hash, indexed)
        values = @counts.fetch(source.type)
        key = if source.status != :ready
                source.status
              elsif hash != source.source_hash
                :stale
              elsif !indexed
                :unindexed
              else
                :matching
              end
        values[key] += 1
      end

      def report(expected)
        @counts.to_h do |type, counts|
          found = counts[:matching] + counts[:unindexed] + counts[:stale]
          extra = counts[:excluded] + counts[:repair] + counts[:empty] + counts[:unknown]
          orphan = counts[:physical] - found - extra
          missing = expected.fetch(type, 0) - found
          raise 'Inconsistent source inventory' if orphan.negative? || missing.negative?

          [type, counts.merge(physical: counts[:physical], matching: counts[:matching], missing:, orphan:)]
        end
      end
    end
  end
end
