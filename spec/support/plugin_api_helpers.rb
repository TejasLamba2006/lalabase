# frozen_string_literal: true

# What the specs of the plugin API share: the manifest and the directory of a fixture plugin.
module PluginApiHelpers
  # A manifest that every check accepts, with the changes an example makes to it.
  def plugin_manifest(id = 'sample-plugin', **changes)
    folder = id.tr('-', '_')
    {
      api: '~> 1.0',
      version: '0.1.0',
      name: :"#{folder}.name",
      description: :"#{folder}.description",
      data_use: :display_only,
      surfaces: { personal_overview: { partial: "#{folder}/overview", label: :"#{folder}.overview" } }
    }.merge(changes)
  end

  # The facts of a gem that fit this manifest.
  def plugin_gem(id = 'sample-plugin', **changes)
    { name: id, version: '0.1.0', metadata: { 'lalabase_plugin_api' => '~> 1.0', 'lalabase_plugin_data_use' => 'display_only' } }.merge(changes)
  end

  def sample_plugin_root = Rails.root.join('spec/fixtures/plugins/sample-plugin')

  # A directory of its own for one example: German and English for the plugin, and the files of
  # the example by their path. A file that is nil is left out.
  def plugin_directory(id = 'sample-plugin', **files)
    root = Pathname(Dir.mktmpdir('plugin'))
    (@plugin_directories ||= []) << root
    texts = { id.tr('-', '_') => { 'name' => 'Name', 'description' => 'Description', 'overview' => 'Overview' } }
    { 'config/locales/de.yml': { 'de' => texts }.to_yaml, 'config/locales/en.yml': { 'en' => texts }.to_yaml, **files }.compact.each do |path, content|
      file = root.join(path.to_s)
      file.dirname.mkpath
      file.binwrite(content)
    end
    root
  end

  # Runs the block as an example of its own: nothing it registers is there for the next one.
  def separately
    entries = Lalabase::PluginApi::Internal::Registry.entries
    locale_paths = Rails.application.config.i18n.railties_load_path
    registered = locale_paths.dup
    yield
  ensure
    Lalabase::PluginApi::Internal::Registry.restore(entries)
    locale_paths.replace(registered)
  end
end

RSpec.configure do |config|
  config.include PluginApiHelpers, file_path: %r{/spec/plugin_api/}
  config.after(file_path: %r{/spec/plugin_api/}) { @plugin_directories&.each(&:rmtree) }
end
