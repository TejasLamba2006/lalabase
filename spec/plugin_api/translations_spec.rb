# frozen_string_literal: true

require 'rails_helper'
require 'lalabase/plugin_api/test_kit'

# The translations of a plugin. Registration reads files and never asks I18n: at the first
# `to_prepare` of a boot I18n has none of them yet (boot_spec.rb), and a key that exists in
# German only would count as English there, because the core falls back to German.
RSpec.describe Lalabase::PluginApi, 'translations', :ci_guard do
  def registry = Lalabase::PluginApi::Internal::Registry

  def register(root, id = 'sample-plugin', **changes) = kit.register_fixture(id, root:, **plugin_manifest(id, **changes))

  def expect_rejected(registration, code, *words, id: 'sample-plugin')
    expect(registration.accepted?).to be(false)
    expect(registration.rejection_reason).to include(*words)
    expect(registration.rejection_reason).not_to include(Dir.tmpdir, Rails.root.to_s, '/private/')
    expect(registry.entry(id).code).to eq(code)
  end

  def yaml(language, **texts) = { language.to_s => { 'sample_plugin' => texts.stringify_keys } }.to_yaml

  # What an engine does that names a folder with locale files.
  def add_locale_folder(root, name) = Rails.application.config.i18n.railties_load_path << Rails::Paths::Root.new(root.to_s).add(name, glob: '*.yml')

  # What I18n finds once it has read these files, one after the other.
  def i18n_finds(paths, key = 'sample_plugin.name', language = :de)
    backend = I18n::Backend::Simple.new
    backend.load_translations(paths.map(&:to_s))
    backend.exists?(language, key) && backend.translate(language, key)
  end

  # The locale files of a plugin in the order in which its engine registers them.
  def engine_files(root) = Rails::Engine::Configuration.new(root.to_s).paths['config/locales'].existent

  let(:texts) { { name: 'Name', description: 'Description', overview: 'Overview' } }

  it 'accepts German and English in one file or in several' do
    both = { 'de' => { 'sample_plugin' => { 'name' => 'Name' } }, 'en' => { 'sample_plugin' => { 'name' => 'Name' } } }.to_yaml
    root = plugin_directory('config/locales/de.yml': yaml(:de, **texts.except(:name)), 'config/locales/en.yml': yaml(:en, **texts.except(:name)),
                            'config/locales/names/both.yml': both, 'config/locales/fr.yml': yaml(:fr, name: 'Nom'))
    expect(register(root)).to have_attributes(accepted?: true, rejection_reason: nil)
  end

  it 'reads a YAML file by either ending, in small or in capital letters' do
    %w[DE.YML de.yaml De.Yaml].each do |file|
      separately do
        root = plugin_directory('config/locales/de.yml': nil, "config/locales/#{file}": yaml(:de, **texts))
        Rails.application.config.i18n.railties_load_path << Rails::Paths::Root.new(root.to_s).add('config/locales', glob: '*')
        expect(register(root)).to have_attributes(accepted?: true, rejection_reason: nil)
      end
    end
  end

  it 'reads YAML with anchors, symbols and a byte order mark, as I18n does' do
    german = <<~YAML
      :de:
        sample_plugin:
          <<: &texts
            :name: "Name"
            description: "Description"
          overview: "Overview"
          copy: *texts
          order:
            - :year
            - :month
    YAML
    root = plugin_directory('config/locales/de.yml': "\uFEFF#{german}")
    expect(i18n_finds(engine_files(root))).to eq('Name')
    expect(register(root).rejection_reason).to be_nil
  end

  describe 'a text that several files have' do
    # The first file lies in a folder of its own: the order is that of the files, not of the folders.
    { 'is there when the last one has it' => ['', 'Name'], 'is missing when the last one has none' => ['Name', ''] }.each do |title, (first, last)|
      it title do
        root = plugin_directory('config/locales/de.yml': yaml(:de, **texts.except(:name)), 'config/locales/names/de.yml': yaml(:de, name: first), 'config/locales/other.yml': yaml(:de, name: last))
        expect(engine_files(root).map { |path| File.basename(path) }).to eq(%w[de.yml en.yml de.yml other.yml])
        expect(i18n_finds(engine_files(root))).to eq(last)
        expect(register(root).accepted?).to be(last.present?)
      end
    end

    it 'counts behind the files that I18n has already, as long as it lacks those of the configuration' do
      { '' => 'Name', 'Name' => '' }.each do |direct, engine|
        root = plugin_directory('config/locales/de.yml': yaml(:de, **texts, name: engine), 'more/de.yml': yaml(:de, name: direct))
        allow(I18n).to receive(:load_path).and_return([root.join('more/de.yml').to_s])
        separately { expect(register(root).accepted?).to be(engine.present?) }
      end
    end

    it 'counts in the order of I18n as soon as that has all files' do
      { '' => 'Name', 'Name' => '' }.each do |first, last|
        root = plugin_directory('config/locales/de.yml': yaml(:de, **texts, name: last), 'config/locales/names/de.yml': yaml(:de, name: first))
        allow(I18n).to receive(:load_path).and_return([*Lalabase::PluginApi::Internal::LocaleFiles.new.registered, *engine_files(root).reverse])
        separately { expect(register(root).accepted?).to be(last.present?) }
      end
    end
  end

  describe 'the texts of the manifest' do
    { name: 'name', description: 'description', overview: 'surfaces.personal_overview.label' }.each do |key, field|
      { en: 'English', de: 'German' }.each do |language, missing|
        it "needs #{field} in #{missing}, the other language is not enough" do
          registration = register(plugin_directory("config/locales/#{language}.yml": yaml(language, **texts.except(key))))
          expect_rejected(registration, :translation_missing, field)
          expect(registration.rejection_reason).to eq("#{field}: sample_plugin.#{key} has no text in #{missing}")
        end
      end

      it "names both languages where neither has #{field}" do
        root = plugin_directory('config/locales/en.yml': yaml(:en, **texts.except(key)), 'config/locales/de.yml': yaml(:de, **texts.except(key)))
        expect_rejected(register(root), :translation_missing, field, "sample_plugin.#{key} has no text in German and English")
      end
    end

    [nil, '', ' ', { 'one' => 'Name' }, ['Name'], 5, true, :'sample_plugin.overview'].each do |value|
      it "takes #{value.inspect} for no text" do
        expect_rejected(register(plugin_directory('config/locales/en.yml': yaml(:en, **texts, name: value))), :translation_missing, 'sample_plugin.name', 'English')
      end
    end

    it 'needs a key below the root of the plugin' do
      %i[views.common.name sample_plugin sample_plugin. sample_plugins.name name sample.plugin .sample_plugin.name].each do |key|
        separately { expect_rejected(register(sample_plugin_root, name: key), :translation_key_outside_root, "name: #{key.inspect} must be a key that begins with sample_plugin.") }
      end
      expect_rejected(register(sample_plugin_root, surfaces: { personal_overview: { partial: 'x', label: :'views.common.name' } }), :translation_key_outside_root, 'surfaces.personal_overview.label')
    end

    it 'finds a text where I18n finds it, also below a key that YAML reads as a number' do
      { 1 => { '1' => true, '01' => false }, '1' => { '1' => true }, true => { 'true' => true, 'yes' => false }, 'last' => { 'last' => true, 'Last' => false } }.each do |written, keys|
        both = %i[de en].index_with { |language| yaml(language, **texts, steps: { written => 'Step' }) }
        root = plugin_directory('config/locales/de.yml': both[:de], 'config/locales/en.yml': both[:en])
        backend = I18n::Backend::Simple.new.tap { |simple| simple.load_translations(root.join('config/locales/en.yml').to_s) }
        keys.each do |key, found|
          separately { expect(register(root, name: :"sample_plugin.steps.#{key}").accepted?).to be(found), "#{written.inspect} by #{key}" }
          expect(backend.exists?(:en, "sample_plugin.steps.#{key}")).to be(found)
        end
      end
    end

    it 'finds no text where a key goes on below one' do
      expect_rejected(register(sample_plugin_root, name: :'sample_plugin.name.first'), :translation_missing, 'sample_plugin.name.first')
    end

    it 'needs a locale file at all' do
      expect_rejected(register(plugin_directory('config/locales/de.yml': nil, 'config/locales/en.yml': nil)), :translation_missing, 'German and English')
    end
  end

  describe 'the locale files of the plugin' do
    it 'create one top key and no other, in any language' do
      foreign = { 'views' => { 'common' => { 'save' => 'Changed' } }, true => 'x' }
      { { 'de' => { 'sample_plugin' => {}, **foreign } } => 'de, :views, true', { 'fr' => foreign } => 'fr, :views, true', { 'de' => { 'sample_plugin' => { 'name' => 'Name' } }, 'en' => foreign } => 'en, :views, true',
        { 'fr' => {} } => 'fr, none', { 'fr' => nil } => 'fr, none' }.each do |content, words|
        language, found = words.split(', ', 2)
        root = plugin_directory('config/locales/more.yml': content.to_yaml)
        separately { expect_rejected(register(root), :translation_outside_root, "the only key below #{language} in config/locales/more.yml must be sample_plugin, there is #{found}") }
      end
    end

    it 'name the first top keys that are too much and count the rest' do
      keys = (1..3_000).to_h { |number| ["key#{number}", {}] }
      root = plugin_directory('config/locales/more.yml': { 'de' => { 'sample_plugin' => {}, **keys } }.to_yaml)
      expect_rejected(register(root), :translation_outside_root, 'must be sample_plugin, there is :key1, :key2, :key3, :key4, :key5 and 2995 more')
      expect(registry.entry('sample-plugin').registration.rejection_reason).to end_with('2995 more')
    end

    it 'name the top key that is too much' do
      root = plugin_directory('config/locales/more.yml': { 'de' => { 'sample_plugin' => {}, 'helpers' => {} } }.to_yaml)
      expect_rejected(register(root), :translation_outside_root, 'helpers', 'below de')
    end

    it 'are YAML: a Ruby file is rejected and never run' do
      root = plugin_directory('config/locales/more.rb': "raise 'this file was run'")
      expect_rejected(register(root), :locale_file_not_yaml, 'translations: config/locales/more.rb is not read, a plugin brings YAML files only')
    end

    it 'can be read' do
      { '' => 'holds no translations by language', "- de\n" => 'holds no translations by language', "de: {}\nen: sample_plugin\n" => 'holds no translations by language',
        "de:\n  sample_plugin: [1" => 'cannot be read as plain YAML: did not find', "de:\n  sample_plugin: *missing\n" => 'cannot be read as plain YAML: An alias',
        "de:\n  sample_plugin:\n    name: !ruby/object:Object {}\n" => 'cannot be read as plain YAML: Tried to load', "de:\n  sample_plugin: &itself\n    more: *itself\n" => 'holds a table that contains itself',
        "de:\n  sample_plugin: {}\n".encode('UTF-16').b => 'cannot be read as plain YAML: ' }.each do |content, words|
        separately { expect_rejected(register(plugin_directory('config/locales/a b/menü/more.yml': content)), :locale_file_unreadable, "translations: config/locales/a b/menü/more.yml #{words}") }
      end
    end
  end

  # Where Bootsnap has kept a file, I18n finds another one of the two than where it parses the file.
  describe 'a key that stands in a file as text and as a symbol' do
    let(:own) { '{ sample_plugin: { name: "Name", description: "Description", overview: "Overview" } }' }
    let(:foreign) { '{ views: { common: { save: "Changed" } } }' }

    it 'is a reason to reject the plugin, whatever stands below the two' do
      { "de:\n:de: #{foreign}\nde: #{own}\n" => ':de', "de: #{own}\n:de: #{own}\n" => ':de', "de:\n  sample_plugin: { name: 'Name' }\n  :sample_plugin: { name: '' }\n" => ':sample_plugin',
        "de:\n  sample_plugin:\n    name: Name\n    :name: ''\n" => ':name', "de:\n  sample_plugin:\n    steps:\n      <<:\n        :first: One\n      first: Two\n" => ':first' }.each do |content, key|
        root = plugin_directory('config/locales/more.yml': content)
        separately { expect_rejected(register(root), :locale_file_unreadable, "translations: config/locales/more.yml has the key #{key} twice, as text and as a symbol") }
      end
    end

    # Parsed with symbols at once, the last `de` counts and the file creates the root of the
    # plugin. With the symbols made afterwards, `:de` counts and it does not.
    it 'counts for everything in the file where that is outside of the plugin' do
      other = plugin_directory('unused', 'more/de.yml': "de:\n:de: #{foreign}\nde: #{own}\n")
      content = other.join('more/de.yml').read
      expect(YAML.unsafe_load(content, symbolize_names: true).dig(:de, :sample_plugin, :name)).to eq('Name')
      expect(YAML.unsafe_load(content).deep_symbolize_keys.dig(:de, :sample_plugin)).to be_nil
      add_locale_folder(other, 'more')
      expect_rejected(register(sample_plugin_root), :translation_root_taken, 'sample_plugin is taken by de.yml')
    end
  end

  # Such a file is small and names more tables than any computer has room for.
  it 'reads a table once that a file names in many places' do
    levels = (1..60).map { |level| "    level#{level}: &level#{level} { one: *level#{level - 1}, two: *level#{level - 1} }\n" }
    root = plugin_directory('config/locales/more.yml': "de:\n  sample_plugin:\n    level0: &level0 { text: 'Text' }\n#{levels.join}")
    expect(Timeout.timeout(20) { register(root) }).to have_attributes(rejection_reason: nil)
  end

  describe 'the root of the plugin' do
    it 'is no top key of the core, whose file is named' do
      expect_rejected(register(plugin_directory('views'), 'views'), :translation_root_taken, 'translations: the top key views is taken by config/locales/', id: 'views')
    end

    it 'is no top key of a gem, whose file is named with the gem' do
      expect_rejected(register(plugin_directory('valvat'), 'valvat'), :translation_root_taken, "valvat is taken by #{File.basename(Gem.loaded_specs['valvat'].full_gem_path)}/lib/", id: 'valvat')
    end

    it 'is no top key of a gem that is known, or has registered its file, by a link, and a gem without a directory is passed over' do
      gem = plugin_directory
      link = plugin_directory('unused').join('link').tap { |path| path.make_symlink(gem) }
      gone = Gem::Specification.new('gone', '1.0')
      [[gem, gem], [link, gem], [gem, link]].each_with_index do |(known_as, registered_as), number|
        separately do
          other = Gem::Specification.new('other', '1.0') { |specification| specification.full_gem_path = known_as.to_s }
          allow(Gem).to receive(:loaded_specs).and_return([['gone', gone], ['other', other]].rotate(number).to_h)
          add_locale_folder(registered_as, 'config/locales')
          expect_rejected(register(sample_plugin_root), :translation_root_taken, "sample_plugin is taken by #{gem.basename}/config/locales/")
        end
      end
    end

    it 'is not the root of another plugin, and the first one stays accepted' do
      first = register(sample_plugin_root)
      second = plugin_directory('other-plugin', 'config/locales/more.yml': yaml(:de, name: 'Changed'))
      expect_rejected(register(second, 'other-plugin'), :translation_outside_root, 'sample_plugin', id: 'other-plugin')
      expect(first).to have_attributes(accepted?: true)
      expect(kit.registration('sample-plugin')).to equal(first)
    end

    it 'is taken as well by the files of a plugin that was rejected: they are loaded all the same' do
      others = { 'de' => { 'other_plugin' => {} }, 'en' => { 'other_plugin' => {}, 'sample_plugin' => {} } }.to_yaml
      [*%i[de en fr].map { |language| yaml(language, name: 'Changed') }, others].each do |content|
        separately do
          register(plugin_directory('other-plugin', 'config/locales/more.yml': content), 'other-plugin')
          expect_rejected(register(sample_plugin_root), :translation_root_taken, 'sample_plugin is taken by more.yml')
        end
      end
    end

    it 'is taken by a file outside, whether it is the first or the last of all' do
      other = plugin_directory('unused', 'more/de.yml': yaml(:de, name: 'Changed'))
      %i[unshift push].each do |place|
        separately do
          Rails.application.config.i18n.railties_load_path.public_send(place, Rails::Paths::Root.new(other.to_s).add('more', glob: '*.yml'))
          expect_rejected(register(sample_plugin_root), :translation_root_taken, 'sample_plugin is taken by de.yml')
        end
      end
    end

    it 'may be a word that begins like another, also in a directory beside the other' do
      folder = plugin_directory('unused')
      roots = %w[sample sample-plugin].index_with { |id| folder.join(id).tap { |root| plugin_directory(id).rename(root) } }
      [roots.to_a, roots.to_a.reverse].each do |order|
        separately { order.each { |id, root| expect(register(root, id)).to have_attributes(rejection_reason: nil) } }
      end
    end

    # The second one could be read as YAML, where `sample_plugin` is no top key.
    { 'that raises when it is run' => "raise 'run'\n{ de: { sample_plugin: { name: 'Changed' } } }", 'that is YAML as well' => "{ de: { other: { name: 'sample_plugin' } } }",
      'that begins with it' => 'sample_plugin = {}' }.each do |kind, ruby|
      it "is taken by a Ruby file outside #{kind}, as soon as it names it" do
        register(plugin_directory('other-plugin', 'config/locales/more.rb': ruby), 'other-plugin')
        expect_rejected(register(sample_plugin_root), :translation_root_taken, 'sample_plugin')
      end
    end

    it 'is taken by a Ruby file outside also where it holds a digit' do
      register(plugin_directory('other-plugin', 'config/locales/more.rb': '{ de: { plugin2go: {} } }'), 'other-plugin')
      expect_rejected(register(plugin_directory('plugin2go'), 'plugin2go'), :translation_root_taken, 'the top key plugin2go is taken by', id: 'plugin2go')
    end

    it 'is not taken by a file outside that cannot be read and does not name it' do
      register(plugin_directory('other-plugin', 'config/locales/more.yml': "de:\n  other: [1", 'config/locales/more.rb': 'raise "run"'), 'other-plugin')
      expect(register(sample_plugin_root)).to have_attributes(accepted?: true)
    end
  end

  describe 'what the check depends on' do
    it 'is neither the language nor what I18n has loaded' do
      allow(I18n).to receive(:t).and_raise('asked I18n')
      allow(I18n).to receive(:exists?).and_raise('asked I18n')
      allow(I18n.backend).to receive(:translate).and_raise('asked I18n')
      I18n.with_locale(:en) { expect(register(sample_plugin_root)).to have_attributes(accepted?: true) }
      I18n.with_locale(:de) { expect_rejected(register(plugin_directory('views'), 'views'), :translation_root_taken, 'views', id: 'views') }
    end

    it 'is the files of the plugin, by whichever path they were registered' do
      root = plugin_directory
      elsewhere = plugin_directory('unused')
      elsewhere.join('plugin').make_symlink(root)
      elsewhere.join('texts').make_symlink(root.join('config/locales'))
      separately { expect(register(elsewhere.join('plugin'))).to have_attributes(rejection_reason: nil) }
      add_locale_folder(elsewhere, 'texts')
      expect(register(root)).to have_attributes(rejection_reason: nil)
    end

    it 'is every file that is found through the plugin, also behind a folder that is a link' do
      root = plugin_directory
      root.join('config/more').make_symlink(plugin_directory('unused', 'views.yml': { 'de' => { 'views' => { 'save' => 'Changed' } } }.to_yaml))
      link = plugin_directory('unused').join('plugin').tap { |path| path.make_symlink(root) }
      [[root, root], [root, link], [link, root]].each do |registered_as, plugin|
        separately do
          add_locale_folder(registered_as, 'config/more')
          expect_rejected(register(plugin), :translation_outside_root, 'config/more/views.yml', ':views')
        end
      end
    end

    it 'is the files of the plugin also where the folder of its locale files is a link' do
      root = plugin_directory
      root.join('config/locales').rmtree
      root.join('config/locales').make_symlink(plugin_directory.join('config/locales'))
      expect(register(root)).to have_attributes(rejection_reason: nil)
    end

    it 'is a file that lies in the plugin also where it is a link itself' do
      english = plugin_directory('unused').join('config/locales/en.yml')
      root = plugin_directory('config/locales/en.yml': nil)
      english.write(yaml(:en, **texts))
      root.join('config/locales/en.yml').make_symlink(english)
      expect(register(root)).to have_attributes(accepted?: true)
    end

    it 'is also what the configuration names itself, and passes over a file that is gone' do
      root = plugin_directory('config/locales/en.yml': nil, 'en.yml': yaml(:en, **texts))
      separately { expect_rejected(register(root), :translation_missing, 'English') }
      config = Rails.application.config.i18n
      allow(config).to receive(:load_path).and_return([*config.load_path, root.join('en.yml'), root.join('gone.yml').to_s])
      expect(register(root)).to have_attributes(accepted?: true)
    end
  end

  # A file that the reading misses or takes for something else turns this red.
  it 'sees the top keys that I18n has loaded, in German and in English' do
    files = Lalabase::PluginApi::Internal::LocaleFiles.new
    expect(files.registered.map { |path| File.realpath(path) }).to match_array(I18n.load_path.flatten.map { |path| File.realpath(path) }.uniq)
    loaded = I18n.backend.translations(do_init: true)
    %i[de en].each do |language|
      seen = files.registered.flat_map { |path| files.top_keys(path).fetch(language, []) }.uniq
      expect(seen).to match_array(loaded.fetch(language).keys)
      expect(seen.size).to be > 60
    end
  end

  it 'takes every registered file for one of the plugin or for one of somebody else' do
    files = Lalabase::PluginApi::Internal::LocaleFiles.new
    own, others = files.split(Rails.root.join('config').to_s)
    expect(own).to include(['locales/de.yml', Rails.root.join('config/locales/de.yml').to_s])
    expect(own.map(&:last) + others).to match_array(files.registered)
  end

  it 'reads the files of the core and of the gems once' do
    register(sample_plugin_root)
    outside = Lalabase::PluginApi::Internal::LocaleFiles.new.registered.reject { |path| path.start_with?(Dir.tmpdir, '/private', sample_plugin_root.to_s) }
    read = []
    count = lambda do |original, path, *rest, **options|
      read << path.to_s
      original.call(path, *rest, **options)
    end
    %i[safe_load_file parse_file load_file unsafe_load_file].each { |name| allow(YAML).to receive(name).and_wrap_original(&count) }
    %i[read binread open].each { |name| allow(File).to receive(name).and_wrap_original(&count) }
    register(plugin_directory('second-plugin'), 'second-plugin')
    register(plugin_directory('third-plugin'), 'third-plugin')
    expect(read).not_to be_empty
    expect(read & outside).to be_empty
  end

  # A later example may write another text to the path of an earlier one.
  it 'reads a file again that has changed' do
    root = plugin_directory('other-plugin', 'config/locales/more.yml': yaml(:de, name: 'Changed'))
    separately do
      register(root, 'other-plugin')
      expect_rejected(register(sample_plugin_root), :translation_root_taken, 'more.yml')
    end
    root.join('config/locales/more.yml').write({ 'de' => { 'other_plugin' => {} } }.to_yaml)
    later = 1.minute.from_now.to_time
    File.utime(later, later, root.join('config/locales/more.yml'))
    expect(register(root, 'other-plugin')).to have_attributes(rejection_reason: nil)
    expect(register(sample_plugin_root)).to have_attributes(rejection_reason: nil)
  end

  # As in a release that was unpacked from an archive.
  it 'tells files apart that have changed at the same moment' do
    paths = %w[de en].map { |language| plugin_directory.join("config/locales/#{language}.yml").to_s }
    File.utime(0, 0, *paths)
    files = Lalabase::PluginApi::Internal::LocaleFiles.new
    expect(paths.map { |path| files.top_keys(path) }).to eq([{ de: [:sample_plugin] }, { en: [:sample_plugin] }])
  end
end
