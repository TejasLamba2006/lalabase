# frozen_string_literal: true

# Check the local project text and recorded index state without opening a repository.
# Entry point: relation, check
module Embeddings
  module Preflight
    class ProjectSources
      MANUAL_NOOP = { trigger: 'manual', incremental: true, files_count: 0, symbols_added: 0, symbols_removed: 0 }.freeze
      INDEX_FIELDS = %w[last_indexed_commit status layer_1_status layer_1_files_done layer_1_files_total]
                     .map { |field| "project_indexes.#{field}" }.freeze

      # symbols: the ids asked about, when it is not the whole stock.
      def initialize(organisation:, findings:, symbols: nil)
        @organisation = organisation
        @findings = findings
        @symbols = symbols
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
          problem = count_problem(repo)
          @findings[problem] += 1 if problem
          next if signatures_verifiable?(repo)

          # With no surviving symbols the per-input check never runs.
          if repo.local_symbols.zero?
            @findings[:revision_unverified] += 1
          else
            @unverified_repositories << repo.id
          end
        end

        check_visions unless @symbols
      end

      def check_visions
        indexes = ProjectIndex.where(organisation_id: @organisation.id).joins(project_repository: :project)
        visions = ProjectLayer4Vision.where(organisation_id: @organisation.id).select(:project_id)
        missing = indexes.where(layer_4_status: 'ready').where.not(project_repositories: { project_id: visions })
                         .distinct.count('project_repositories.project_id')
        @findings[:vision_missing] = missing if missing.positive?
      end

      # A manual no-op only advances the revision. A delta replaces symbols
      # on changed paths but leaves the file counters from the full scan.
      # Even a failed full scan can reset those counters before it fails.
      def repository_counts
        runs = ProjectIndexRun.where(organisation_id: @organisation.id)
                              .where('project_index_runs.project_repository_id = project_repositories.id').recent.limit(1)
        successful = runs.where(status: 'ready')
        latest = successful.select(:id, :commit_sha)
        inventory = successful.where.not(MANUAL_NOOP).select(:id, :commit_sha, :files_count, :symbols_added, :symbols_removed, :incremental)
        scan = runs.where(incremental: false).select(:status, :commit_sha, :files_count, :symbols_added)
        local = CodeSymbol.where(organisation_id: @organisation.id)
                          .where('code_symbols.project_repository_id = project_repositories.id').select('COUNT(*)')
        repositories.joins(:project).left_joins(:project_index)
                    .joins("LEFT JOIN LATERAL (#{latest.to_sql}) latest ON TRUE")
                    .joins("LEFT JOIN LATERAL (#{inventory.to_sql}) inventory ON TRUE")
                    .joins("LEFT JOIN LATERAL (#{scan.to_sql}) scan ON TRUE")
                    .select(:id, *INDEX_FIELDS, "(#{local.to_sql}) AS local_symbols",
                            'latest.id IS DISTINCT FROM inventory.id AS manual_noop',
                            'latest.commit_sha AS run_revision', 'inventory.commit_sha AS source_revision',
                            'inventory.files_count', 'inventory.symbols_added', 'inventory.symbols_removed', 'inventory.incremental',
                            'scan.status AS scan_status', 'scan.commit_sha AS scan_revision',
                            'scan.files_count AS scan_files', 'scan.symbols_added AS scan_symbols')
      end

      def repositories
        scope = ProjectRepository.where(organisation_id: @organisation.id)
        return scope unless @symbols

        scope.where(id: CodeSymbol.where(organisation_id: @organisation.id, id: @symbols).select(:project_repository_id))
      end

      # A silent push and a missing history entry can look identical. An
      # earlier discrepancy warrants investigation, never a new exact total.
      # A delta proves only a lower bound: replacing even one file can remove
      # many symbols, and symbols_removed counts deleted files.
      def count_problem(repo)
        return unless repo.symbols_added
        return :symbol_count_unverified unless plausible_counts?(repo)

        conflict = repo.local_symbols < repo.symbols_added || (!repo.incremental && repo.local_symbols > repo.symbols_added)
        return :symbol_count_mismatch if conflict && current_run?(repo)

        :symbol_count_unverified if conflict || repo.incremental
      end

      def current_run?(repo)
        repo.run_revision == repo.last_indexed_commit && RepoReindexJob::COMMIT_SHA_PATTERN.match?(repo.run_revision) &&
          RepoReindexJob::COMMIT_SHA_PATTERN.match?(repo.source_revision)
      end

      def signatures_verifiable?(repo)
        return false unless repo.status == 'ready' && repo.layer_1_status == 'ready'
        return false unless RepoReindexJob::COMMIT_SHA_PATTERN.match?(repo.last_indexed_commit)
        return false if repo.manual_noop && !current_run?(repo)
        return false if repo.symbols_added && !plausible_counts?(repo)
        return false unless repo.layer_1_files_done.between?(0, repo.layer_1_files_total)
        return true if repo.layer_1_files_done == repo.layer_1_files_total

        # The walker counts oversized files before skipping them. Only the
        # last full scan can explain that gap. After a delta its symbol total
        # no longer describes the current set of individually usable inputs.
        current_run?(repo) && corroborated_scan?(repo) && (repo.incremental || repo.scan_symbols == repo.local_symbols)
      end

      def corroborated_scan?(repo)
        repo.scan_status == 'ready' && RepoReindexJob::COMMIT_SHA_PATTERN.match?(repo.scan_revision) &&
          repo.scan_files == repo.layer_1_files_total && !repo.scan_symbols.negative? &&
          (repo.layer_1_files_done.positive? || repo.scan_symbols.zero?)
      end

      def plausible_counts?(repo)
        return false if repo.symbols_added.negative? || repo.files_count.negative?
        return repo.symbols_removed.zero? && (repo.files_count.positive? || repo.symbols_added.zero?) unless repo.incremental

        repo.files_count.between?(1, RepoReindexJob::MAX_INCREMENTAL_FILES - 1) &&
          repo.symbols_removed.between?(0, repo.files_count) &&
          (repo.symbols_removed < repo.files_count || repo.symbols_added.zero?)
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
