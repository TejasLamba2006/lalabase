# frozen_string_literal: true

require 'rails_helper'
require 'lalabase/plugin_api/test_kit'

# The files a manifest names. Nothing is delivered yet. The registration only makes sure that
# each file exists in the plugin, under a name that belongs to nobody else.
RSpec.describe Lalabase::PluginApi, 'assets', :ci_guard do
  def registry = Lalabase::PluginApi::Internal::Registry

  def register(assets, id: 'sample-plugin', root: sample_plugin_root)
    kit.register_fixture(id, root:, **plugin_manifest(id, assets:))
  end

  def expect_rejected(registration, code, *words, id: 'sample-plugin')
    expect(registration.accepted?).to be(false)
    expect(registration.rejection_reason).to include(*words)
    expect(registration.rejection_reason).not_to match(%r{(\A|[\s"'])/}), registration.rejection_reason
    expect(registry.entry(id).code).to eq(code)
  end

  # The same file name under each of the three keys.
  def named(file)
    { stylesheets: [file], controllers: { 'sample-plugin' => file }, modules: { 'sample_plugin/chart' => file } }.map { |part, value| { part => value } }
  end

  describe 'a file' do
    it 'exists in the plugin' do
      named('sample_plugin/missing.css').each do |assets|
        separately { expect_rejected(register(assets), :asset_missing, "assets.#{assets.keys.first}", 'sample_plugin/missing.css') }
      end
    end

    it 'is checked also where it is not the first of its kind' do
      { 'sample_plugin/missing.js' => :asset_missing, 'missing.js' => :asset_outside_folder }.each do |file, code|
        [{ stylesheets: ['sample_plugin/base.css', file] }, { controllers: { 'sample-plugin' => 'sample_plugin/controller.js', 'sample-plugin--legend' => file } },
         { modules: { 'sample_plugin/chart' => 'sample_plugin/chart.js', 'sample_plugin/more' => file } }].each do |assets|
          separately { expect_rejected(register(assets), code, "assets.#{assets.keys.first}", file.inspect) }
        end
      end
    end

    it 'is named as the manifest names it' do
      ['sample_plugin/menü/start.css', 'sample_plugin/parts (old)/base.css', 'sample_plugin/[a]/{b}/c@/d+/e~/base.css'].each do |file|
        separately { expect_rejected(register({ stylesheets: [file] }), :asset_missing, "assets.stylesheets: #{file.inspect} is no file") }
      end
    end

    it 'is looked for in the directory of its kind' do
      separately { expect_rejected(register({ stylesheets: ['sample_plugin/chart.js'] }), :asset_missing, 'is no file below app/assets/stylesheets of the plugin') }
      named('sample_plugin/base.css').drop(1).each do |assets|
        separately { expect_rejected(register(assets), :asset_missing, 'is no file below app/assets/javascripts of the plugin') }
      end
    end

    it 'is no directory' do
      root = plugin_directory('app/assets/stylesheets/sample_plugin/parts/base.css': '')
      expect_rejected(register({ stylesheets: ['sample_plugin/parts'] }, root:), :asset_missing, 'sample_plugin/parts')
    end

    it 'begins with the folder of the plugin and stays in it' do
      ['base.css', 'other/base.css', 'sample_plugin', 'sample_plugin/', 'sample_plugins/base.css', 'sample-plugin/base.css', './sample_plugin/base.css',
       '../stylesheets/sample_plugin/base.css', 'sample_plugin/../base.css', 'sample_plugin/../sample_plugin/base.css', 'sample_plugin/./base.css', 'sample_plugin//base.css'].each do |file|
        named(file).each do |assets|
          separately { expect_rejected(register(assets), :asset_outside_folder, "assets.#{assets.keys.first}", file.inspect, 'sample_plugin/') }
        end
      end
    end

    it 'is no absolute path, and the reason does not repeat it' do
      [sample_plugin_root.join('app/assets/stylesheets/sample_plugin/base.css').to_s, '/sample_plugin/base.css'].each do |file|
        named(file).each do |assets|
          separately { expect_rejected(register(assets), :asset_outside_folder, "assets.#{assets.keys.first}", 'base.css') }
        end
      end
    end

    it 'is found where the plugin itself lies behind a link' do
      link = plugin_directory('unused').join('plugin').tap { |path| path.make_symlink(sample_plugin_root) }
      registration = kit.register_fixture('sample-plugin', root: link, **plugin_manifest(assets: { stylesheets: ['sample_plugin/base.css'] }))
      expect(registration).to have_attributes(rejection_reason: nil)
    end

    it 'stays in the folder also behind a link' do
      root = plugin_directory('app/assets/stylesheets/sample_plugin/base.css': '', 'app/assets/stylesheets/sample_plugin_more/base.css': '', 'config/settings.yml': '')
      folder = root.join('app/assets/stylesheets/sample_plugin')
      folder.join('inside.css').make_symlink('base.css')
      separately { expect(register({ stylesheets: ['sample_plugin/inside.css'] }, root:)).to have_attributes(rejection_reason: nil) }
      ['../sample_plugin_more/base.css', '../../../../config/settings.yml', sample_plugin_root.join('app/assets/stylesheets/sample_plugin/base.css')].each_with_index do |target, number|
        folder.join("#{number}.css").make_symlink(target)
        separately do
          expect_rejected(register({ stylesheets: ["sample_plugin/#{number}.css"] }, root:), :asset_outside_folder,
                          "assets.stylesheets: \"sample_plugin/#{number}.css\" is a link that leads out of app/assets/stylesheets/sample_plugin of the plugin")
        end
      end
    end
  end

  describe 'the identifier of a controller' do
    it 'is the plugin or begins with it and two hyphens' do
      ['sample-plugin', 'sample-plugin--legend', 'sample-plugin--legend-2'].each do |identifier|
        separately { expect(register({ controllers: { identifier => 'sample_plugin/controller.js' } })).to have_attributes(rejection_reason: nil) }
      end
      ['legend', 'sample', 'sample_plugin', 'sample-plugins', 'sample-plugin-legend', 'sample-plugin--', 'sample-plugin--Legend', 'sample-plugin--a--b', 'other--sample-plugin', "sample-plugin\n"].each do |identifier|
        separately { expect_rejected(register({ controllers: { identifier => 'sample_plugin/controller.js' } }), :controller_identifier_invalid, "assets.controllers: #{identifier.tr("\n", ' ').inspect} must be sample-plugin or sample-plugin--<name>") }
      end
    end

    it 'belongs to no controller of the core' do
      root = plugin_directory('neo-button', 'app/assets/javascripts/neo_button/controller.js': '')
      separately do
        expect(register({ controllers: { 'neo-button--extra' => 'neo_button/controller.js' } }, id: 'neo-button', root:)).to have_attributes(rejection_reason: nil)
      end
      controllers = { 'neo-button--extra' => 'neo_button/controller.js', 'neo-button' => 'neo_button/controller.js' }
      expect_rejected(register({ controllers: }, id: 'neo-button', root:), :controller_identifier_taken, 'assets.controllers: "neo-button" is a controller of Lalabase', id: 'neo-button')
    end

    it 'is compared with every controller that the page of the core registers' do
      index = Rails.root.join('app/javascript/controllers/index.js').read
      expect(index).to include('eagerLoadControllersFrom("controllers", application)')
      identifiers = Lalabase::PluginApi::Internal::AssetFiles.core_controllers
      expect(identifiers).to include('neo-button', 'conversation-live', 'viewport')
      expect(identifiers.size).to eq(Rails.root.glob('app/javascript/controllers/**/*_controller.js').size)
      allow(Dir).to receive(:glob).and_return(['lane/draft_guard_controller.js'])
      expect(Lalabase::PluginApi::Internal::AssetFiles.core_controllers).to eq(['lane--draft-guard'])
    end
  end

  describe 'the import name of a module' do
    it 'begins with the folder of the plugin' do
      ['sample_plugin/chart', 'sample_plugin/parts/chart', 'sample_plugin/chart.js'].each do |name|
        separately { expect(register({ modules: { name => 'sample_plugin/chart.js' } })).to have_attributes(rejection_reason: nil) }
      end
      wrong = ['chart', 'controllers/chart', 'sample_plugin', 'sample_plugin/', 'sample-plugin/chart', 'sample_plugin/../chart', '@hotwired/stimulus'].index_with(&:inspect)
      { **wrong, '/sample_plugin/chart' => '".../chart"', 'https://example.com/chart.js' => '"https:.../chart.js"' }.each do |name, shown|
        separately { expect_rejected(register({ modules: { name => 'sample_plugin/chart.js' } }), :module_name_invalid, "assets.modules: #{shown} must begin with sample_plugin/") }
      end
    end
  end
end
