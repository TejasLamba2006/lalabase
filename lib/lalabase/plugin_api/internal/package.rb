# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Where a plugin comes from: its directory, and the version and the metadata of its gem.
      # Only a fixture of the test kit can have a directory alone.
      Package = ::Data.define(:root, :version, :metadata) do
        # The gem of that name in the bundle, or nil. Bundler lists every gem of the bundle
        # there, also one that nobody requires and one from a path.
        def self.bundled(name)
          gem = ::Gem.loaded_specs[name]
          new(root: gem.full_gem_path, version: gem.version, metadata: gem.metadata) if gem
        end

        # The metadata are copied: a gemspec is Ruby, so they can hold any object, and a hash that
        # is changed later must not change what a repetition is compared with.
        def initialize(root:, version: nil, metadata: nil) = super(root:, version:, metadata: PlainCopy.call(metadata))

        def gem? = !version.nil?

        # What the gemspec says under this name of its metadata, or nil.
        def announced(name) = (metadata[name] if metadata.is_a?(::Hash))
      end
    end
  end
end
