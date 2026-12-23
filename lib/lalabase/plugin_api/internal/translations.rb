# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Checks the translations of a plugin on its locale files. They may create one top key, the
      # root of the plugin, and nobody else may create it: otherwise a plugin changes a text of
      # the core or of another plugin, or gets theirs under its own keys.
      class Translations
        LANGUAGES = { de: 'German', en: 'English' }.freeze

        def initialize(names, root, locale_files)
          @names = names
          @root = root
          @locale_files = locale_files
        end

        # `keys` are the translation keys of the manifest, by the field that names them.
        def check(keys)
          own, others = @locale_files.split(@root)
          texts = own.map { |name, path| read(name, path) }.reduce({}, :deep_merge)
          check_root(others)
          keys.each { |field, key| check_text(field, key, texts) }
        end

        private

        def top_key = @names.translation_root.to_sym

        def read(name, path)
          reject :locale_file_not_yaml, "translations: #{name} is not read, a plugin brings YAML files only" unless LocaleFiles.yaml?(path)

          @locale_files.read(path).each do |language, texts|
            next if texts.keys == [top_key]

            found = Wording.few(texts.keys.excluding(top_key).map { |key| Wording.show(key) }).presence || 'none'
            reject :translation_outside_root, "translations: the only key below #{language} in #{name} must be #{top_key}, there is #{found}"
          end
        rescue LocaleFiles::Unreadable => e
          reject :locale_file_unreadable, "translations: #{name} #{e.message}"
        end

        def check_root(others)
          taken = others.find { |path| @locale_files.creates?(path, top_key) }
          reject :translation_root_taken, "translations: the top key #{top_key} is taken by #{place(taken)}" if taken
        end

        # How a reason names a file outside the plugin: in a gem with the directory of the gem, in
        # Lalabase by its path there.
        def place(path)
          path = ::File.realpath(path)
          gems = ::Gem.loaded_specs.each_value.map(&:full_gem_path).select { |directory| ::File.directory?(directory) }
          gem = gems.map { |directory| ::File.realpath(directory) }.find { |directory| path.start_with?("#{directory}/") }
          return path.delete_prefix("#{::File.dirname(gem)}/") if gem

          inside = ::Pathname.new(path).relative_path_from(Rails.root).to_s
          inside.start_with?('../') ? ::File.basename(path) : inside
        end

        # Follows the key as I18n does: a part such as `1` is a number where the file has one.
        def check_text(field, key, texts)
          path = I18n.normalize_keys(nil, key, nil, '.')
          missing = LANGUAGES.reject do |language, _|
            text = path.reduce(texts[language]) { |node, part| node.fetch(part) { node[part.to_s.to_sym] } if node.is_a?(::Hash) }
            text.is_a?(::String) && text.present?
          end
          reject :translation_missing, "#{field}: #{key} has no text in #{missing.values.join(' and ')}" if missing.any?
        end

        def reject(code, reason) = raise(Rejection.new(code, reason))
      end
    end
  end
end
