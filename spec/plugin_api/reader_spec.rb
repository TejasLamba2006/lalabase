# frozen_string_literal: true

require 'rails_helper'
require_relative 'tenant_scans'

RSpec.describe 'Plugin project reader', :ci_guard do
  include_context 'per-tenant query scans'

  include BrandHelper

  let(:user) { create(:user) }
  let(:organisation) { create(:organisation) }
  let(:other) { create(:organisation) }
  let(:role) { create(:role, organisation: organisation) }

  def reader(*organisations, viewer: user)
    Lalabase::PluginApi::Reader.new(user: viewer, organisations: organisations)
  end

  def project(org = organisation, **attributes)
    create(:project, organisation: org, **attributes)
  end

  def projects(viewer = user)
    reader(organisation, viewer: viewer).project_summaries.fetch(0).projects
  end

  def member(org = organisation, role: nil, active: true)
    ActsAsTenant.with_tenant(org) do
      create(:membership, organisation: org, user: user, role: role || create(:role, organisation: org), active: active)
    end
  end

  def setup_in(org = organisation, &block)
    Prosopite.pause { ActsAsTenant.with_tenant(org, &block) }
  end

  it 'shows all ordinary active projects to an admin in creation and identifier order' do
    time = Time.utc(2026, 6, 1)
    expected = setup_in do
      member(role: create(:admin_role, organisation: organisation))
      # Created in reverse identifier order, so insertion order cannot pass for it.
      second, first = %w[b a].map { |digit| project(id: "#{digit * 8}-0000-4000-8000-000000000000", created_at: time) }
      project(archived_at: time)
      project(system_kind: Actors::SeedOnboarding::PROJECT_SYSTEM_KIND)
      [project(created_at: time - 1), first, second]
    end
    expect(projects.map(&:id)).to eq(expected.map(&:id))
  end

  it 'uses the time zone at the call and returns project and organisation identifiers as text' do
    item = setup_in do
      member(role: role)
      setup_role_permission(role, :tickets, :read)
      project(created_at: Time.utc(2026, 6, 1, 23, 30))
    end
    bound = reader(organisation)
    utc = Time.use_zone('UTC') { bound.project_summaries.first }
    local = Time.use_zone('Europe/Berlin') { bound.project_summaries.first }
    expect(utc.organisation).to have_attributes(id: organisation.id.to_s, name: organisation.name)
    expect(utc.projects.sole).to have_attributes(id: item.id.to_s, organisation_id: utc.organisation.id,
                                                 name: item.name, created_on: Date.new(2026, 6, 1))
    expect(local.projects.sole.created_on).to be_instance_of(Date).and eq(Date.new(2026, 6, 2))
  end

  it 'honours an explicit denial over a role that reads all projects' do
    allowed = setup_in do
      member(role: role)
      setup_role_permission(role, :tickets, :read)
      grant_project_access(user, project, :tickets, 'no_access')
      [project, project]
    end
    expect(projects.map(&:id)).to match_array(allowed.map(&:id))
  end

  it 'shows only a locally granted project to a member without global rights' do
    granted = setup_in do
      member
      project
      project.tap { |item| grant_project_access(user, item, :tickets, 'read_only') }
    end
    expect(projects.map(&:id)).to eq([granted.id])
  end

  it 'keeps an empty organisation entry for a guest without a grant' do
    setup_in do
      member(role: Role.guest_for(organisation))
      project
    end
    expect(projects).to eq([])
  end

  it 'follows the project list for a role with time tracking alone' do
    item = setup_in do
      member(role: role)
      setup_role_permission(role, :time_tracking, :read)
      project
    end
    expect(projects.sole).to have_attributes(id: item.id, tickets: nil)
  end

  it 'distinguishes hidden counts from an empty ticket list' do
    hidden, empty = setup_in do
      member(role: role)
      setup_role_permission(role, :tickets, :read)
      item = project
      grant_project_access(user, item, :notes, 'read_only')
      create(:ticket, project: item, content: 'Example ticket')
      [item, project]
    end
    by_id = projects.index_by(&:id)
    expect(by_id.fetch(hidden.id).tickets).to be_nil
    expect(by_id.fetch(empty.id).tickets.to_h).to eq(readable: 0, open: 0, parked: 0, done: 0)
  end

  it 'reflects the loss of ticket access and then of project access on the next request' do
    grant = setup_in do
      member
      create(:project_permission, user: user, project: project, tickets_access: :read_only, notes_access: :read_only)
    end
    expect(projects.sole.tickets.readable).to eq(0)
    setup_in { grant.update!(tickets_access: :no_access) }
    expect(projects(User.find(user.id)).sole.tickets).to be_nil
    setup_in { grant.update!(notes_access: :no_access) }
    expect(projects(User.find(user.id))).to be_empty
  end

  it 'isolates identical names across tenants and restores an absent tenant', :multiple_tenants do
    items = [other, organisation].map.with_index do |org, index|
      setup_in(org) do
        member(org, role: create(:admin_role, organisation: org))
        item = project(org, name: 'Example')
        (index + 1).times { create(:ticket, project: item, content: 'Example ticket', title: 'Same title') }
        item
      end
    end
    expect(ActsAsTenant.current_tenant).to be_nil
    entries = reader(other, organisation).project_summaries
    expect(ActsAsTenant.current_tenant).to be_nil
    expect(entries.map { |entry| entry.organisation.id }).to eq([other.id, organisation.id])
    expect(entries.map { |entry| entry.projects.sole.id }).to eq(items.map(&:id))
    expect(entries.map { |entry| entry.projects.sole.tickets.readable }).to eq([1, 2])
  end

  %i[none same other].each do |initial|
    it "restores the tenant after a read and a policy failure (#{initial})" do
      setup_in { member }
      previous = { none: nil, same: organisation, other: other }.fetch(initial)
      ActsAsTenant.with_tenant(previous) do
        expect(projects).to be_empty
        expect(ActsAsTenant.current_tenant).to equal(previous)

        allow(ProjectPolicy::Scope).to receive(:new) do
          expect(ActsAsTenant.current_tenant).to equal(organisation)
          raise 'policy failure'
        end
        expect { projects }.to raise_error('policy failure')
        expect(ActsAsTenant.current_tenant).to equal(previous)
      end
    end
  end

  %i[absent inactive inactive_admin].each do |state|
    it "rejects an #{state} membership at construction without reading projects" do
      setup_in do
        next if state == :absent

        assigned = state == :inactive_admin ? create(:admin_role, organisation: organisation) : role
        member(role: assigned, active: false)
      end
      ActsAsTenant.with_tenant(other) do
        sql = capture_sql do
          expect { reader(organisation) }.to raise_error(ArgumentError, /active membership/)
        end
        expect(sql.grep(/FROM "projects"/i)).to be_empty
        expect(ActsAsTenant.current_tenant).to equal(other)
      end
    end
  end

  it 'rejects a previously loaded user whose account has been deleted' do
    setup_in do
      member
      User.find(user.id).soft_delete_and_anonymize!
    end
    sql = capture_sql do
      expect { reader(organisation) }.to raise_error(ArgumentError, /active membership/)
    end
    expect(sql.grep(/FROM "projects"/i)).to be_empty
    expect(ActsAsTenant.current_tenant).to be_nil
  end

  it 'rejects an inactive admin even with a cached membership on the supplied user' do
    membership = setup_in { member(role: create(:admin_role, organisation: organisation)) }
    ActsAsTenant.with_tenant(organisation) { expect(user.account_admin_in?(organisation)).to be(true) }
    setup_in { membership.update!(active: false) }
    expect { reader(organisation) }.to raise_error(ArgumentError, /active membership/)
  end

  it 'refuses a read if membership ended after construction' do
    membership = setup_in { member }
    bound = reader(organisation)
    setup_in { membership.update!(active: false) }
    expect { bound.project_summaries }.to raise_error(ArgumentError, /active membership/)
    expect(ActsAsTenant.current_tenant).to be_nil
  end

  it 'rejects a foreign reference, changed fields, records, identifiers and non-lists' do
    setup_in { member }
    bound = reader(organisation)
    ref = bound.project_summaries.sole.organisation
    [[ref.with(id: other.id)], [ref.with(name: 'Changed')], [organisation], [ref.id], [Object.new], ref, nil].each do |invalid|
      expect { bound.project_summaries(organisations: invalid) }.to raise_error(Lalabase::PluginApi::OutOfContext)
    end
  end

  it 'rejects even objects without the usual Ruby type predicates' do
    setup_in { member }
    bound = reader(organisation)
    aggregate_failures do
      expect { bound.project_summaries(organisations: BasicObject.new) }.to raise_error(Lalabase::PluginApi::OutOfContext)
      expect { bound.project_summaries(organisations: [BasicObject.new]) }.to raise_error(Lalabase::PluginApi::OutOfContext)
    end
  end

  it 'accepts equal references once in reader order and accepts an empty selection', :multiple_tenants do
    third = create(:organisation)
    [other, organisation, third].each { |org| setup_in(org) { member(org) } }
    bound = reader(other, organisation, third)
    entries = bound.project_summaries
    first, _, last = entries.map(&:organisation)
    copy = Lalabase::PluginApi::OrganisationRef.new(**first.to_h)
    expect(bound.project_summaries(organisations: [last, copy, last])).to eq([entries.first, entries.last])
    expect(bound.project_summaries(organisations: [])).to eq([])
  end

  it 'returns immutable, repeatable values with the same colours as the brand helper', :multiple_tenants do
    setup_in { member }
    setup_in(other) { member(other) }
    user.org_colors.set(organisation, '#2563eb')
    user.org_colors.set(other, OrgColor::OFF)
    bound = reader(organisation, other)
    entries = bound.project_summaries
    expect(entries).to be_frozen
    expect(bound.project_summaries).to eq(entries)
    colour, off = entries.map { |entry| entry.organisation.accent_color }
    expect(colour).to eq('37 99 235')
    expect(brand_style_for(user, organisation)).to eq("--brand: #{colour};")
    expect(off).to be_nil
    expect(brand_style_for(user, other)).to be_nil
  end
end
