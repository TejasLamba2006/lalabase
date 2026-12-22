# frozen_string_literal: true

require 'rails_helper'

# The one owner of "open tickets a person may read" and "open tickets assigned to them". The
# status names are chosen so that a pooled list of done values gives the wrong answer: "Closed"
# means done in project X and is still in progress in project Y. Each ticket is judged by its
# OWN project.
RSpec.describe Tickets::OpenWork, :ci_guard do
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let(:colleague) { create(:user) }
  let(:project_x) { new_project }
  let(:project_y) { new_project }
  let(:project_without_status) { new_project }
  let(:hidden_project) { new_project }

  before do
    ActsAsTenant.current_tenant = organisation
    status_field(project_x, [['Open', ['is_new']], ['Closed', ['is_closed']], ['Later', ['is_backlog']]])
    status_field(project_y, [['Open', ['is_new']], ['Closed', ['is_in_progress']], ['Done', ['is_completed']]])
    status_field(hidden_project, [['Open', ['is_new']]])
    # Setup only: each grant loads its project, which Prosopite reads as a loop.
    Prosopite.pause { make_token_owner_a_member(user, organisation, projects: [project_x, project_y, project_without_status]) }
  end

  after { ActsAsTenant.current_tenant = nil }

  def new_project
    ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) }
  end

  def status_field(project, options_list)
    allowed_values = options_list.map do |value, functions|
      { 'value' => value, 'labels' => { 'de' => value }, 'system_functions' => functions }
    end
    create(:ticket_attribute_definition, project: project, name: 'status', field_type: 'select', system: true,
                                         options: { 'allowed_values' => allowed_values })
  end

  def ticket(project, status, assignee: user)
    attributes = status ? { 'status' => status } : {}
    Prosopite.pause do
      create(:ticket, project: project, custom_attributes: attributes).tap do |created|
        created.ticket_assignments.create!(user: assignee) if assignee
      end
    end
  end

  def work(**options)
    described_class.new(user: user, organisation: organisation, **options)
  end

  describe '#open' do
    it 'judges a status by the ticket’s own project, not by the values of every project' do
      open_x = ticket(project_x, 'Open')
      closed_x = ticket(project_x, 'Closed')
      ticket(project_x, 'Later') # backlog
      closed_y = ticket(project_y, 'Closed') # in progress in project Y
      ticket(project_y, 'Done')

      expect(work.open).to contain_exactly(open_x, closed_y)
      expect(work.open).not_to include(closed_x)
    end

    it 'counts a ticket without a status, and every ticket of a project without a status field, as open' do
      no_status = ticket(project_x, nil)
      unconfigured = ticket(project_without_status, 'Closed')

      expect(work.open).to contain_exactly(no_status, unconfigured)
    end

    it 'reads nothing of a project the person may not open' do
      ticket(hidden_project, 'Open')

      expect(work.open).to be_empty
    end

    it 'reads nothing for an empty project set, never the whole organisation' do
      ticket(project_x, 'Open')

      expect(work(project_ids: []).open).to be_empty
    end

    it 'keeps to the project set it is handed' do
      in_x = ticket(project_x, 'Open')
      ticket(project_y, 'Open')

      expect(work(project_ids: [project_x.id]).open).to contain_exactly(in_x)
    end

    it 'narrows a handed project set by the ticket rights all the same' do
      ticket(hidden_project, 'Open')

      expect(work(project_ids: [hidden_project.id]).open).to be_empty
    end
  end

  describe '#counts_by_project' do
    it 'groups each ticket by its own project’s statuses and agrees with #open' do
      [['Open'], ['Closed'], ['Later'], [nil]].each { |(status)| ticket(project_x, status) }
      ticket(project_y, 'Closed') # in progress in project Y
      ticket(project_y, 'Done')
      ticket(project_without_status, 'Closed')

      counts = work.counts_by_project
      expect(counts).to eq(
        [project_x.id, 'open'] => 2, [project_x.id, 'done'] => 1, [project_x.id, 'parked'] => 1,
        [project_y.id, 'open'] => 1, [project_y.id, 'done'] => 1,
        [project_without_status.id, 'open'] => 1
      )
      open = counts.filter_map { |(id, state), count| [id, count] if state == 'open' }.to_h
      expect(open).to eq(work.open.group(:project_id).count)
    end

    it 'narrows a handed project set by the ticket rights all the same' do
      ticket(hidden_project, 'Open')
      ticket(project_x, 'Open')

      expect(work(project_ids: [project_x.id, hidden_project.id]).counts_by_project).to eq([project_x.id, 'open'] => 1)
    end

    it 'counts nothing for an empty project set, never the whole organisation' do
      ticket(project_x, 'Open')

      expect(work(project_ids: []).counts_by_project).to eq({})
    end
  end

  describe '#assigned' do
    it 'keeps the open tickets assigned to the person' do
      mine = ticket(project_y, 'Closed')
      ticket(project_y, 'Open', assignee: colleague)
      ticket(project_y, 'Open', assignee: nil)
      ticket(project_x, 'Closed')

      expect(work.assigned).to contain_exactly(mine)
    end
  end
end
