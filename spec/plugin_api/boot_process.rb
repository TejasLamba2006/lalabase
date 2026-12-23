# frozen_string_literal: true

# Boots Lalabase with plugins, reloads its code once and prints what came of the plugins, as one
# line of JSON. boot_spec.rb runs this file in a process of its own: a plugin has to be there
# before the application initializes, as a gem is. The arguments are pairs of an identifier and
# a directory.

require_relative '../../config/application'

plugins = ARGV.each_slice(2).to_h
prepared = []

plugins.each do |id, root|
  # What Bundler knows of a gem in the Gemfile.
  Gem.loaded_specs[id] = Gem::Specification.new(id, '0.1.0') do |gem|
    gem.metadata = { 'lalabase_plugin_api' => '~> 1.0', 'lalabase_plugin_data_use' => 'display_only' }
    gem.full_gem_path = root
  end

  # What the gem brings: an engine, whose locale files Rails registers while it boots.
  Object.const_set("#{id.underscore.camelize}Engine", Class.new(Rails::Engine) { config.root = root })
end

Rails.application.config.to_prepare do
  known = Lalabase::PluginApi::Internal::Registry.entries.map(&:id)
  results = plugins.to_h do |id, _|
    folder = id.underscore
    registration = Lalabase::PluginApi.register(
      id, api: '~> 1.0', version: '0.1.0', name: :"#{folder}.name", description: :"#{folder}.description", data_use: :display_only,
          surfaces: { personal_overview: { partial: "#{folder}/overview", label: :"#{folder}.overview" } }
    )
    [id, registration.accepted? ? 'accepted' : registration.rejection_reason]
  end
  prepared << { known:, results:, locale_files: I18n.load_path.size, order: Lalabase::PluginApi::Internal::LocaleFiles.new.registered }
end

# As in development. A server boots in the same order and never reloads.
Rails.application.config.before_initialize { Rails.application.config.enable_reloading = true }

require_relative '../../config/environment'

booted = { locale_files: I18n.load_path.size, order: I18n.load_path.flatten.map { |path| File.expand_path(path) }, known: Lalabase::PluginApi::Internal::Registry.entries.map(&:id) }
Rails.application.reloader.reload!
Rails.application.eager_load!
puts({ prepared:, booted:, test_kit: Lalabase::PluginApi.const_defined?(:TestKit, false) }.to_json)
