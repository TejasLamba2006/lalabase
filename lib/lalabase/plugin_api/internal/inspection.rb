# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Checks one registration. The first violation raises a Rejection and ends it.
      class Inspection
        def initialize(id:, manifest:, package:, locale_files:)
          @id = id
          @data = manifest
          @package = package
          @locale_files = locale_files
        end

        # The order of the checks, here and nowhere else. The version range comes before the
        # keys: a plugin written for a later version should read that, and not which of its keys
        # this version does not know. What only needs the manifest comes before anything that
        # reads a file.
        #
        # Returns the warnings, which only an accepted plugin has.
        def call
          check_identifier
          manifest.check_size
          manifest.check_api_version
          manifest.check_keys_and_types
          manifest.check_data_use
          manifest.check_surfaces
          manifest.check_translation_keys
          manifest.check_asset_names
          check_gem
          Translations.new(names, @package.root, @locale_files).check(manifest.translation_keys)
          AssetFiles.new(names, @package.root).check(manifest.assets)
          warnings.freeze
        end

        private

        def names = @names ||= Names.new(@id)

        def manifest = @manifest ||= Manifest.new(names, @data)

        def check_identifier
          return if Names.id?(@id)

          raise Rejection.new(:invalid_identifier, "#{Wording.show(@id)} is no identifier: it must be the name of the gem, in lowercase letters, digits and single hyphens")
        end

        def check_gem
          raise Rejection.new(:not_in_bundle, "no gem in the bundle is named #{@id}") unless @package
          return unless @package.gem?

          compare_with_gemspec(:api, :gemspec_api_differs) { |announced, range| same_range?(announced, range) }
          compare_with_gemspec(:data_use, :gemspec_data_use_differs) { |announced, data_use| announced == data_use.to_s }
        end

        # Metadata that is missing differs as well.
        def compare_with_gemspec(key, code)
          name = Manifest::GEMSPEC_METADATA.fetch(key)
          announced = @package.announced(name)
          raise Rejection.new(code, "#{key}: #{name} in the gemspec must be a String, not #{Wording.show(announced)}") unless announced.nil? || announced.is_a?(::String)
          return if announced && yield(announced, @data[key])

          raise Rejection.new(code, "#{key}: the manifest says #{Wording.show(@data[key])}, #{name} in the gemspec says #{announced ? Wording.show(announced) : 'nothing'}")
        end

        # As RubyGems reads them: '~>1.0' is '~> 1.0'.
        def same_range?(one, other)
          ::Gem::Requirement.new(one) == ::Gem::Requirement.new(other)
        rescue ::ArgumentError
          false
        end

        def warnings
          [version_warning, hint_warning].compact
        end

        def version_warning
          return if !@package.gem? || same_version?

          Warning.new(code: :gem_version_differs, text: "version: the manifest says #{Wording.show(@data[:version])}, the gem is #{@package.version}")
        end

        def same_version?
          ::Gem::Version.correct?(@data[:version]) && ::Gem::Version.new(@data[:version]) == @package.version
        end

        def hint_warning
          hints = manifest.unknown_hints
          Warning.new(code: :unknown_experimental_keys, text: "experimental: ignores the unknown #{Wording.few(hints)}") if hints.any?
        end
      end
    end
  end
end
