# frozen_string_literal: true

# The one owner of "open tickets a person may read" in one organisation, and of "open tickets
# assigned to them". The cockpit above the organisations, the overview widget "my open tickets"
# and the key figures of the overview ask here; until 2026-12-07 each wrote the scope out by
# hand, and two said in a comment that they mirrored the third.
#
# OPEN is active work: a ticket whose status is neither done (is_completed, is_closed) nor parked
# (is_backlog). A ticket without a status, or in a project without such a value, is open.
# Judged by each ticket's OWN project (TicketAttributeDefinition.status_values_by_project_with_functions):
# the same status name may mean done in one project and open in another. Until 2026-12-07 the
# three readers pooled the values of every project, and "erledigt" done in project A hid the
# open "erledigt" tickets of project B.
#
# READABLE is TicketPolicy::Scope in the given projects. The project set is the caller's: the
# overview reads the active projects of ProjectPolicy::Scope (the default), the cockpit hands in
# the set it resolved for its unread count (Notification.source_projects_for), so it costs no
# second resolution. An empty set reads nothing, never the whole organisation.
#
# open and assigned are relations without order or limit: each caller layers its own on top.
# counts_by_project returns numbers per project and group (open, parked, done).
#
# Entry point: open, assigned, counts_by_project, inactive_status_options
module Tickets
  class OpenWork
    INACTIVE_SYSTEM_FUNCTIONS = (TicketAttributeDefinition::CLOSED_SYSTEM_FUNCTIONS +
                                 TicketAttributeDefinition::BACKLOG_SYSTEM_FUNCTIONS).freeze

    def initialize(user:, organisation:, project_ids: nil)
      @user = user
      @organisation = organisation
      @project_ids = project_ids
    end

    # Open tickets the user may read in the projects.
    def open
      @open ||= if project_ids.empty?
                  Ticket.none
                else
                  inactive = TicketAttributeDefinition.status_values_by_project_with_functions(project_ids, INACTIVE_SYSTEM_FUNCTIONS)
                  readable.and(status_scope(inactive) { |tickets, values| tickets.excluding_status_values(values) })
                end
    end

    # Count the three groups in one statement, from one read of the status
    # definitions, so a concurrent status change cannot count a ticket twice.
    # Case variants can combine closed and backlog on the same value: the CASE
    # asks for done first, so closed takes precedence.
    def counts_by_project
      return {} if project_ids.empty?

      statuses = TicketAttributeDefinition.status_functions_by_project(project_ids)
      group = Arel::Nodes::Case.new
                               .when(status_condition(statuses, TicketAttributeDefinition::CLOSED_SYSTEM_FUNCTIONS)).then('done')
                               .when(status_condition(statuses, TicketAttributeDefinition::BACKLOG_SYSTEM_FUNCTIONS)).then('parked')
                               .else('open')
      readable.group(:project_id, :work_state)
              .pluck(:project_id, group.as('work_state'), Ticket.arel_table[:id].count)
              .to_h { |id, state, count| [[id, state], count] }
    end

    # Open tickets the user may read and is assigned to.
    def assigned
      open.assigned_to(user)
    end

    # The ticket list's filter matches exact strings. Include configured spellings and any
    # older spellings still stored on readable tickets after a case-only option rename.
    def inactive_status_options
      options = TicketAttributeDefinition.status_options_by_project_with_functions(project_ids, INACTIVE_SYSTEM_FUNCTIONS)
      return options unless options.values.any?(&:present?)

      inactive = options.transform_values { |values| values.map(&:downcase).uniq }
      matching = with_statuses(inactive)
      readable.and(matching).distinct.pluck(:project_id, Arel.sql("custom_attributes->>'status'")).each do |id, value|
        options.fetch(id) << value
      end
      options.transform_values(&:uniq)
    end

    def project_ids
      @project_ids ||= ProjectPolicy::Scope.new(user, organisation.projects.active).resolve.pluck(:id)
    end

    private

    attr_reader :user, :organisation

    def readable
      @readable ||= TicketPolicy::Scope.new(user, Ticket.where(project_id: project_ids)).resolve
    end

    # The condition for tickets whose status carries one of the functions in their own project.
    def status_condition(statuses, functions)
      values = statuses.transform_values { |by_value| by_value.filter_map { |value, fns| value if fns.intersect?(functions) } }
      with_statuses(values).where_clause.ast
    end

    def with_statuses(by_project)
      status_scope(by_project) { |tickets, values| tickets.with_status_values(values) }
    end

    # Projects with the same inactive values share a single SQL condition.
    def status_scope(inactive)
      project_ids.group_by { |id| inactive.fetch(id, []).sort }
                 .map { |values, ids| yield Ticket.where(project_id: ids), values }
                 .reduce(:or)
    end
  end
end
