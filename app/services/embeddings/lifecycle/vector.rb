# frozen_string_literal: true

# One stored vector of one input in one generation.
# Entry point: of
module Embeddings
  class Lifecycle
    class Vector < ApplicationRecord
      self.table_name = 'embedding_vectors'
      acts_as_tenant :organisation

      # Everything a generation holds. There is no way to ask for less than the
      # organisation and the generation: the same input may stand in several.
      def self.of(organisation_id:, generation_id:)
        where(organisation_id:, generation_id:)
      end
    end
  end
end
