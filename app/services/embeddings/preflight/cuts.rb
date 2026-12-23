# frozen_string_literal: true

# What cutting a text into fragments yields, kept by the checksum of the text.
# Entry point: of, compare
module Embeddings
  module Preflight
    # The expensive part of judging an owner, and always the same for the same
    # text. Whoever looks at one stock several times hands the same object to
    # each look. It never stands in for a look at the rows, and it keeps
    # checksums, no text.
    class Cuts
      Cut = Data.define(:size, :checksum, :problem)

      # The same for the same parts in any order, repeated ones included.
      def self.checksum(parts)
        Digest::SHA256.digest(parts.map { |part| Digest::SHA256.digest(part) }.sort.join)
      end

      def initialize
        @known = {}
        @comparisons = {}
      end

      def of(text)
        @known[Digest::SHA256.digest(text)] ||= cut(text)
      end

      # A separate request for each fragment still has to see edits, moves,
      # inserts and deletions among its siblings. Compare the PostgreSQL row
      # versions in the current snapshot, including writes that leave timestamps
      # and version_token alone. Keep only the verdict and digests for this pass.
      def compare(owner, expected)
        parts = owner.fragments
        return yield if parts.loaded? || expected.size < 2

        revision = parts.pick(Arel.sql("sha256(convert_to(string_agg(ROW(id, xmin, ctid)::text, ',' ORDER BY id), 'UTF8'))"))
        key = [owner.organisation_id, owner.class.name, owner.id, expected, revision]
        @comparisons[key] ||= yield
      end

      private

      def cut(text)
        splitter = TextProcessingService.new(text)
        parts = splitter.split_text_into_fragments
        Cut.new(parts.size, self.class.checksum(parts), problem(parts, splitter.clean_text))
      end

      # The splitter drops marks outside a sentence ("...", "?!") and whatever
      # follows the last mark. Compare letters and digits so a tail of words
      # cannot disappear unnoticed, while a closing quote or bracket does not count.
      def problem(parts, text)
        return :empty_fragment if parts.any?(&:blank?)

        :splitter_loss unless words(parts.join) == words(text)
      end

      def words(text)
        text.gsub(/[^[:alnum:]]/, '')
      end
    end
  end
end
