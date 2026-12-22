# frozen_string_literal: true

# Read only attachment metadata. A blob row cannot prove that the file still exists.
# Entry point: with_metadata, check
module Embeddings
  module Preflight
    module Files
      module_function

      # has_one_attached can have two links to different blobs in damaged data.
      # Project only the fields needed for comparison, never the name or key.
      def with_metadata(scope, type)
        attachment = ActiveStorage::Attachment.where(record_type: type.model_name, name: "#{type.model.model_name.singular}_file")
                                              .where(ActiveStorage::Attachment.arel_table[:record_id].eq(type.model.arel_table[:id]))
                                              .left_joins(:blob)
                                              .select('jsonb_agg(jsonb_build_array(active_storage_blobs.id, active_storage_blobs.content_type, active_storage_blobs.checksum))')
        scope.select("(#{attachment.to_sql}) AS file_links")
      end

      def check(owner, link, findings, cuts)
        return %i[unknown missing_file] unless owner.file_links&.one?

        id, mime, checksum = owner.file_links.first
        return %i[unknown missing_file] unless id

        link[:blob_id] = id
        findings[:file_storage_unverified] += 1
        raw = owner.plain_text_version
        return %i[unknown file_text_unverified] if mime.blank?

        status = ExtractPlainTextProcessingService.text_status(raw, mime)
        return empty_file(owner, findings, :unsupported) if status == 'unsupported'
        return %i[repair unavailable] if status == 'unavailable'
        return %i[unknown file_text_unverified] if status == 'empty' && owner.plain_text_word_count&.positive?

        # A plain-text file preserves bytes, including whitespace. There is
        # no local extraction-to-blob digest for PDF, DOCX or RTF.
        extractor = ExtractPlainTextProcessingService::SUPPORTED_CONTENT_TYPES[mime]
        if extractor == :extract_text_from_text_file
          return %i[unknown file_text_unverified] unless checksum == ActiveStorage.checksum_implementation.base64digest(raw)
        elsif status != 'empty'
          return %i[unknown file_text_unverified]
        end
        return empty_file(owner, findings, :empty_file) if status == 'empty'
        return %i[excluded not_released] unless owner.opted_in

        FragmentCheck.call(owner:, cuts:)
      end

      def empty_file(owner, findings, reason)
        return [:empty, reason] if owner.fragments.empty?

        findings[reason] += 1
        %i[repair stale_fragments]
      end
    end
  end
end
