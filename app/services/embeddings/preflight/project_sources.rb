# frozen_string_literal: true

# Check the local project text and recorded index state without opening a repository.
# Entry point: check
module Embeddings
  module Preflight
    class ProjectSources
      def initialize(organisation:, findings:)
        @organisation = organisation
        @findings = findings
      end

      def relation(model)
        scope = model.where(organisation_id: @organisation.id).select("#{model.table_name}.*", 'projects.id AS local_project_id')
        return scope.left_joins(:project) unless model == CodeSymbol

        check_counts if @organisation.code_indexing?
        scope.left_joins(project_repository: %i[project project_index])
             .select('project_indexes.last_indexed_commit, project_indexes.status, project_indexes.layer_1_status',
                     'project_indexes.layer_1_files_done, project_indexes.layer_1_files_total')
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

      # Start at the index to catch a complete loss of both symbols and
      # vectors. Only a full run at this revision records a total. A newer
      # incremental run invalidates the comparison, even at the same SHA.
      def check_counts
        last_run = ProjectIndexRun.where(organisation_id: @organisation.id)
                                  .where('project_index_runs.project_repository_id = project_indexes.project_repository_id')
                                  .recent.limit(1)
                                  .select(<<~SQL.squish)
                                    CASE WHEN status = 'ready' AND NOT incremental AND commit_sha = project_indexes.last_indexed_commit
                                         THEN symbols_added END
                                  SQL
        local = CodeSymbol.where(organisation_id: @organisation.id)
                          .where('code_symbols.project_repository_id = project_indexes.project_repository_id').select('COUNT(*)')
        count = ProjectIndex.where(organisation_id: @organisation.id).joins(project_repository: :project)
                            .where("(#{last_run.to_sql}) <> (#{local.to_sql})").count
        @findings[:symbol_count_mismatch] = count if count.positive?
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
