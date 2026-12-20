# frozen_string_literal: true

# Check the local project text and recorded index state without opening a repository.
# Entry point: check
module Embeddings
  module Preflight
    class ProjectSources
      INDEX_FIELDS = %w[last_indexed_commit status layer_1_status layer_1_files_done layer_1_files_total]
                     .map { |field| "project_indexes.#{field}" }.freeze

      def initialize(organisation:, findings:)
        @organisation = organisation
        @findings = findings
      end

      def relation(model)
        scope = model.where(organisation_id: @organisation.id).select("#{model.table_name}.*", 'projects.id AS local_project_id')
        return scope.left_joins(:project) unless model == CodeSymbol

        check_counts if @organisation.code_indexing?
        scope.left_joins(project_repository: %i[project project_index]).select(*INDEX_FIELDS)
      end

      def check(row, text)
        link = { project_id: row.local_project_id }
        return [link, :excluded, :code_disabled] unless @organisation.code_indexing?
        return [link, :unknown, :invalid_parent] unless row.local_project_id
        return symbol(row, link) if row.is_a?(CodeSymbol)

        @findings[:edited_project_text] += 1 if !row.auto_generated? || row.edited_by_user_id
        return [link, :repair, :missing_project_text] if text.blank?

        [link, :ready, :current]
      end

      private

      # Start at the index to catch a complete loss of both sources and
      # vectors. Repositories in one project share a single vision.
      def check_counts
        # With no surviving symbols the normal per-input check never
        # runs. Do not equate an absent baseline with an empty repository.
        ProjectRepository.where(organisation_id: @organisation.id).joins(:project).left_joins(:project_index)
                         .where.missing(:code_symbols).select(:id, *INDEX_FIELDS).find_each(batch_size: Sources::BATCH_SIZE) do |repo|
          @findings[:revision_unverified] += 1 unless complete_index?(repo)
        end

        indexes = ProjectIndex.where(organisation_id: @organisation.id).joins(project_repository: :project)
        visions = ProjectLayer4Vision.where(organisation_id: @organisation.id).select(:project_id)
        missing = indexes.where(layer_4_status: 'ready').where.not(project_repositories: { project_id: visions })
                         .distinct.count('project_repositories.project_id')
        @findings[:vision_missing] = missing if missing.positive?

        count = inconsistent_symbol_counts(indexes)
        @findings[:symbol_count_mismatch] = count if count.positive?
      end

      # A full run records the total. An incremental run only counts new
      # symbols written after the purge, so it establishes a lower bound.
      # Ignore manual no-op runs, which leave the symbol set untouched.
      def inconsistent_symbol_counts(indexes)
        last_run = ProjectIndexRun.where(organisation_id: @organisation.id, status: 'ready')
                                  .where.not(incremental: true, files_count: 0, symbols_added: 0)
                                  .where('project_index_runs.project_repository_id = project_indexes.project_repository_id')
                                  .recent.limit(1).select(:commit_sha, :symbols_added, :incremental)
        local = CodeSymbol.where(organisation_id: @organisation.id)
                          .where('code_symbols.project_repository_id = project_indexes.project_repository_id').select('COUNT(*) AS total')
        indexes.joins("JOIN LATERAL (#{last_run.to_sql}) run ON run.commit_sha = project_indexes.last_indexed_commit")
               .joins("CROSS JOIN LATERAL (#{local.to_sql}) symbols")
               .where('symbols.total < run.symbols_added OR (NOT run.incremental AND symbols.total > run.symbols_added)').count
      end

      def symbol(row, link)
        link.merge!(repository_id: row.project_repository_id, revision: row.last_indexed_commit)
        return [link, :repair, :missing_signature] if row.signature.blank?
        return [link, :unknown, :revision_unverified] unless complete_index?(row)

        [link, :ready, :current]
      end

      # The repository records a baseline, never a per-symbol commit or a
      # proof of what is currently at the remote branch.
      def complete_index?(row)
        row.status == 'ready' && row.layer_1_status == 'ready' &&
          row.layer_1_files_done == row.layer_1_files_total &&
          RepoReindexJob::COMMIT_SHA_PATTERN.match?(row.last_indexed_commit)
      end
    end
  end
end
