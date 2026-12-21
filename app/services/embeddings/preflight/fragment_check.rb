# frozen_string_literal: true

# Check the same multiset as EmbeddingProcessingService, including repeated chunks.
module Embeddings
  module Preflight
    module FragmentCheck
      IGNORED = ' .!?'

      def self.call(owner:)
        text = owner.plain_text_version
        parts = owner.fragments
        return %i[empty no_text] if text.blank? && parts.empty?
        return %i[repair stale_fragments] if text.blank?

        splitter = TextProcessingService.new(text)
        expected = splitter.split_text_into_fragments
        actual = parts.map(&:plain_text_content)
        return %i[repair empty_fragment] if expected.any?(&:blank?) || actual.any?(&:blank?)

        # The splitter inserts spaces between sentences and keeps only the first
        # mark of a run such as "..." or "?!". Compare every other character so
        # an unpunctuated tail cannot disappear unnoticed.
        return %i[repair splitter_loss] unless expected.join.delete(IGNORED) == splitter.clean_text.delete(IGNORED)
        return %i[repair missing_fragments] if parts.empty?

        versions = parts.map(&:version_token).uniq
        return %i[repair invalid_version] if versions.any?(&:blank?)
        return %i[repair mixed_versions] if versions.size > 1
        return %i[repair missing_fragments] if actual.size < expected.size
        return %i[repair stale_fragments] unless actual.tally == expected.tally

        %i[ready current]
      end
    end
  end
end
