# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Plugin API values' do
  let(:api) { Lalabase::PluginApi }

  it 'names the supported version and the common error type' do
    expect(api::VERSION).to eq('1.0')
    expect(api::SUPPORTED_VERSIONS).to eq(['1.0'])
    expect(api::SUPPORTED_VERSIONS).to be_frozen
    expect(api::VERSION).to be_frozen
    expect(api::Error.superclass).to eq(StandardError)
    expect(api::OutOfContext.superclass).to eq(api::Error)
  end

  it 'compares by value and keeps immutable copies of names, identifiers, dates and lists' do
    name = +'Example'
    ref = api::OrganisationRef.new(id: 1, name: name, accent_color: +'37 99 235')
    counts = api::TicketCounts.new(readable: 3, open: 1, parked: 0, done: 2)
    project = api::ProjectSummary.new(id: 2, name: name, organisation_id: 1, created_on: Date.new(2026, 6, 1), tickets: counts)
    projects = [project]
    entry = api::OrganisationProjects.new(organisation: ref, projects: projects)

    name.clear
    projects.clear
    expect(entry.organisation.name).to eq('Example')
    expect(entry.projects.map(&:name)).to eq(['Example'])
    expect([ref.id, project.id, project.organisation_id]).to eq(%w[1 2 1])
    [entry, ref, project, counts].each do |value|
      expect(value).to eq(value.class.new(**value.to_h))
      expect(value).to be_frozen
      expect(value.to_h.values).to all(be_frozen)
    end
  end

  it 'shares the colour conversion with the brand helper' do
    expect(User::OrgColorSettings.hex_to_rgb_channels('#2563eb')).to eq('37 99 235')
    expect(User::OrgColorSettings.hex_to_rgb_channels(nil)).to be_nil
  end
end
