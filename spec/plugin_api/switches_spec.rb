# frozen_string_literal: true

require 'rails_helper'
require 'lalabase/plugin_api/test_kit'

# Which of the accepted plugins an operator has switched on.
RSpec.describe Lalabase::PluginApi, 'switches', :ci_guard do
  def enabled = Lalabase::PluginApi::Internal::Switches.enabled.map(&:id)

  def register(id, **changes) = kit.register_fixture(id, root: plugin_directory(id), **plugin_manifest(id, **changes))

  it 'leaves a plugin off until there is a setting' do
    register('sample-plugin')
    expect(enabled).to eq([])
  end

  { %w[boolean true] => true, %w[boolean false] => false, %w[string true] => false, ['boolean', nil] => false, %w[boolean 1] => false, %w[integer 1] => false }.each do |(data_type, value), on|
    it "takes the #{data_type} #{value.inspect} for #{on ? 'on' : 'off'}" do
      register('sample-plugin')
      SystemSetting.create!(key: 'plugin.sample-plugin.enabled', data_type:, value:)
      expect(enabled).to eq(on ? ['sample-plugin'] : [])
    end
  end

  it 'reads the setting again at every call' do
    register('sample-plugin')
    switch_plugins('sample-plugin')
    expect(enabled).to eq(['sample-plugin'])
    switch_plugins('sample-plugin', on: false)
    expect(enabled).to eq([])
    switch_plugins('sample-plugin')
    expect(enabled).to eq(['sample-plugin'])
  end

  it 'returns the registry entries of the plugins that are on, sorted by identifier' do
    %w[zebra-plugin sample-plugin another-plugin off-plugin].each { |id| register(id) }
    switch_plugins('zebra-plugin', 'another-plugin', 'sample-plugin', 'unknown-plugin')
    switch_plugins('off-plugin', on: false)
    expect(enabled).to eq(%w[another-plugin sample-plugin zebra-plugin])
    expect(Lalabase::PluginApi::Internal::Switches.enabled.map(&:registration)).to eq(enabled.map { |id| kit.registration(id) })
  end

  it 'never returns a rejected plugin, whatever its setting says' do
    expect(register('rejected-plugin', data_use: :stores_data)).to have_attributes(accepted?: false)
    register('sample-plugin')
    switch_plugins('rejected-plugin', 'sample-plugin')
    expect(enabled).to eq(['sample-plugin'])
  end

  it 'keeps a plugin on that registers again with other data: the first registration stays' do
    root = plugin_directory
    first = kit.register_fixture('sample-plugin', root:, **plugin_manifest)
    switch_plugins('sample-plugin')
    second = kit.register_fixture('sample-plugin', root:, **plugin_manifest(version: '0.2.0'))
    expect(second).to have_attributes(accepted?: false, rejection_reason: 'sample-plugin is already registered with other data, that registration stays')
    expect(kit.registration('sample-plugin')).to equal(first)
    expect(enabled).to eq(['sample-plugin'])
  end

  describe 'the database' do
    it 'is not asked without an accepted plugin' do
      switch_plugins('rejected-plugin')
      expect(capture_sql { enabled }).to eq([])
      register('rejected-plugin', data_use: :stores_data)
      expect(capture_sql { enabled }).to eq([])
    end

    it 'is asked once and changed never, for one plugin as for five' do
      ids = %w[first-plugin second-plugin third-plugin fourth-plugin fifth-plugin]
      register(ids.first)
      switch_plugins(*ids)
      one = capture_sql { expect(enabled.size).to eq(1) }
      ids.drop(1).each { |id| register(id) }
      five = capture_sql { expect(enabled.size).to eq(5) }
      expect([one.size, five.size]).to eq([1, 1])
      expect(one + five).to all(match(/\ASELECT .* WHERE "system_settings"."key" /))
    end
  end
end
