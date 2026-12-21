# frozen_string_literal: true

# Check the same multiset as EmbeddingProcessingService, including repeated chunks.
module Embeddings
  module Preflight
    module FragmentCheck
      def self.call(owner:)
        text = owner.plain_text_version
        parts = owner.fragments
        return %i[empty no_text] if text.blank? && parts.empty?
        return %i[repair stale_fragments] if text.blank?

        splitter = TextProcessingService.new(text)
        expected = splitter.split_text_into_fragments
        actual = parts.map(&:plain_text_content)
        return %i[repair empty_fragment] if expected.any?(&:blank?) || actual.any?(&:blank?)

        # The splitter drops marks outside a sentence ("...", "?!") and whatever
        # follows the last mark. Compare letters and digits so a tail of words
        # cannot disappear unnoticed, while a closing quote or bracket does not count.
        return %i[repair splitter_loss] unless words(expected.join) == words(splitter.clean_text)
        return %i[repair missing_fragments] if parts.empty?

        versions = parts.map(&:version_token).uniq
        return %i[repair invalid_version] if versions.any?(&:blank?)
        return %i[repair mixed_versions] if versions.size > 1
        return %i[repair missing_fragments] if actual.size < expected.size
        return %i[repair stale_fragments] unless actual.tally == expected.tally

        %i[ready current]
      end

      def self.words(text)
        text.gsub(/[^[:alnum:]]/, '')
      end
      private_class_method :words
    end
  end
end
