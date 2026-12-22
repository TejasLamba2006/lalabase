# frozen_string_literal: true

module Lalabase
  module PluginApi
    # The core binds a reader to one request. A caller can narrow its selection
    # with values, but only the original records ever become tenants.
    class Reader
      def initialize(user:, organisations:)
        @user_id = user.id
        viewer = fresh_user
        @by_ref = organisations.to_h do |organisation|
          ref = ActsAsTenant.with_tenant(organisation) { reference(viewer, organisation) }
          [ref, organisation]
        end
      end

      def project_summaries(organisations: @by_ref.keys)
        raise OutOfContext, 'Expected a list of organisation references from this reader' unless in_context?(organisations)

        selected = organisations.to_set
        viewer = fresh_user
        @by_ref.filter_map do |ref, organisation|
          next unless selected.include?(ref)

          projects = ActsAsTenant.with_tenant(organisation) { visible_projects(viewer, organisation) }
          OrganisationProjects.new(organisation: ref, projects: projects)
        end.freeze
      end

      private

      def in_context?(organisations)
        (organisations in Array) && organisations.all? { |ref| (ref in OrganisationRef) && @by_ref.key?(ref) }
      end

      # User caches roles and active memberships per organisation. Binding the
      # reader and every read load a fresh instance, and each tenant checks the
      # membership on it before reading anything.
      def fresh_user
        User.find_by(id: @user_id)
      end

      def member!(user, organisation)
        return if AccessCheck::ProjectAccessService.active_member?(user, organisation)

        raise ArgumentError, 'An active membership is required for every organisation'
      end

      def reference(user, organisation)
        member!(user, organisation)
        colour = user.org_colors.effective_color(organisation)
        OrganisationRef.new(id: organisation.id, name: organisation.name,
                            accent_color: User::OrgColorSettings.hex_to_rgb_channels(colour))
      end

      def visible_projects(user, organisation)
        member!(user, organisation)
        scope = ProjectPolicy::Scope.new(user, organisation.projects.active.ordinary).resolve
        rows = scope.reorder(:created_at, :id).pluck(:id, :name, :created_at)
        counts = ticket_counts(user, organisation, rows.map(&:first))
        rows.map do |id, name, created_at|
          ProjectSummary.new(id: id, name: name, organisation_id: organisation.id,
                             created_on: created_at.in_time_zone.to_date, tickets: counts[id])
        end
      end

      def ticket_counts(user, organisation, ids)
        return {} if ids.empty?

        readable = ids & TicketPolicy::Scope.new(user, Ticket.all).readable_project_ids
        work = Tickets::OpenWork.new(user: user, organisation: organisation, project_ids: readable)
        counts = work.counts_by_project
        readable.index_with do |id|
          open, parked, done = %w[open parked done].map { |state| counts.fetch([id, state], 0) }
          TicketCounts.new(readable: open + parked + done, open: open, parked: parked, done: done)
        end
      end
    end
  end
end
