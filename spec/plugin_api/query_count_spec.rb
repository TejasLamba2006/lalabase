# frozen_string_literal: true

require 'rails_helper'
require_relative 'tenant_scans'

RSpec.describe 'Plugin reader queries', :ci_guard do
  include_context 'per-tenant query scans'

  let(:user) { create(:user) }

  def populate(size)
    Prosopite.pause do
      org = create(:organisation)
      ActsAsTenant.with_tenant(org) do
        role = create(:role, organisation: org)
        create(:membership, organisation: org, user: user, role: role)
        setup_role_permission(role, :tickets, :read)
        create_list(:project, size, organisation: org)
      end
      org
    end
  end

  def measure(*organisations, projects:, tickets:)
    viewer = User.find(user.id)
    entries = nil
    sql = capture_sql do
      reader = Lalabase::PluginApi::Reader.new(user: viewer, organisations: organisations)
      entries = reader.project_summaries
    end
    items = entries.flat_map(&:projects)
    expect(items.size).to eq(projects)
    expect(items.sum { |item| item.tickets.readable }).to eq(tickets)
    expect(sql).not_to be_empty
    expect(sql).to all(match(/\A\s*SELECT\b/i))
    RSpec.configuration.reporter.message("#{organisations.size} organisations, #{projects} projects, #{tickets} tickets: #{sql.size} statements")
    sql.size
  end

  it 'reads a fixed number of statements per organisation regardless of project and ticket volume', :multiple_tenants do
    small = populate(1)
    medium = populate(8)
    large = populate(50)
    one = measure(small, projects: 1, tickets: 0)
    expect(measure(medium, projects: 8, tickets: 0)).to eq(one)
    expect(measure(large, projects: 50, tickets: 0)).to eq(one)

    Prosopite.pause do
      ActsAsTenant.with_tenant(large) do
        large.projects.each { |item| create(:ticket, project: item, content: 'Example ticket') }
      end
    end
    expect(measure(large, projects: 50, tickets: 50)).to eq(one)
    expect(measure(small, large, projects: 51, tickets: 50)).to be <= 2 * one
  end
end
