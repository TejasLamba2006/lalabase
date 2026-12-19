# frozen_string_literal: true

# Keeps the selected embedding destination and its snapshot together.
# Only a key rotation on the same own endpoint may refresh that snapshot.
# A missing system reference is never repaired here.
module Embeddings
  class EnsureSpace
    def self.call(organisation:, staged: false)
      organisation.with_lock do
        raise Lalabase::Llm::AiDisabledError unless organisation.ai_enabled?

        next if staged && !Lalabase::Llm::Factory.embedding_switch_pending?(organisation)

        ActsAsTenant.with_tenant(organisation) do
          triple = Lalabase::Llm::Factory.embedding_space_for(organisation, space: :configured)
          credentials = Lalabase::Llm::Factory.embedding_credentials_for(organisation)
          space = EmbeddingSpace.find_or_initialize_by(organisation_id: organisation.id, **triple)
          if space.new_record?
            space.update!(credentials)
          elsif credentials[:access_token].present? && space.access_token != credentials[:access_token]
            space.update!(access_token: credentials[:access_token])
          end
          space
        end
      end
    end
  end
end
