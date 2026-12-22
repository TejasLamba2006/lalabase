# frozen_string_literal: true

# See EmbeddingSourcePart. to_prepare: both classes and the concern are reloaded.
Rails.application.config.to_prepare do
  [ActionText::RichText, ActiveStorage::Attachment].each { |part| part.include(EmbeddingSourcePart) }
end
