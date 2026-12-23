# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # The locale files that Lalabase, its gems and the plugins have registered, read as data.
      #
      # I18n is not asked. At the first `to_prepare` of a boot it knows neither the files of
      # Lalabase nor those of a plugin, so a question to it would have one answer then and another
      # one after a code reload. And for a key that exists in German only it answers in English as
      # well, with the German text.
      #
      # The registry keeps one of these objects. It remembers the top keys of a file, so the
      # files of the core and of the gems are read once, by the first plugin that needs them.
      class LocaleFiles
        # A file that holds no translations by language, or that is no YAML.
        class Unreadable < ::StandardError; end

        YAML_FILE = /\.ya?ml\z/i
        WORD = /[a-z][a-z0-9_]*/

        def self.yaml?(path) = YAML_FILE.match?(path)

        def initialize
          @top_keys = {}
        end

        # While Rails boots, the files stand in the configuration only. After that I18n has them
        # as well, together with what somebody added to it directly.
        #
        # Each path goes through the real name of its directory, so a file is found below the
        # directory of its plugin also where one of the two was written with a link.
        def registered
          config = Rails.application.config.i18n
          paths = [config.railties_load_path.map(&:existent), config.load_path, I18n.load_path].flatten
          paths.select { |path| ::File.file?(path) }.map { |path| ::File.join(::File.realpath(::File.dirname(path)), ::File.basename(path)) }.uniq
        end

        # The files below a directory, by their path in it, and the paths of all others.
        def split(root)
          directory = "#{::File.realpath(root)}/"
          own, others = registered.partition { |path| path.start_with?(directory) }
          [own.index_by { |path| path.delete_prefix(directory) }, others]
        end

        # The top keys a file creates, by language. A file that is no readable YAML is not run to
        # find out: every word in it counts, for no language in particular.
        def top_keys(path)
          @top_keys[path] ||= begin
            read(path).transform_values(&:keys)
          rescue Unreadable
            { nil => ::File.binread(path).scan(WORD).map(&:to_sym) }
          end
        end

        def creates?(path, key) = top_keys(path).each_value.any? { |keys| keys.include?(key) }

        # The translations of a YAML file by language.
        def read(path)
          raise Unreadable unless self.class.yaml?(path)

          tree = ::YAML.safe_load_file(path, aliases: true, symbolize_names: true, permitted_classes: [::Symbol])
          raise Unreadable, 'holds no translations by language' unless tree.is_a?(::Hash) && tree.values.all? { |texts| texts.nil? || texts.is_a?(::Hash) }

          tree.transform_values { |texts| texts || {} }
        rescue ::Psych::Exception => e
          raise Unreadable, "cannot be read as plain YAML: #{e.message.delete_prefix("(#{path}): ")}"
        end
      end
    end
  end
end
