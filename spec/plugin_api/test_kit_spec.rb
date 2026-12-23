# frozen_string_literal: true

require 'rails_helper'
require 'lalabase/plugin_api/test_kit'

# The entrance of the test kit: how a spec registers a plugin that is no gem. That a server
# never has its constant is in boot_spec.rb, which starts a process of its own.
RSpec.describe 'Lalabase::PluginApi::TestKit', :ci_guard do
  before(:context) { @outside_an_example = kit_or_error }

  def kit_or_error
    kit
  rescue StandardError => e
    e
  end

  def registry = Lalabase::PluginApi::Internal::Registry

  def locale_paths = Rails.application.config.i18n.railties_load_path

  let(:root) { Rails.root.join('spec/fixtures/plugins/sample-plugin') }

  it 'shows two names' do
    expect(kit.public_methods - Object.new.public_methods).to contain_exactly(:register_fixture, :registration)
  end

  it 'registers a directory as a plugin' do
    registration = kit.register_fixture('sample-plugin', root:, **plugin_manifest)
    expect(registration).to be_a(Lalabase::PluginApi::Registration).and have_attributes(accepted?: true, rejection_reason: nil)
    expect(kit.registration('sample-plugin')).to equal(registration)
  end

  it 'gives a rejected plugin back as well, and nil for one nobody registered' do
    registration = kit.register_fixture('sample-plugin', root:, **plugin_manifest(data_use: :stores_data))
    expect(kit.registration('sample-plugin')).to equal(registration).and have_attributes(accepted?: false)
    expect(kit.registration('other-plugin')).to be_nil
  end

  it 'knows a repetition by the directory and the gem as well' do
    gem = { name: 'sample-plugin', version: '0.1.0', metadata: { 'lalabase_plugin_api' => '~> 1.0', 'lalabase_plugin_data_use' => 'display_only' } }
    registration = kit.register_fixture('sample-plugin', root:, gem:, **plugin_manifest)
    expect(kit.register_fixture('sample-plugin', root: root.to_s, gem: gem.deep_dup, **plugin_manifest)).to equal(registration)
    expect(kit.register_fixture('sample-plugin', root:, **plugin_manifest)).to have_attributes(rejection_reason: include('already registered'))
    expect(kit.register_fixture('sample-plugin', root: root.parent, gem:, **plugin_manifest)).to have_attributes(rejection_reason: include('already registered'))
    expect(kit.register_fixture('sample-plugin', root:, gem: gem.merge(metadata: {}), **plugin_manifest)).to have_attributes(rejection_reason: include('already registered'))
    expect(kit.registration('sample-plugin')).to equal(registration)
  end

  it 'compares a repetition with the gem as it was, also when its metadata have changed since' do
    gem = plugin_gem
    kit.register_fixture('sample-plugin', root:, gem:, **plugin_manifest)
    gem[:metadata]['lalabase_plugin_data_use'] = 'stores_data'
    expect(kit.register_fixture('sample-plugin', root:, gem:, **plugin_manifest)).to have_attributes(rejection_reason: include('already registered'))
  end

  it 'says so where the directory does not exist' do
    expect { kit.register_fixture('sample-plugin', root: root.join('missing'), **plugin_manifest) }.to raise_error(ArgumentError, %r{/missing is no directory\z})
  end

  # A real plugin registers while Rails boots and is there before every example.
  describe 'beside a plugin that was there before', order: :defined do
    before(:context) do
      @there_before = registry.entries
      Lalabase::PluginApi.register('rake', **plugin_manifest('rake'))
    end

    after(:context) { registry.restore(@there_before) }

    it 'registers a fixture' do
      kit.register_fixture('sample-plugin', root:, **plugin_manifest)
      expect(registry.entries.map(&:id)).to include('rake', 'sample-plugin')
    end

    it 'leaves that plugin to the next example, and not the fixture' do
      expect(registry.entries.map(&:id)).to eq([*@there_before.map(&:id), 'rake'].sort)
    end
  end

  it 'puts things back also where an example has stubbed the application' do
    # What rspec-rails does after every example. The first time it loads the mailer, which asks the application.
    ActionMailer::Base.deliveries.clear
    allow(Rails).to receive(:application).and_raise('asked the application')
    expect { Rails.application }.to raise_error('asked the application')
  end

  # RSpec runs every `after` hook, also where a `before` hook has failed and the later ones never ran.
  it 'puts nothing back, and fails with nothing, where it has kept nothing' do
    remove_instance_variable(:@plugin_api_before)
  end

  describe 'between two examples', order: :defined do
    before(:context) { @before = [registry.entries, locale_paths.dup] }

    it 'keeps what the first one registers while it runs' do
      kit.register_fixture('sample-plugin', root:, **plugin_manifest)
      kit.register_fixture('other-plugin', root:, **plugin_manifest('other-plugin'))
      expect(registry.entries.size).to eq(@before.first.size + 2)
      expect(locale_paths).not_to eq(@before.last)
    end

    it 'leaves nothing of it to the next one' do
      expect([registry.entries, locale_paths]).to eq(@before)
      expect(kit.registration('sample-plugin')).to be_nil
    end
  end

  it 'is out of reach where nothing would be put back' do
    expect(@outside_an_example).to be_a(RuntimeError).and have_attributes(message: include('inside an example'))
  end

  # Some hooks run around those of the kit: before them nothing is kept yet, and after them
  # everything is put back already.
  describe 'in a hook around those of the kit' do
    out_of_reach = -> { be_a(RuntimeError).and(have_attributes(message: include('inside an example'))) }

    around do |example|
      @before_the_hooks = kit_or_error
      example.run
      expect(kit_or_error).to instance_exec(&out_of_reach)
    end

    it 'is out of reach before they have kept the registry, and after they have put it back' do
      expect(@before_the_hooks).to instance_exec(&out_of_reach)
      expect(kit_or_error).to be_a(Lalabase::PluginApi::TestKit)
    end
  end

  it 'raises where the environment is another one' do
    file = Rails.root.join('lib/lalabase/plugin_api/test_kit.rb').to_s
    %w[development production staging].each do |name|
      allow(Rails).to receive(:env).and_return(name.inquiry)
      expect { load file }.to raise_error(RuntimeError, /test environment/)
    end
    RSpec::Mocks.with_temporary_scope do
      hide_const('Rails')
      expect { load file }.to raise_error(RuntimeError, /test environment/)
    end
  end
end
