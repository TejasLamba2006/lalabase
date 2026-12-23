# frozen_string_literal: true

require 'rails_helper'
require 'lalabase/plugin_api/test_kit'

# What a manifest may say. The examples register the fixture under spec/fixtures/plugins, so
# everything but the point of the example is in order.
RSpec.describe Lalabase::PluginApi, 'manifest', :ci_guard do
  def registry = Lalabase::PluginApi::Internal::Registry

  def register(gem: plugin_gem, **changes)
    kit.register_fixture('sample-plugin', root: sample_plugin_root, gem:, **plugin_manifest(**changes))
  end

  let(:surface) { { partial: 'sample_plugin/overview', label: :'sample_plugin.overview' } }

  def expect_accepted(registration, warnings: [])
    expect(registration).to have_attributes(accepted?: true, rejection_reason: nil)
    expect(registry.entry('sample-plugin').code).to be_nil
    expect(registry.entry('sample-plugin').warnings).to be_frozen.and match_array(warnings.map { |code| have_attributes(code:, text: be_frozen) })
  end

  def expect_rejected(registration, code, *words)
    expect(registration.accepted?).to be(false)
    expect(registration.rejection_reason).to include(*words)
    expect(registry.entry('sample-plugin').code).to eq(code)
  end

  describe 'a registration' do
    it 'accepts a manifest that uses every key' do
      registration = register(
        surfaces: { personal_overview: surface, organisation_dashboard: { partial: 'sample_plugin/dashboard', label: :'sample_plugin.dashboard' } },
        assets: { stylesheets: ['sample_plugin/base.css'],
                  controllers: { 'sample-plugin' => 'sample_plugin/controller.js', 'sample-plugin--legend' => 'sample_plugin/legend_controller.js' },
                  modules: { 'sample_plugin/chart' => 'sample_plugin/chart.js' } },
        experimental: { surfaces: { personal_overview: { full_row: true, deferred: false } } }
      )
      expect_accepted(registration)
    end

    it 'accepts a manifest without assets and without experimental keys' do
      expect_accepted(register)
    end

    it 'rejects a complete manifest with one key more, and names it' do
      expect_rejected(register(settings: {}), :unknown_key, ':settings', 'api, version, name, description, data_use, surfaces, assets, experimental')
    end

    it 'shows two names and cannot be changed' do
      [register, register(version: '0.2.0')].each do |registration|
        expect(registration.public_methods - Object.new.public_methods).to contain_exactly(:accepted?, :rejection_reason)
        expect(registration).to be_frozen
        expect { registration.instance_variable_set(:@rejection_reason, 'x') }.to raise_error(FrozenError)
      end
      expect(register(version: '0.2.0').rejection_reason).to be_frozen
    end
  end

  # Everything is wrong at first. Each step takes the first violation away, and the next one shows.
  it 'is judged by its first violation, in a fixed order' do
    other = plugin_directory('other-plugin', 'config/locales/more.yml': { 'de' => { 'sample_plugin' => {} } }.to_yaml)
    Rails.application.config.i18n.railties_load_path << Rails::Engine::Configuration.new(other.to_s).paths['config/locales']
    root = plugin_directory('config/locales/en.yml': nil, 'config/locales/more.yml': { 'de' => { 'views' => {} } }.to_yaml)
    allow(Lalabase::PluginApi::Internal::AssetFiles).to receive(:core_controllers).and_return(['sample-plugin'])
    correct = plugin_manifest
    manifest = { api: '~> 2.0', settings: {}, name: :'views.name', version: 1, data_use: :stores_data, surfaces: {},
                 assets: { stylesheets: ['base.css'], controllers: { 'sample-plugin' => 'sample_plugin/base.js' } } }
    gem = plugin_gem(name: 'other-plugin', metadata: {})
    steps = {
      api_unsupported: -> { manifest[:api] = correct[:api] },
      unknown_key: -> { manifest.delete(:settings) },
      missing_key: -> { manifest[:description] = correct[:description] },
      wrong_type: -> { manifest[:version] = correct[:version] },
      data_use_not_accepted: -> { manifest[:data_use] = correct[:data_use] },
      no_surface: -> { manifest[:surfaces] = correct[:surfaces] },
      translation_key_outside_root: -> { manifest[:name] = correct[:name] },
      asset_outside_folder: -> { manifest[:assets][:stylesheets] = ['sample_plugin/base.css'] },
      not_in_bundle: -> { gem[:name] = 'sample-plugin' },
      gemspec_api_differs: -> { gem[:metadata] = plugin_gem[:metadata].slice('lalabase_plugin_api') },
      gemspec_data_use_differs: -> { gem[:metadata] = plugin_gem[:metadata] },
      translation_outside_root: -> { root.join('config/locales/more.yml').delete },
      translation_root_taken: -> { other.join('config/locales/more.yml').delete },
      translation_missing: -> { root.join('config/locales/en.yml').write(root.join('config/locales/de.yml').read.sub('de:', 'en:')) },
      controller_identifier_taken: -> { allow(Lalabase::PluginApi::Internal::AssetFiles).to receive(:core_controllers).and_call_original },
      asset_missing: -> { manifest.delete(:assets) }
    }
    found = steps.values.map do |repair|
      separately { kit.register_fixture('sample-plugin', root:, gem:, **manifest) && registry.entry('sample-plugin').code }.tap { repair.call }
    end
    expect(found).to eq(steps.keys)
    expect(kit.register_fixture('sample-plugin', root:, gem:, **manifest)).to have_attributes(rejection_reason: nil)
  end

  describe 'the API version' do
    ['~> 1.0', '>= 1.0', '1.0', '~>1.0', '> 0.9'].each do |range|
      it "accepts #{range}" do
        expect_accepted(register(api: range, gem: plugin_gem(metadata: { 'lalabase_plugin_api' => range, 'lalabase_plugin_data_use' => 'display_only' })))
      end
    end

    ['~> 2.0', '~> 1.1', '< 1.0', '1.0.1'].each do |range|
      it "rejects #{range} and names it beside what Lalabase offers" do
        expect_rejected(register(api: range), :api_unsupported, "needs plugin API #{range}", 'offers 1.0')
      end
    end

    it 'rejects what RubyGems cannot read' do
      ['latest', '>= 1.0, < 2', '~> ', '~~> 1.0'].each do |range|
        separately { expect_rejected(register(api: range), :api_unreadable, "api: #{range.inspect} is no version range that RubyGems can read") }
      end
    end

    it 'takes one version that fits out of two' do
      stub_const('Lalabase::PluginApi::SUPPORTED_VERSIONS', %w[1.4 2.0])
      { '~> 1.2' => true, '~> 2.0' => true, '~> 1.5' => false, '~> 3.0' => false }.each do |range, accepted|
        metadata = { 'lalabase_plugin_api' => range, 'lalabase_plugin_data_use' => 'display_only' }
        separately { expect(register(api: range, gem: plugin_gem(metadata:)).accepted?).to be(accepted), range }
      end
      expect_rejected(register(api: '~> 3.0'), :api_unsupported, 'offers 1.4 and 2.0')
    end

    it 'comes before the keys: a plugin for a later version uses keys this one does not know' do
      expect_rejected(register(api: '~> 1.3', settings: {}), :api_unsupported, '~> 1.3')
    end
  end

  describe 'the data use' do
    it 'accepts a plugin that only displays' do
      expect_accepted(register(data_use: :display_only))
    end

    it 'tells a class it does not accept from one it does not know' do
      %i[stores_data external_transfer].each do |data_use|
        separately { expect_rejected(register(data_use:), :data_use_not_accepted, "data_use: this version of Lalabase does not accept #{data_use}, only display_only") }
      end
      expect_rejected(register(data_use: :everything), :data_use_unknown, 'data_use: :everything is not known, there are display_only, stores_data, external_transfer')
    end
  end

  describe 'the surfaces' do
    it 'accepts each of the two alone and both together' do
      dashboard = { partial: 'sample_plugin/dashboard', label: :'sample_plugin.dashboard' }
      [{ personal_overview: surface }, { organisation_dashboard: dashboard }, { personal_overview: surface, organisation_dashboard: dashboard }].each do |surfaces|
        separately { expect_accepted(register(surfaces:)) }
      end
    end

    it 'names a surface it does not know' do
      expect_rejected(register(surfaces: { personal_overview: surface, sidebar: surface }), :unknown_surface, 'surfaces: :sidebar is not known, there are personal_overview, organisation_dashboard')
    end

    it 'takes a text for no surface' do
      expect_rejected(register(surfaces: { 'personal_overview' => surface }), :unknown_surface, '"personal_overview"')
    end

    it 'needs one' do
      expect_rejected(register(surfaces: {}), :no_surface, 'surfaces: names none, there are personal_overview, organisation_dashboard')
    end

    it 'needs a partial and a label for each, of the right type' do
      { surface.except(:partial) => :missing_key, surface.except(:label) => :missing_key, {} => :missing_key, nil => :wrong_type, 'sample_plugin/overview' => :wrong_type,
        surface.merge(partial: '') => :wrong_type, surface.merge(partial: ' ') => :wrong_type, surface.merge(partial: :overview) => :wrong_type,
        surface.merge(label: 'sample_plugin.overview') => :wrong_type, surface.merge(label: nil) => :wrong_type }.each do |entry, code|
        separately { expect_rejected(register(surfaces: { personal_overview: entry }), code, 'surfaces.personal_overview') }
      end
    end

    it 'checks every surface, not only the first' do
      { {} => :missing_key, surface.merge(label: :'views.name') => :translation_key_outside_root, surface.merge(label: :'sample_plugin.missing') => :translation_missing }.each do |entry, code|
        separately { expect_rejected(register(surfaces: { personal_overview: surface, organisation_dashboard: entry }), code, 'surfaces.organisation_dashboard') }
      end
    end

    it 'names an unknown key of a surface' do
      expect_rejected(register(surfaces: { personal_overview: surface.merge(partail: 'x') }), :unknown_key, 'surfaces.personal_overview', ':partail')
    end
  end

  describe 'the assets' do
    it 'names an unknown part' do
      expect_rejected(register(assets: { stylesheet: [] }), :unknown_key, 'assets', ':stylesheet,')
    end

    it 'accepts each part left out or empty' do
      [{}, { stylesheets: [] }, { controllers: {} }, { modules: {}, stylesheets: ['sample_plugin/base.css'] }].each do |assets|
        separately { expect_accepted(register(assets:)) }
      end
    end

    it 'rejects a part of the wrong type' do
      { stylesheets: ['sample_plugin/base.css', { 'sample_plugin/base.css' => true }], controllers: [['sample-plugin']], modules: ['sample_plugin/chart'] }.each do |part, values|
        values.excluding('sample_plugin/base.css').push('text', nil).each do |value|
          separately { expect_rejected(register(assets: { part => value }), :wrong_type, "assets.#{part}") }
        end
      end
    end

    it 'rejects a file or a name that is no text' do
      [{ stylesheets: [:base] }, { stylesheets: [''] }, { controllers: { 'sample-plugin': 'sample_plugin/controller.js' } },
       { controllers: { 'sample-plugin' => nil } }, { modules: { nil => 'sample_plugin/chart.js' } }, { modules: { 'sample_plugin/chart' => ['chart.js'] } }].each do |assets|
        separately { expect_rejected(register(assets:), :wrong_type, "assets.#{assets.keys.first}") }
      end
    end
  end

  describe 'the experimental keys' do
    known = [{}, { surfaces: {} }, { surfaces: { personal_overview: {} } }, { surfaces: { organisation_dashboard: { deferred: true } } },
             { surfaces: { personal_overview: { full_row: true, deferred: false }, organisation_dashboard: { full_row: 'read by nothing' } } }]
    known.each do |experimental|
      it "accepts #{experimental} without a warning" do
        expect_accepted(register(experimental:))
      end
    end

    unknown = { { theme: { dark: true } } => 'theme', { 'surfaces' => {} } => 'surfaces', { surfaces: [] } => 'surfaces', { surfaces: { sidebar: {} } } => 'surfaces.sidebar',
                { surfaces: { personal_overview: true } } => 'surfaces.personal_overview', { surfaces: { personal_overview: { color: 1 } } } => 'surfaces.personal_overview.color',
                { nil => {}, 'surfaces' => 1, 2 => {} } => 'nil, surfaces, 2',
                { theme: 1, surfaces: { sidebar: {}, personal_overview: { color: 1, deferred: true, icon: 2 } } } => 'theme, surfaces.sidebar, surfaces.personal_overview.color, surfaces.personal_overview.icon' }
    unknown.each do |experimental, paths|
      it "accepts #{experimental} with one warning" do
        expect_accepted(register(experimental:), warnings: [:unknown_experimental_keys])
        expect(registry.entry('sample-plugin').warnings.first.text).to end_with(" #{paths}")
      end
    end
  end

  describe 'the gem' do
    it 'is left out where the fixture names none' do
      expect_accepted(register(gem: nil, version: '9.9.9'))
    end

    it 'has to have the name of the plugin' do
      expect_rejected(register(gem: plugin_gem('other-plugin')), :not_in_bundle, 'sample-plugin')
    end

    it 'may have another version, with one warning' do
      ['0.2.0', '0.1.0.pre', 'next', "0.1.0\n1"].each do |version|
        separately do
          expect_accepted(register(version:), warnings: [:gem_version_differs])
          expect(registry.entry('sample-plugin').warnings.first.text).to eq("version: the manifest says #{version.tr("\n", ' ').inspect}, the gem is 0.1.0")
        end
      end
    end

    it 'may write the same version in another way' do
      expect_accepted(register(version: '0.1'))
    end

    it 'has to announce the same version range' do
      ['~> 1.1', '~> 1', '>= 1.0', 'latest', ''].each do |range|
        metadata = plugin_gem[:metadata].merge('lalabase_plugin_api' => range)
        separately { expect_rejected(register(gem: plugin_gem(metadata:)), :gemspec_api_differs, "api: the manifest says \"~> 1.0\", lalabase_plugin_api in the gemspec says #{range.inspect}") }
      end
      [plugin_gem[:metadata].except('lalabase_plugin_api'), {}, nil].each do |metadata|
        separately { expect_rejected(register(gem: plugin_gem(metadata:)), :gemspec_api_differs, 'lalabase_plugin_api in the gemspec says nothing') }
      end
      # RubyGems reads nothing at all as "any version".
      expect_rejected(register(api: '>= 0', gem: plugin_gem(metadata: {})), :gemspec_api_differs, 'nothing')
    end

    it 'may write the same range in another way' do
      [['~> 1.0', '~>1.0'], ['~>1.0', ' ~> 1.0 '], ['1.0', '= 1.0']].each do |api, announced|
        metadata = plugin_gem[:metadata].merge('lalabase_plugin_api' => announced)
        separately { expect_accepted(register(api:, gem: plugin_gem(metadata:))) }
      end
    end

    it 'has to announce the same data use' do
      metadata = plugin_gem[:metadata].merge('lalabase_plugin_data_use' => 'stores_data')
      separately { expect_rejected(register(gem: plugin_gem(metadata:)), :gemspec_data_use_differs, 'data_use: the manifest says :display_only, lalabase_plugin_data_use in the gemspec says "stores_data"') }
      expect_rejected(register(gem: plugin_gem(metadata: metadata.except('lalabase_plugin_data_use'))), :gemspec_data_use_differs, 'lalabase_plugin_data_use in the gemspec says nothing')
    end

    # RubyGems checks the metadata when it builds a gem. A gem from a path can hold anything.
    it 'has to announce both as text' do
      { ['lalabase_plugin_data_use', :display_only] => [:gemspec_data_use_differs, 'data_use: lalabase_plugin_data_use in the gemspec must be a String, not :display_only'],
        ['lalabase_plugin_api', :'~> 1.0'] => [:gemspec_api_differs, 'api: lalabase_plugin_api in the gemspec must be a String, not :"~> 1.0"'],
        ['lalabase_plugin_api', 1.0] => [:gemspec_api_differs, 'api: lalabase_plugin_api in the gemspec must be a String, not 1.0'] }.each do |(name, value), (code, reason)|
        separately do
          registration = register(gem: plugin_gem(metadata: plugin_gem[:metadata].merge(name => value)))
          expect(registration.rejection_reason).to eq(reason)
          expect(registry.entry('sample-plugin').code).to eq(code)
        end
      end
    end
  end
end
