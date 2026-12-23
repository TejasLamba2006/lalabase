# frozen_string_literal: true

# The entrance of the test kit: with it a spec registers a plugin that is no gem of the bundle.
#
#   require 'lalabase/plugin_api/test_kit'
#
#   kit.register_fixture('sample-plugin', root: '...', api: '~> 1.0', ...)
#   kit.registration('sample-plugin').accepted?
#
# Only that line loads this file. The autoloader leaves it out (config/application.rb), so a
# server never has its constant.
raise 'The plugin test kit loads in the test environment only' unless defined?(Rails) && Rails.env.test?

require 'rspec/core'

module Lalabase
  module PluginApi
    # What an example calls `kit`.
    class TestKit
      # Registers the plugin in the directory `root` through the code of PluginApi.register.
      # Without `gem:` the three checks that need a gem are left out. With
      # `gem: { name:, version:, metadata: }` they run against these values, as if the bundle
      # had that one gem.
      def register_fixture(id, root:, gem: nil, **manifest)
        root = File.expand_path(root)
        raise ArgumentError, "#{root} is no directory" unless File.directory?(root)

        packages = gem ? bundle(root, **gem) : Hash.new(Internal::Package.new(root:))
        # What the engine of a real plugin does while Rails boots.
        Rails.application.config.i18n.railties_load_path << Rails::Engine::Configuration.new(root).paths['config/locales']
        Internal::Registry.register(id, manifest) { |plugin_id| packages[plugin_id] }
      end

      # The Registration of a plugin, or nil.
      def registration(plugin_id)
        Internal::Registry.entry(plugin_id)&.registration
      end

      private

      def bundle(root, name:, version:, metadata:)
        { name => Internal::Package.new(root:, version: Gem::Version.new(version), metadata:) }
      end
    end
  end
end

RSpec.configure do |config|
  config.include(Module.new do
    # Between the two hooks below, and nowhere else: not in a hook of a whole group, and not in
    # an around hook outside of `example.run`.
    def kit
      raise 'kit works inside an example: only there the registry is put back afterwards' unless @plugin_api_before

      Lalabase::PluginApi::TestKit.new
    end
  end)

  # The registry belongs to the process: a fixture that stayed would be in every later example.
  # Not an around hook, which would stand in the backtrace of every other spec of the process.
  config.before do
    locale_paths = Rails.application.config.i18n.railties_load_path
    @plugin_api_before = [Lalabase::PluginApi::Internal::Registry.entries, locale_paths, locale_paths.dup]
  end

  config.after do
    next unless @plugin_api_before

    entries, locale_paths, registered = @plugin_api_before
    @plugin_api_before = nil
    Lalabase::PluginApi::Internal::Registry.restore(entries)
    locale_paths.replace(registered)
  end
end
