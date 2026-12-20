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
