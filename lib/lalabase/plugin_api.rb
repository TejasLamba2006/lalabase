# frozen_string_literal: true

module Lalabase
  # The plugin API is under construction. There is no compatibility guarantee
  # until the changelog announces one.
  module PluginApi
    VERSION = '1.0'
    SUPPORTED_VERSIONS = [VERSION].freeze

    class Error < StandardError; end
    class OutOfContext < Error; end

    # Registers a plugin. `id` is the name of its gem, the manifest is plain data. A plugin
    # calls this inside `config.to_prepare`: a code reload empties the registry.
    #
    # Never raises, whatever the values are. A manifest that does not pass comes back as a
    # Registration with a reason, and Rails loads the gem and its locale files all the same.
    def self.register(id, **manifest)
      Internal::Registry.register(id, manifest) { |gem_name| Internal::Package.bundled(gem_name) }
    end
  end
end
