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
      # The registry keeps one of these objects. It remembers the top keys of a file until the file
      # changes, so those of the core and of the gems are read once, by the first plugin that needs
      # them.
      class LocaleFiles
        # A file that holds no translations by language, or that is no YAML.
        class Unreadable < ::StandardError; end

        YAML_FILE = /\.ya?ml\z/i
        WORD = /[a-z][a-z0-9_]*/

        def self.yaml?(path) = YAML_FILE.match?(path)

        def initialize
          @top_keys = {}
        end

        # The files in the order in which I18n reads them. Of two texts for one key the last one
        # counts. While Rails boots, I18n has only what somebody added to it directly and will read
        # the files of the configuration after that. Later it has them all.
        def registered
          config = Rails.application.config.i18n
          known = existing(I18n.load_path)
          configured = existing([config.railties_load_path.map(&:existent), config.load_path])
          (configured - known).empty? ? known : known + configured
        end

        # The files below a directory, each with its path in it, and the paths of all others.
        def split(root)
          names = ::Hash.new { |known, folder| known[folder] = name_below(root, folder) || name_below(root, ::File.realpath(folder)) }
          own, others = registered.partition { |path| names[::File.dirname(path)] }
          [own.map { |path| [names[::File.dirname(path)].join(::File.basename(path)).to_s, path] }, others.uniq]
        end

        # The top keys a file creates, by language. A file that is no readable YAML is not run to
        # find out: every word in it counts, for no language in particular.
        def top_keys(path)
          @top_keys[[path, ::File.mtime(path)]] ||= begin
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

        private

        def existing(paths) = paths.flatten.map { |path| ::File.expand_path(path) }.select { |path| ::File.file?(path) }

        # A folder lies below a directory when its path goes through it, by whatever name. A
        # plugin can lie behind a link, and a folder in it can be one: Rails loads the files there
        # as files of the plugin.
        def name_below(root, folder)
          path = ::Pathname.new(folder)
          directory = path.ascend.find { |parent| ::File.identical?(parent, root) }
          path.relative_path_from(directory) if directory
        end
      end
    end
  end
end
