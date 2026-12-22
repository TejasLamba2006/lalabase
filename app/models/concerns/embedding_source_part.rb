# frozen_string_literal: true

# The formatted text and the file of a source stand in tables of their own.
# Attached to ActionText::RichText and ActiveStorage::Attachment in
# config/initializers/embedding_source_parts.rb, so a change there is answered
# like one of the record itself (EmbeddingSource). Without somebody who takes
# part, none of this runs a statement.
module EmbeddingSourcePart
  extend ActiveSupport::Concern

  included do
    before_save :revise_embedding_source, prepend: true
    before_destroy :revise_embedding_source, prepend: true
  end

  # The columns that say which text or file belongs to which record.
  CONTENT = %w[body blob_id record_type record_id].freeze

  def update_columns(attributes)
    session = Embeddings::SourceChanges.current
    return super unless session && persisted? && CONTENT.intersect?(attributes.keys.map(&:to_s))

    self.class.transaction do
      revise_embedding_source
      super
    end
  end

  def delete
    session = Embeddings::SourceChanges.current
    return super unless session && persisted?

    self.class.transaction do
      revise_embedding_source
      super
    end
  end

  private

  def revise_embedding_source
    Embeddings::SourceChanges.current&.revise_part(record_type, record_id, renewed: is_a?(ActionText::RichText))
  end
end
