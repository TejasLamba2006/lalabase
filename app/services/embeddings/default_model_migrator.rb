# frozen_string_literal: true

module Embeddings
  # Compatibility entry point for the former ada-002 migration. Neither a
  # blank provider nor a recorded model authorises a system destination.
  class DefaultModelMigrator
    Summary = Struct.new(:migrated, :skipped, :results, keyword_init: true)

    def initialize(reindex: true, logger: Rails.logger)
      @logger = logger
      @reindex = reindex
    end

    def call
      @logger.warn("[embeddings:migrate_default_model] No implicit embedding default. No changes made (reindex=#{@reindex}).")
      Summary.new(migrated: 0, skipped: Organisation.count, results: [])
    end
  end
end
