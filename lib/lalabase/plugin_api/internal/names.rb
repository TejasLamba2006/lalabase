# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Every name a plugin derives from its identifier, for `sample-plugin`:
      #
      #   sample_plugin           the one top key of its translations, and the folder of its assets
      #   sample_plugin/chart     an import name, or a file in that folder
      #   sample-plugin           the identifier of its Stimulus controller
      #   sample-plugin--legend   the identifier of a further one
      #
      # Whoever needs such a name asks here. No second place builds one.
      class Names
        ID = /\A[a-z][a-z0-9]*(-[a-z0-9]+)*\z/

        def self.id?(value) = value.is_a?(::String) && ID.match?(value)

        attr_reader :id, :folder

        def initialize(id)
          @id = id
          @folder = id.tr('-', '_')
        end

        def translation_root = folder

        # A key below that top key.
        def translation_key = /\A#{translation_root}(\.[^.]+)+\z/

        def controller_identifier = /\A#{id}(--[a-z0-9]+(-[a-z0-9]+)*)?\z/

        # A path that stays in the folder: no `..`, no second spelling of the same path.
        def in_folder?(path)
          path.start_with?("#{folder}/") && ::Pathname.new(path).cleanpath.to_s == path
        end
      end
    end
  end
end
