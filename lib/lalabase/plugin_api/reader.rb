# frozen_string_literal: true

module Lalabase
  module PluginApi
    # The core binds a reader to one request. A caller can narrow its selection
    # with values, but only the original records ever become tenants.
    class Reader
      def initialize(user:, organisations:)
        @user_id = user.id
        @by_ref = organisations.to_h do |organisation|
          ref = ActsAsTenant.with_tenant(organisation) { reference(organisation) }
          [ref, organisation]
        end
      end

      def project_summaries(organisations: @by_ref.keys)
        raise OutOfContext, 'Expected a list of organisation references from this reader' unless in_context?(organisations)

        selected = organisations.to_set
        @by_ref.filter_map do |ref, organisation|
          next unless selected.include?(ref)

          projects = ActsAsTenant.with_tenant(organisation) { visible_projects(organisation) }
          OrganisationProjects.new(organisation: ref, projects: projects)
        end.freeze
      end

      private

      def in_context?(organisations)
        organisations.is_a?(Array) && organisations.all? { |ref| ref.instance_of?(OrganisationRef) && @by_ref.key?(ref) }
      end

      # User caches roles and active memberships. Check a fresh instance both
      # when binding the reader and before reading anything for a tenant.
      def member!(organisation)
        user = User.find(@user_id)
        return user if AccessCheck::ProjectAccessService.active_member?(user, organisation)

        raise ArgumentError, 'An active membership is required for every organisation'
      end

      def reference(organisation)
        colour = member!(organisation).org_colors.effective_color(organisation)
        OrganisationRef.new(id: organisation.id, name: organisation.name,
                            accent_color: User::OrgColorSettings.hex_to_rgb_channels(colour))
      end

      def visible_projects(organisation)
        user = member!(organisation)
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

        scope = TicketPolicy::Scope.new(user, Ticket.all)
        readable = ids & scope.readable_project_ids { ids }
        work = Tickets::OpenWork.new(user: user, organisation: organisation, project_ids: readable)
        counts = work.counts_by_project
        readable.index_with do |id|
          open = counts.fetch([id, 'open'], 0)
          parked = counts.fetch([id, 'parked'], 0)
          done = counts.fetch([id, 'done'], 0)
          TicketCounts.new(readable: open + parked + done, open: open, parked: parked, done: done)
        end
      end
    end
  end
end
