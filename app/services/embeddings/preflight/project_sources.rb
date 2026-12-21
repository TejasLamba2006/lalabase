# frozen_string_literal: true

# Check the local project text and recorded index state without opening a repository.
# Entry point: check
module Embeddings
  module Preflight
    class ProjectSources
      MANUAL_NOOP = { trigger: 'manual', incremental: true, files_count: 0, symbols_added: 0, symbols_removed: 0 }.freeze
      INDEX_FIELDS = %w[last_indexed_commit status layer_1_status layer_1_files_done layer_1_files_total]
                     .map { |field| "project_indexes.#{field}" }.freeze

      def initialize(organisation:, findings:)
        @organisation = organisation
        @findings = findings
        @unverified_repositories = Set.new
      end

      def relation(model)
        scope = model.where(organisation_id: @organisation.id).select("#{model.table_name}.*", 'projects.id AS local_project_id')
        return scope.left_joins(:project) unless model == CodeSymbol

        check_counts if @organisation.code_indexing?
        scope.left_joins(project_repository: %i[project project_index]).select('project_indexes.last_indexed_commit')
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
        repository_counts.find_each(batch_size: Sources::BATCH_SIZE) do |repo|
          @findings[:symbol_count_mismatch] += 1 if count_mismatch?(repo)
          next if complete_index?(repo)

          # With no surviving symbols the per-input check never runs.
          @findings[:revision_unverified] += 1 if repo.local_symbols.zero?
          @unverified_repositories << repo.id
        end

        indexes = ProjectIndex.where(organisation_id: @organisation.id).joins(project_repository: :project)
        visions = ProjectLayer4Vision.where(organisation_id: @organisation.id).select(:project_id)
        missing = indexes.where(layer_4_status: 'ready').where.not(project_repositories: { project_id: visions })
                         .distinct.count('project_repositories.project_id')
        @findings[:vision_missing] = missing if missing.positive?
      end

      # A manual no-op advances the revision without replacing any symbols.
      # Use the latest success to anchor the revision and the latest run that
      # could change the inventory for the counts, even across several no-ops.
      def repository_counts
        runs = ProjectIndexRun.where(organisation_id: @organisation.id, status: 'ready')
                              .where('project_index_runs.project_repository_id = project_repositories.id').recent.limit(1)
        latest = runs.select(:id, :commit_sha)
        inventory = runs.where.not(MANUAL_NOOP).select(:id, :commit_sha, :files_count, :symbols_added, :incremental)
        local = CodeSymbol.where(organisation_id: @organisation.id)
                          .where('code_symbols.project_repository_id = project_repositories.id').select('COUNT(*)')
        ProjectRepository.where(organisation_id: @organisation.id).joins(:project).left_joins(:project_index)
                         .joins("LEFT JOIN LATERAL (#{latest.to_sql}) latest ON TRUE")
                         .joins("LEFT JOIN LATERAL (#{inventory.to_sql}) inventory ON TRUE")
                         .select(:id, *INDEX_FIELDS, "(#{local.to_sql}) AS local_symbols",
                                 'latest.id IS DISTINCT FROM inventory.id AS manual_noop',
                                 'latest.commit_sha AS run_revision', 'inventory.commit_sha AS source_revision',
                                 'inventory.files_count', 'inventory.symbols_added', 'inventory.incremental')
      end

      # A full run records an exact total. A delta only counts newly written symbols.
      def count_mismatch?(repo)
        return false unless repo.run_revision && repo.run_revision == repo.last_indexed_commit && repo.symbols_added

        repo.local_symbols < repo.symbols_added || (!repo.incremental && repo.local_symbols > repo.symbols_added)
      end

      def complete_index?(repo)
        return false unless repo.status == 'ready' && repo.layer_1_status == 'ready'
        return false unless RepoReindexJob::COMMIT_SHA_PATTERN.match?(repo.last_indexed_commit)

        current = repo.run_revision == repo.last_indexed_commit
        return false if repo.manual_noop && !(current && RepoReindexJob::COMMIT_SHA_PATTERN.match?(repo.source_revision))
        return true if repo.layer_1_files_done == repo.layer_1_files_total

        # The walker counts oversized files before skipping them. Only a
        # corroborating full run can explain a short progress counter.
        current && !repo.incremental && repo.layer_1_files_done.between?(0, repo.layer_1_files_total) &&
          repo.files_count == repo.layer_1_files_total && repo.symbols_added == repo.local_symbols
      end

      def symbol(row, link)
        link.merge!(repository_id: row.project_repository_id, revision: row.last_indexed_commit)
        return [link, :repair, :missing_signature] if row.signature.blank?
        return [link, :unknown, :revision_unverified] if @unverified_repositories.include?(row.project_repository_id)

        [link, :ready, :current]
      end
    end
  end
end
