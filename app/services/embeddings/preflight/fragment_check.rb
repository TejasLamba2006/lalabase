# frozen_string_literal: true

# Check the same multiset as EmbeddingProcessingService, including repeated chunks.
module Embeddings
  module Preflight
    module FragmentCheck
      def self.call(owner:, cuts: Cuts.new)
        text = owner.plain_text_version
        parts = owner.fragments
        return %i[empty no_text] if text.blank? && parts.empty?
        return %i[repair stale_fragments] if text.blank?

        expected = cuts.of(text)
        cuts.compare(owner, expected) { compare(parts, expected) }
      end

      def self.compare(parts, expected)
        actual = parts.map(&:plain_text_content)
        return %i[repair empty_fragment] if actual.any?(&:blank?)
        return [:repair, expected.problem] if expected.problem
        return %i[repair missing_fragments] if parts.empty?

        versions = parts.map(&:version_token).uniq
        return %i[repair invalid_version] if versions.any?(&:blank?)
        return %i[repair mixed_versions] if versions.size > 1
        return %i[repair missing_fragments] if actual.size < expected.size
        return %i[repair stale_fragments] unless Cuts.checksum(actual) == expected.checksum

        %i[ready current]
      end
      private_class_method :compare
    end
  end
end
