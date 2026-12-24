# frozen_string_literal: true

# Start from owners so gaps remain visible after deletion of the last fragment.
# Entry point: each
module Embeddings
  module Preflight
    class Owners
      MeetingIdentity = Data.define(:id, :project_id)

      def initialize(organisation:, findings:, cuts:, only: nil)
        @organisation = organisation
        @findings = findings
        @cuts = cuts
        @only = only
      end

      def each
        unless @only
          check_document_heads
          check_page_counts
        end
        ContentTypes.entries.each do |type|
          next if @only && !@only.key?(type.model_name)

          relation(type).find_each(batch_size: Sources::BATCH_SIZE) do |owner|
            link = assignment(owner)
            yield owner, link, *check(owner, link)
          end
        end
      end

      private

      def valid_head
        DocumentVersion.where(organisation_id: @organisation.id)
                       .where('document_versions.id = documents.current_version_id AND document_versions.document_id = documents.id')
                       .arel.exists
      end

      def check_document_heads
        missing = Document.where(organisation_id: @organisation.id).where.not(valid_head).count
        @findings[:document_head_missing] = missing if missing.positive?
      end

      # Each successful sync counts every page, even if HEAD capture failed.
      # Never substitute an older run or treat two absent revisions as equal.
      def check_page_counts
        latest = DocumentationSyncRun.where(organisation_id: @organisation.id, status: 'ready')
                                     .where('documentation_sync_runs.documentation_set_id = documentation_sets.id')
                                     .recent.limit(1).select(:commit_sha, :pages_synced)
        active = DocumentationPage.present_pages.where(organisation_id: @organisation.id)
                                  .where('documentation_pages.documentation_set_id = documentation_sets.id').select('COUNT(*)')
        discrepancies = DocumentationSet.where(organisation_id: @organisation.id)
                                        .joins("JOIN LATERAL (#{latest.to_sql}) synced ON TRUE")
                                        .where('synced.pages_synced <> (?)', active)
                                        .select(:id, :last_synced_commit, 'synced.commit_sha AS run_revision')
        discrepancies.find_each(batch_size: Sources::BATCH_SIZE) do |set|
          same_revision = set.run_revision.present? && set.run_revision == set.last_synced_commit
          @findings[same_revision ? :page_count_mismatch : :page_count_unverified] += 1
        end
      end

      # Left joins retain owners missing a required parent. Associations apply
      # the active tenant to every hop. Keep the registry's opt-in in the
      # projection so a rejected record can still be counted and explained.
      def relation(type)
        scope = type.model.where(organisation_id: @organisation.id)
        # One owner may be checked again for each of its fragments. Let
        # FragmentCheck decide when all its parts need to be loaded again.
        scope = scope.preload(:fragments) unless @only&.one? && @only.fetch(type.model_name).one?
        scope = scope.where(id: @only.fetch(type.model_name)) if @only
        scope = scope.select("#{type.table}.*", 'projects.id AS local_project_id', "(#{type.opt_in}) AS opted_in")
        case type.key
        when :notes then scope.left_joins(:project).preload(:rich_text_content)
        when :meetings then scope.left_joins(:project)
        when :meeting_analyses then scope.left_joins(meeting: :project)
        when :documentation_pages
          scope.left_joins(documentation_set: %i[project project_repository])
               .select('project_repositories.project_id AS repository_project_id')
        when :document_versions
          Files.with_metadata(scope.left_joins(document: :project).select('documents.current_version_id', valid_head.as('valid_head')), type)
        when :tickets then tickets(scope.left_joins(:project).preload(:rich_text_content))
        when :posts then tickets(scope.left_joins(ticket: :project).preload(:rich_text_content))
        when :ticket_documents then tickets(Files.with_metadata(scope.left_joins(ticket: :project), type))
        when :post_documents
          tickets(Files.with_metadata(scope.left_joins(post: { ticket: :project }).select('posts.is_private, posts.ticket_id'), type))
        else raise ArgumentError
        end
      end

      # Subtasks may be nested. A valid chain must reach a root inside the
      # same tenant and project. UNION also terminates a corrupt cycle.
      def tickets(scope)
        scope.select(<<~SQL.squish)
          (WITH RECURSIVE ancestors AS (
             SELECT tickets.id, tickets.parent_id
             UNION
             SELECT parent.id, parent.parent_id
               FROM ancestors JOIN tickets parent ON parent.id = ancestors.parent_id
              WHERE parent.organisation_id = tickets.organisation_id
                AND parent.project_id = tickets.project_id
           ) SELECT EXISTS (SELECT 1 FROM ancestors WHERE parent_id IS NULL)) AS valid_lineage
        SQL
      end

      def assignment(owner)
        link = { project_id: owner.local_project_id }
        case owner
        when DocumentVersion then link[:document_id] = owner.document_id
        when DocumentationPage then link[:documentation_set_id] = owner.documentation_set_id
        when MeetingAnalysis then link[:meeting_id] = owner.meeting_id
        when PostDocument then link.merge!(post_id: owner.post_id, ticket_id: owner.ticket_id)
        when Post, TicketDocument then link[:ticket_id] = owner.ticket_id
        when Ticket then link[:parent_id] = owner.parent_id
        end
        link
      end

      def check(owner, link)
        return %i[excluded removed] if owner.is_a?(DocumentationPage) && owner.removed?
        return %i[excluded not_released] if owner.is_a?(MeetingAnalysis) && !owner.opted_in
        return %i[excluded opted_out] if owner.has_attribute?(:create_embeddings) && !owner.create_embeddings

        if owner.is_a?(PostDocument)
          return %i[unknown invalid_parent] if owner.is_private.nil?
          return %i[excluded private_post_file] if owner.is_private
        end
        return %i[unknown invalid_parent] unless valid_parent?(owner)
        return %i[excluded old_version] if owner.is_a?(DocumentVersion) && owner.current_version_id != owner.id
        return Files.check(owner, link, @findings, @cuts) if owner.has_attribute?(:file_links)
        return %i[excluded not_released] unless owner.opted_in

        text_problem(owner) || FragmentCheck.call(owner:, cuts: @cuts)
      end

      def valid_parent?(owner)
        return false unless owner.local_project_id
        return owner.valid_lineage if owner.has_attribute?(:valid_lineage)
        return owner.local_project_id == owner.repository_project_id if owner.is_a?(DocumentationPage)
        return owner.valid_head if owner.is_a?(DocumentVersion)

        true
      end

      def analysis_problem(owner)
        context = owner.source_context
        return if context.nil?

        sources = context['provenance'] if context.is_a?(Hash)
        return %i[unknown analysis_sources_unverified] unless sources.is_a?(Array) && sources.any? && sources.all?(Hash)

        meeting = MeetingIdentity.new(owner.meeting_id, owner.local_project_id)
        %i[excluded not_released] unless Assistant::AnalysisSources.publishable?(context:, meeting:)
      end

      def markdown_problem(page)
        return %i[unknown missing_markdown] if page.markdown_body.nil?

        %i[unknown markdown_unverified] unless Documentation::GitBlob.sha(page.markdown_body) == page.git_blob_sha
      end

      def text_problem(owner)
        case owner
        when DocumentationPage
          return markdown_problem(owner)
        when MeetingAnalysis
          return analysis_problem(owner)
        when Note, Post, Ticket
          body = owner.rich_text_content&.body
          # Action Text resolves signed references one by one, potentially
          # outside this organisation. A plain-text mirror alone cannot attest them.
          return %i[unknown embedded_reference] if body && body.fragment.find_all(ActionText::Attachment.tag_name).any?
          return if owner.is_a?(Ticket)
          return %i[unknown missing_rich_text] if body.nil?

          current = body.to_plain_text
        when Meeting
          current = [owner.notes, owner.transcript].compact_blank.join("\n\n").presence
        else
          return
        end
        %i[repair stale_plain_text] unless current == owner.plain_text_version
      end
    end
  end
end
