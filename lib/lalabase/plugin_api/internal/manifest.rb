# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # What a manifest may say, and the checks that need nothing but the manifest. The
      # fingerprint of the API is built from these constants.
      class Manifest
        REQUIRED = { api: ::String, version: ::String, name: ::Symbol, description: ::Symbol, data_use: ::Symbol, surfaces: ::Hash }.freeze
        OPTIONAL = { assets: ::Hash, experimental: ::Hash }.freeze

        # The places where a plugin can show something. A closed list: a misspelled surface
        # would show nothing, and nobody would see why.
        SURFACES = %i[personal_overview organisation_dashboard].freeze
        SURFACE = { partial: ::String, label: ::Symbol }.freeze

        ASSETS = { stylesheets: ::Array, controllers: ::Hash, modules: ::Hash }.freeze

        DATA_USES = %i[display_only stores_data external_transfer].freeze
        ACCEPTED_DATA_USES = %i[display_only].freeze

        # Hints without a promise: accepted, and read by nothing yet.
        EXPERIMENTAL = { surfaces: %i[full_row deferred].freeze }.freeze

        # The metadata of the gemspec that repeats a key of the manifest, so that a plugin can be
        # judged before its code is loaded.
        GEMSPEC_METADATA = { api: 'lalabase_plugin_api', data_use: 'lalabase_plugin_data_use' }.freeze

        # `data` is a PlainCopy, so its values answer like any string, symbol, hash or list.
        def initialize(names, data)
          @names = names
          @data = data
        end

        # The copy of a manifest with thousands of keys is no table any more.
        def check_size = check_type('the manifest', @data, ::Hash)

        def check_api_version
          range = @data[:api]
          return unless range.is_a?(::String) && range.present?

          requirement = ::Gem::Requirement.new(range)
          return if SUPPORTED_VERSIONS.any? { |version| requirement.satisfied_by?(::Gem::Version.new(version)) }

          reject :api_unsupported, "needs plugin API #{range}, Lalabase offers #{SUPPORTED_VERSIONS.join(' and ')}"
        rescue ::Gem::Requirement::BadRequirementError
          reject :api_unreadable, "api: #{show(range)} is no version range that RubyGems can read"
        end

        def check_keys_and_types
          check_table(nil, @data, REQUIRED, OPTIONAL)
        end

        def check_data_use
          data_use = @data[:data_use]
          reject :data_use_unknown, "data_use: #{show(data_use)} is not known, there are #{list(DATA_USES)}" unless DATA_USES.include?(data_use)
          return if ACCEPTED_DATA_USES.include?(data_use)

          reject :data_use_not_accepted, "data_use: this version of Lalabase does not accept #{data_use}, only #{list(ACCEPTED_DATA_USES)}"
        end

        def check_surfaces
          surfaces = @data[:surfaces]
          reject :no_surface, "surfaces: names none, there are #{list(SURFACES)}" if surfaces.empty?
          surfaces.each do |surface, entry|
            reject :unknown_surface, "surfaces: #{show(surface)} is not known, there are #{list(SURFACES)}" unless SURFACES.include?(surface)
            check_type("surfaces.#{surface}", entry, ::Hash)
            check_table("surfaces.#{surface}", entry, SURFACE)
          end
        end

        def assets = @data.fetch(:assets, {})

        # The translation keys by the field that names them.
        def translation_keys
          labels = @data[:surfaces].to_h { |surface, entry| ["surfaces.#{surface}.label", entry[:label]] }
          { 'name' => @data[:name], 'description' => @data[:description], **labels }
        end

        def check_translation_keys
          translation_keys.each do |field, key|
            next if @names.translation_key.match?(key)

            reject :translation_key_outside_root, "#{field}: #{show(key)} must be a key that begins with #{@names.translation_root}."
          end
        end

        # Only the names. The files behind them are a question to the plugin's directory.
        def check_asset_names
          check_table('assets', assets, {}, ASSETS)
          assets.fetch(:stylesheets, []).each { |file| check_file('assets.stylesheets', file) }
          assets.fetch(:controllers, {}).each { |identifier, file| check_controller(identifier, file) }
          assets.fetch(:modules, {}).each { |name, file| check_module(name, file) }
        end

        # What stands under `experimental:` and is not known: the paths of the keys.
        def unknown_hints
          @data.fetch(:experimental, {}).flat_map do |key, value|
            known = EXPERIMENTAL.fetch(key, nil)
            next key_path(key) unless known && value.is_a?(::Hash)

            value.flat_map { |surface, hints| unknown_hints_of(key_path(key, surface), surface, hints, known) }
          end
        end

        private

        def unknown_hints_of(path, surface, hints, known)
          return path unless SURFACES.include?(surface) && hints.is_a?(::Hash)

          (hints.keys - known).map { |hint| key_path(path, hint) }
        end

        def check_controller(identifier, file)
          check_type('assets.controllers', identifier, ::String)
          check_file('assets.controllers', file)
          return if @names.controller_identifier.match?(identifier)

          reject :controller_identifier_invalid, "assets.controllers: #{show(identifier)} must be #{@names.id} or #{@names.id}--<name>"
        end

        def check_module(name, file)
          check_type('assets.modules', name, ::String)
          check_file('assets.modules', file)
          return if @names.in_folder?(name)

          reject :module_name_invalid, "assets.modules: #{show(name)} must begin with #{@names.folder}/"
        end

        def check_file(path, file)
          check_type(path, file, ::String)
          return if @names.in_folder?(file)

          reject :asset_outside_folder, "#{path}: #{show(file)} must begin with #{@names.folder}/ and stay in that folder"
        end

        # An unknown key before a missing one: whoever writes `surface:` lacks `surfaces:` for
        # that reason.
        def check_table(path, table, required, optional = {})
          types = required.merge(optional)
          name = path || 'the manifest'
          unknown = table.keys - types.keys
          reject :unknown_key, "#{name} has the unknown key #{show(unknown.first)}, there are #{list(types.keys)}" unless unknown.empty?
          missing = required.keys - table.keys
          reject :missing_key, "#{name} lacks #{list(missing)}" unless missing.empty?
          table.each { |key, value| check_type(key_path(*path, key), value, types.fetch(key)) }
        end

        def check_type(path, value, type)
          return if value.is_a?(type) && !(type == ::String && value.blank?)

          reject :wrong_type, "#{path}: must be a #{'non-empty ' if type == ::String}#{type}, not #{show(value)}"
        end

        def key_path(*keys) = keys.map { |key| key.is_a?(::Symbol) || key.is_a?(::String) ? key : show(key) }.join('.')

        def list(names) = names.join(', ')

        def show(value) = Wording.show(value)

        def reject(code, reason) = raise(Rejection.new(code, reason))
      end
    end
  end
end
