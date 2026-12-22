# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Plugin ticket counts', :ci_guard do
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }

  def add_project(options, statuses)
    item = create(:project, organisation: organisation)
    if options
      values = options.map do |value, functions|
        { 'value' => value, 'labels' => { 'de' => value }, 'system_functions' => functions }
      end
      create(:ticket_attribute_definition, project: item, name: 'status', field_type: 'select', system: true,
                                           options: { 'allowed_values' => values })
    end
    statuses.each do |status|
      create(:ticket, project: item, content: 'Example ticket', custom_attributes: status ? { 'status' => status } : {})
    end
    item
  end

  def summaries
    reader = Lalabase::PluginApi::Reader.new(user: user, organisations: [organisation])
    reader.project_summaries.sole.projects.to_h { |item| [item.id, item.tickets] }
  end

  def expect_counts(counts, readable:, open:, parked:, done:)
    expect(counts.to_h).to eq(readable: readable, open: open, parked: parked, done: done)
    expect(counts.readable).to eq(counts.open + counts.parked + counts.done)
  end

  it 'counts missing and ordinary statuses as open, backlog as parked and completed or closed as done' do
    ActsAsTenant.with_tenant(organisation) do
      first, second, unconfigured = Prosopite.pause do
        options = { 'Later' => ['is_backlog'], 'Closed' => ['is_closed'], 'Done' => ['is_completed'], 'Review' => [] }
        items = [add_project(options, [nil, 'Review', 'Later', 'Done', 'Closed']),
                 add_project({ 'Closed' => ['is_in_progress'] }, ['Closed']),
                 add_project(nil, ['Done', nil])]
        make_token_owner_a_member(user, organisation, projects: items)
        items
      end

      counts = summaries
      expect_counts(counts.fetch(first.id), readable: 5, open: 2, parked: 1, done: 2)
      expect_counts(counts.fetch(second.id), readable: 1, open: 1, parked: 0, done: 0)
      expect_counts(counts.fetch(unconfigured.id), readable: 2, open: 2, parked: 0, done: 0)

      readable = TicketPolicy::Scope.new(user, Ticket.all).resolve.group(:project_id).count
      open = Tickets::OpenWork.new(user: user, organisation: organisation).open.group(:project_id).count
      expect(counts.transform_values(&:readable)).to eq(readable)
      expect(counts.transform_values(&:open)).to eq(open)
    end
  end

  it 'uses one status definition even if an open status is being changed to closed' do
    item = Prosopite.pause do
      ActsAsTenant.with_tenant(organisation) do
        project = add_project({ 'Review' => [] }, ['Review'])
        make_token_owner_a_member(user, organisation, projects: [project])
        project
      end
    end
    before_change = { item.id => { 'review' => [] } }
    after_change = { item.id => { 'review' => ['is_closed'] } }
    allow(TicketAttributeDefinition).to receive(:status_functions_by_project).with([item.id]).and_return(before_change, after_change)

    expect_counts(summaries.fetch(item.id), readable: 1, open: 1, parked: 0, done: 0)
    expect(TicketAttributeDefinition).to have_received(:status_functions_by_project).once
  end

  it 'counts a status with both functions once as done, even across case variants' do
    item = Prosopite.pause do
      ActsAsTenant.with_tenant(organisation) do
        project = add_project({ 'Later' => ['is_backlog'], 'later' => ['is_closed'] }, %w[Later later])
        make_token_owner_a_member(user, organisation, projects: [project])
        project
      end
    end
    expect_counts(summaries.fetch(item.id), readable: 2, open: 0, parked: 0, done: 2)
  end
end
