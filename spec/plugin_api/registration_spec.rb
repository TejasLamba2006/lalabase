# frozen_string_literal: true

require 'rails_helper'
require 'lalabase/plugin_api/test_kit'

# The public entrance, called as a plugin calls it. A registration never raises: whatever a
# plugin hands over, it gets a value back that says yes, or no with a reason.
RSpec.describe Lalabase::PluginApi, '.register', :ci_guard do
  def registry = Lalabase::PluginApi::Internal::Registry

  def register(id = 'sample-plugin', **manifest) = described_class.register(id, **manifest)

  # Answers no method at all, and every operator that Ruby asks by itself raises.
  def hostile
    Class.new(BasicObject) do
      %i[== != ! equal? hash eql? inspect to_s to_str to_sym to_hash to_ary class is_a? respond_to? nil? frozen? each_pair]
        .each { |name| define_method(name) { |*| ::Kernel.raise "#{name} was called" } }
      def method_missing(name, *) = ::Kernel.raise("#{name} was called") # rubocop:disable Style/MissingRespondToMissing
    end.new
  end

  # A class whose name cannot be joined with the text of a reason as it is.
  def oddly_named = Class.new.tap { |odd| odd.set_temporary_name('odd<class>'.encode('UTF-16LE')) }

  # The fixture as a gem of the bundle, with its locale files where its engine would put them.
  def sample_gem(**changes)
    facts = plugin_gem(**changes)
    Gem::Specification.new(facts[:name], facts[:version]) do |specification|
      specification.metadata = facts[:metadata]
      specification.full_gem_path = sample_plugin_root.to_s
    end
  end

  def bundle_with(gem)
    allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge(gem.name => gem))
    locale_files = Rails::Engine::Configuration.new(gem.full_gem_path).paths['config/locales']
    allow(Rails.application.config.i18n).to receive(:railties_load_path).and_return([*Rails.application.config.i18n.railties_load_path, locale_files])
  end

  # A table can hold a key that answers no method as long as it never asks it for its hash.
  def keyed_by(key, value) = {}.compare_by_identity.tap { |table| table[key] = value }

  def rejected(registration, *words)
    expect(registration).to be_a(described_class::Registration)
    expect(registration.accepted?).to be(false)
    expect(registration.rejection_reason).to be_a(String).and match(/\A[^\n]+\z/)
    expect(registration.rejection_reason).to include(*words) if words.any?
  end

  describe 'the identifier' do
    invalid = {
      'nil' => nil, 'a number' => 1, 'a symbol' => :'sample-plugin', 'a list' => ['sample-plugin'], 'empty' => '',
      'an uppercase letter' => 'Sample-plugin', 'an underscore' => 'sample_plugin', 'a double hyphen' => 'sample--plugin',
      'a digit first' => '1sample', 'a hyphen last' => 'sample-', 'a hyphen first' => '-sample', 'a space' => 'sample plugin',
      'a line break' => "sample-plugin\n", 'a null byte' => "sample\0plugin", 'broken text' => "sample\xFF",
      'another letter' => 'plügin', 'a wide encoding' => 'sample plugin'.encode('UTF-16LE')
    }

    invalid.each do |name, id|
      it "rejects #{name} without raising and keeps nothing" do
        rejected(register(id, **plugin_manifest), ' is no identifier')
        expect(registry.entries).to be_empty
      end
    end

    it 'rejects objects that answer no method' do
      [BasicObject.new, hostile].each { |id| rejected(register(id, **plugin_manifest), ' is no identifier') }
      expect(registry.entries).to be_empty
    end
  end

  describe 'the values of the manifest' do
    wrong = { api: [nil, 1.0, :'~> 1.0', ['~> 1.0'], '', ' '],
              version: [nil, 1, :'0.1.0', '', ' ', Gem::Version.new('0.1.0')],
              name: [nil, 'sample_plugin.name', 1, {}],
              description: [nil, 'sample_plugin.description', []],
              data_use: [nil, 'display_only', true, [:display_only]],
              surfaces: [nil, :personal_overview, [:personal_overview], 'personal_overview', { personal_overview: nil }],
              assets: [nil, 'sample_plugin/base.css', ['sample_plugin/base.css'], true],
              experimental: [nil, true, [], 'surfaces'] }

    wrong.each do |key, values|
      it "rejects a wrong type under #{key} and names the key" do
        nameless = Class.new { def self.name = raise('name was called') }
        (values + [Object.new, BasicObject.new, hostile, nameless.new, nameless, proc { raise 'called' }]).each do |value|
          separately do
            rejected(register(**plugin_manifest(key => value)), key.to_s)
            expect(registry.entry('sample-plugin').code).to eq(:wrong_type)
          end
        end
      end
    end

    it 'says what a value has to be, and what it is' do
      { { api: 1.0 } => 'api: must be a non-empty String, not 1.0', { name: 'sample_plugin.name' } => 'name: must be a Symbol, not "sample_plugin.name"',
        { surfaces: [] } => 'surfaces: must be a Hash, not []', { version: Object.new } => 'version: must be a non-empty String, not an object of Object',
        { version: Class.new.new } => 'version: must be a non-empty String, not an object of an unnamed class',
        { version: oddly_named.new } => 'version: must be a non-empty String, not an object of odd<class>',
        { version: Class.new.tap { |odd| odd.set_temporary_name("odd<\xFF>") }.new } => 'version: must be a non-empty String, not an object of a class with an unreadable name',
        { version: 0.0 / 0.0 } => 'version: must be a non-empty String, not a number that is not a number',
        { version: "0.1\0" } => 'version: must be a non-empty String, not text with a null byte',
        { version: "0.1\xFF" } => 'version: must be a non-empty String, not text that is no valid UTF-8',
        { version: "0.1\x81".dup.force_encoding('Windows-1252') } => 'version: must be a non-empty String, not text that is no valid UTF-8',
        { name: "sample_plugin.\xFF".b.to_sym } => 'name: must be a Symbol, not text that is no valid UTF-8',
        { version: ['x' * 116] } => "version: must be a non-empty String, not [\"#{'x' * 116}\"]",
        { version: ['x' * 117] } => "version: must be a non-empty String, not [\"#{'x' * 117}\"...",
        { surfaces: [[[[[[[[[[[1]]]]]]]]]]] } => 'surfaces: must be a Hash, not [[[[[[[[[an Array that is too large]]]]]]]]]' }.each do |changes, reason|
        separately { expect(register(**plugin_manifest(**changes)).rejection_reason).to eq(reason) }
      end
    end

    it 'reads text in another encoding as the same text' do
      bundle_with(sample_gem)
      manifest = ->(partial) { plugin_manifest(surfaces: { personal_overview: { partial:, label: :'sample_plugin.overview' } }) }
      [->(text) { text.encode('ISO-8859-1') }, ->(text) { text.encode('UTF-16LE') }, ->(text) { text.b }].each do |encoded|
        separately do
          expect(register(encoded['sample-plugin'], **manifest[encoded['sample_plugin/überblick']])).to have_attributes(rejection_reason: nil)
          expect(registry.entry('sample-plugin').manifest).to eq(manifest['sample_plugin/überblick'])
        end
      end
    end

    it 'rejects objects that answer no method at every depth' do
      [{ surfaces: keyed_by(hostile, {}) }, { surfaces: { personal_overview: hostile } },
       { surfaces: { personal_overview: { partial: hostile, label: :'sample_plugin.overview' } } },
       { surfaces: { personal_overview: keyed_by(hostile, 'sample_plugin/overview') } },
       { assets: { stylesheets: [hostile] } }, { assets: { stylesheets: hostile } }, { assets: keyed_by(hostile, []) },
       { assets: { controllers: keyed_by(hostile, 'sample_plugin/controller.js') } },
       { assets: { modules: { 'sample_plugin/chart' => hostile } } }].each do |changes|
        separately { rejected(register(**plugin_manifest(**changes)), changes.keys.first.to_s) }
      end
    end

    it 'rejects a symbol that is no readable text, in a reason that is' do
      ["sample_plugin.\xFF".b.to_sym, :"sample_plugin.a\0b"].each do |key|
        separately do
          registration = register(**plugin_manifest(name: key))
          rejected(registration, 'name')
          expect(registry.entry('sample-plugin').code).to eq(:wrong_type)
          expect(registration.rejection_reason).to have_attributes(encoding: Encoding::UTF_8, valid_encoding?: true)
        end
      end
    end

    it 'rejects structures that never end' do
      loop_hash = {}
      10.times { |number| loop_hash[number] = loop_hash }
      loop_list = []
      loop_list.push(loop_list, loop_list)
      deep = 100_000.times.reduce({}) { |inner, _| { personal_overview: inner } }
      [loop_list, deep, { loop_list => deep }].each do |value|
        separately { rejected(register(**plugin_manifest(surfaces: value)), 'surfaces') }
      end
      [loop_hash, { personal_overview: loop_hash }].each do |value|
        separately { rejected(register(**plugin_manifest(surfaces: value)), 'the manifest: must be a Hash, not a Hash that is too large') }
      end
    end

    it 'rejects a manifest that is too large as a whole' do
      { 10_000 => [:unknown_key, 'the manifest has the unknown key :key1,'], 10_001 => [:wrong_type, 'the manifest: must be a Hash, not a Hash that is too large'] }.each do |size, (code, reason)|
        separately do
          rejected(register(**(1..size).index_by { |number| :"key#{number}" }), reason)
          expect(registry.entry('sample-plugin').code).to eq(code)
        end
      end
    end

    it 'rejects a manifest that is too large as a whole wherever the many values stand' do
      bundle_with(sample_gem)
      many = { list: [*1..10_001] }
      [plugin_manifest(experimental: many), { experimental: many, **plugin_manifest }, plugin_manifest(surfaces: many),
       plugin_manifest(surfaces: [*1..10_001]), plugin_manifest(surfaces: (1..10_001).index_by(&:to_s))].each do |manifest|
        separately do
          expect(register(**manifest).rejection_reason).to eq('the manifest: must be a Hash, not a Hash that is too large')
          expect(registry.entry('sample-plugin').code).to eq(:wrong_type)
        end
      end
      separately { expect(register(**plugin_manifest(experimental: { list: [*1..9_000] }))).to be_accepted }
    end

    it 'never calls a method that a subclass of a core class overrides' do
      text = Class.new(String) { %i[== to_s to_str inspect encoding match? hash eql? =~].each { |name| define_method(name) { |*| raise "#{name} was called" } } }
      table = Class.new(Hash) { %i[== each each_pair keys key? fetch [] inspect to_h].each { |name| define_method(name) { |*| raise "#{name} was called" } } }
      expect(register(text.new('sample-plugin'), **plugin_manifest(version: text.new('')))).to have_attributes(accepted?: false)
      expect(registry.entry('sample-plugin').code).to eq(:wrong_type)
      separately { rejected(register('other-plugin', **plugin_manifest(surfaces: table.new)), 'surfaces') }
    end
  end

  describe 'the keys of the manifest' do
    %i[api version name description data_use surfaces].each do |key|
      it "names the missing key #{key}" do
        rejected(register(**plugin_manifest.except(key)), "the manifest lacks #{key}")
        expect(registry.entry('sample-plugin').code).to eq(:missing_key)
      end
    end

    it 'names an unknown key before the one that is missing because of it' do
      manifest = plugin_manifest
      rejected(register(**manifest.except(:surfaces), surface: manifest[:surfaces]), 'the manifest has the unknown key :surface,')
      expect(registry.entry('sample-plugin').code).to eq(:unknown_key)
    end

    it 'takes a text for no key' do
      rejected(register(**plugin_manifest.except(:api), 'api' => '~> 1.0'), '"api"')
      expect(registry.entry('sample-plugin').code).to eq(:unknown_key)
    end
  end

  describe 'the gem' do
    it 'rejects an identifier that names no gem of the bundle' do
      rejected(register(**plugin_manifest), 'sample-plugin', 'bundle')
      expect(registry.entry('sample-plugin').code).to eq(:not_in_bundle)
    end

    it 'rejects a gem of the bundle that is no plugin' do
      rejected(register('rake', **plugin_manifest('rake')), 'lalabase_plugin_api')
      expect(registry.entry('rake').code).to eq(:gemspec_api_differs)
    end

    it 'accepts a gem whose gemspec says what the manifest says, and reads its directory' do
      bundle_with(sample_gem)
      separately { rejected(register(**plugin_manifest(assets: { stylesheets: ['sample_plugin/missing.css'] })), 'sample_plugin/missing.css') }
      registration = register(**plugin_manifest(assets: { stylesheets: ['sample_plugin/base.css'] }))
      expect(registration).to have_attributes(accepted?: true, rejection_reason: nil)
      expect(registry.accepted.map(&:registration)).to eq([registration])
    end

    it 'judges it by its metadata' do
      bundle_with(sample_gem(metadata: { 'lalabase_plugin_api' => '~> 1.0' }))
      rejected(register(**plugin_manifest), 'lalabase_plugin_data_use')
      expect(registry.entry('sample-plugin').code).to eq(:gemspec_data_use_differs)
    end
  end

  describe 'what an operator reads' do
    let(:log) { StringIO.new }
    let(:reports) { [] }
    let(:subscriber) do
      Class.new do
        define_method(:initialize) { |reports| @reports = reports }
        define_method(:report) { |error, **options| @reports << options.merge(error:) }
      end.new(reports)
    end

    # Real ones: a line of any level counts, and Rails.error refuses a severity it does not know.
    before do
      logger = Logger.new(log, formatter: ->(severity, _time, _program, text) { "#{severity} #{text}\n" })
      allow(Rails).to receive(:logger).and_return(logger)
      Rails.error.subscribe(subscriber)
    end

    after { Rails.error.unsubscribe(subscriber) }

    it 'is one line and one report for a rejection' do
      registration = register(**plugin_manifest(data_use: :stores_data))
      expect(log.string.lines).to eq(["WARN [PluginApi] \"sample-plugin\" rejected: #{registration.rejection_reason}\n"])
      expect(reports).to contain_exactly(include(handled: true, severity: :warning, source: 'lalabase.plugin_api',
                                                 context: include(plugin_id: 'sample-plugin', code: :data_use_not_accepted)))
      expect(reports.first[:error]).to be_a(described_class::Error).and have_attributes(message: registration.rejection_reason)
    end

    it 'is nothing for an accepted plugin' do
      bundle_with(sample_gem)
      expect(Rails.error).not_to receive(:report)
      expect(register(**plugin_manifest)).to have_attributes(accepted?: true)
      expect(log.string).to eq('')
    end

    it 'is one line and no report for a warning, and nothing more for a repetition' do
      bundle_with(sample_gem(version: '0.2.0'))
      2.times { expect(register(**plugin_manifest)).to have_attributes(accepted?: true) }
      expect(log.string.lines).to eq(["WARN [PluginApi] \"sample-plugin\" version: the manifest says \"0.1.0\", the gem is 0.2.0\n"])
      expect(reports).to be_empty
    end

    it 'is one line for each of two warnings' do
      bundle_with(sample_gem(version: '0.2.0'))
      expect(register(**plugin_manifest(experimental: { theme: 1 }))).to have_attributes(accepted?: true)
      expect(log.string.lines).to match([include('the gem is 0.2.0'), "WARN [PluginApi] \"sample-plugin\" experimental: ignores the unknown theme\n"])
    end

    it 'is nothing more for a repetition, and one more rejection for other data' do
      2.times { register(**plugin_manifest) }
      expect([log.string.lines.size, reports.size]).to eq([1, 1])
      register(**plugin_manifest(version: '0.2.0'))
      expect(log.string.lines.last).to match(/\AWARN .*sample-plugin.*already registered/)
      expect(reports.map { |report| report[:context][:code] }).to eq(%i[not_in_bundle registered_differently])
    end

    it 'names an identifier that is none on one line' do
      ["Sample\nplugin", nil, BasicObject.new].each { |id| register(id, **plugin_manifest) }
      expect(log.string.lines).to match([include('"Sample plugin" rejected'), include('nil rejected'), include('an object of BasicObject rejected')])
      expect(reports.map { |report| report[:context][:plugin_id] }).to eq(['"Sample plugin"', 'nil', 'an object of BasicObject'])
      expect(reports.map { |report| report[:context][:code] }).to all(eq(:invalid_identifier))
      expect(reports.map { |report| report[:error].message }).to match([start_with('"Sample plugin" is no'), start_with('nil is no'), start_with('an object of BasicObject is no')])
    end

    it 'is the original error when a check ends by mistake' do
      mistake = IOError.new("closed\nstream")
      allow(Gem::Requirement).to receive(:new).and_raise(mistake)
      registration = register(**plugin_manifest)
      rejected(registration, 'unexpected IOError')
      expect(registry.entry('sample-plugin')).to have_attributes(code: :unexpected_error, registration:)
      expect(reports).to contain_exactly(include(error: equal(mistake), context: include(plugin_id: 'sample-plugin', code: :unexpected_error)))
      expect(log.string.lines).to contain_exactly(include('sample-plugin', registration.rejection_reason, 'closed stream'))
      expect(register(**plugin_manifest)).to equal(registration)
      expect(reports.size).to eq(1)
    end

    it 'shows no absolute path, neither from the manifest nor from a mistake' do
      ['/srv/lalabase/current/base.css', '/srv/my lalabase/base.css', "/srv/#{'long/' * 50}base.css"].each do |file|
        separately { rejected(register(**plugin_manifest(assets: { stylesheets: [file] })), 'assets.stylesheets: ".../base.css" must begin') }
      end
      allow(Gem::Requirement).to receive(:new).and_raise(Errno::ENOENT, '/srv/lalabase/shared/base.yml')
      register(**plugin_manifest)
      expect(log.string.lines.last).to include('No such file or directory - .../base.yml')
      expect(log.string).not_to include('/srv')
    end

    it 'shows no absolute path, whatever stands before it' do
      before = "([{<=:,;|\"'`\\ \u00a0\n".chars.push('', 'file://')
      before.each do |text|
        allow(Gem::Requirement).to receive(:new).and_raise(IOError, "#{text}/srv/lalabase/base.yml")
        separately { register(**plugin_manifest) }
      end
      expect(log.string.lines.size).to eq(before.size)
      expect(log.string.lines).to all(end_with(".../base.yml)\n"))
      expect(log.string).not_to include('srv')
    end

    # `inspect` writes a control character as a backslash and a code, and the path would begin
    # behind a letter. A sign that is drawn as nothing would stand there as itself, and the path
    # would look like the beginning of the value.
    it 'shows no absolute path of the manifest behind a sign that nobody sees' do
      ["\n", "\t", "\e", "\u0001", "\u200B", "\u0378", "base\r\n", "\uFFF9", "\u3164", "\uFE0F", "\u034F", "\u{E0100}", "\u2800", "\u{1D159}", "\u{16FE4}"].each do |unseen|
        path = "#{unseen}/srv/lalabase/base.css"
        [{ assets: { stylesheets: [path] } }, { version: [path] }, { name: path.to_sym }, { surfaces: { path => {} } }, { data_use: { path.to_sym => [path] } }].each do |changes|
          separately do
            registration = register(**plugin_manifest(**changes))
            rejected(registration, changes.keys.first.to_s, '.../base.css')
            expect(registration.rejection_reason).not_to include('srv')
          end
        end
      end
    end

    it 'is one line also where a value of the manifest has several' do
      separately { rejected(register(**plugin_manifest(api: "~> 2.0\n")), 'needs plugin API ~> 2.0 , Lalabase offers') }
      bundle_with(sample_gem)
      expect(register('sample-plugin', **plugin_manifest(experimental: { "theme\n/srv/lalabase/dark" => 1 }))).to have_attributes(accepted?: true)
      expect(registry.entry('sample-plugin').warnings.map(&:text)).to eq(['experimental: ignores the unknown theme .../dark'])
    end

    it 'names a mistake also where its message is no valid text, or text in another encoding' do
      messages = ["closed \xFF stream", "closed \xFF stream".b, 'closed stream'.encode('UTF-16LE'), 'closed stream'.dup.force_encoding('UTF-7')]
      messages.each do |message|
        allow(Gem::Requirement).to receive(:new).and_raise(IOError, message)
        separately { register(**plugin_manifest) }
      end
      expect(log.string.lines).to match(messages.map { include('"sample-plugin" rejected', 'IOError', 'closed') })
    end

    it 'reads the bytes of a message without an encoding as the text they are' do
      allow(Gem::Requirement).to receive(:new).and_raise(IOError, 'closed café'.b)
      register(**plugin_manifest)
      expect(log.string.lines).to eq(["WARN [PluginApi] \"sample-plugin\" rejected: a check ended with an unexpected IOError (closed café)\n"])
    end

    it 'names the first of many and counts the rest' do
      bundle_with(sample_gem)
      hints = ->(count) { (1..count).index_by { |number| :"hint#{number}" } }
      { 5 => 'hint1, hint2, hint3, hint4, hint5', 6 => 'hint1, hint2, hint3, hint4, hint5 and 1 more', 3_000 => 'hint1, hint2, hint3, hint4, hint5 and 2995 more' }.each do |count, names|
        separately do
          expect(register(**plugin_manifest(experimental: hints.call(count)))).to be_accepted
          expect(registry.entry('sample-plugin').warnings.map(&:text)).to eq(["experimental: ignores the unknown #{names}"])
        end
      end
    end

    it 'is of a length that an operator reads, whatever the plugin hands over' do
      bundle_with(sample_gem)
      long = 'x' * 50_000
      separately { expect(register("a#{long}", **plugin_manifest("a#{long}")).rejection_reason).to eq("no gem in the bundle is named a#{'x' * 469}...") }
      separately { expect(register(**plugin_manifest(name: :"sample_plugin.#{long}")).rejection_reason).to eq("name: sample_plugin.#{'x' * 480}...") }
      separately do
        expect(register(**plugin_manifest(experimental: { long => 1 }))).to be_accepted
        expect(registry.entry('sample-plugin').warnings.map(&:text)).to eq(["experimental: ignores the unknown #{'x' * 466}..."])
      end
      allow(Gem::Requirement).to receive(:new).and_raise(IOError, "closed #{long}")
      register(**plugin_manifest)
      expect(log.string.lines.map(&:length)).to all(be < 800)
      expect(log.string.lines.last).to end_with("xxx...)\n")
    end

    it 'covers a mistake that is no StandardError' do
      [NotImplementedError, LoadError, SystemStackError, SecurityError].each do |mistake|
        allow(Gem::Requirement).to receive(:new).and_raise(mistake)
        separately { rejected(register(**plugin_manifest), mistake.name) }
      end
    end

    # The real Rails.error lets everything through that is no StandardError.
    it 'fails neither with the log nor with a subscriber, whatever they raise' do
      [IOError, NotImplementedError, LoadError, SystemStackError, SecurityError].each do |mistake|
        allow(subscriber).to receive(:report).and_raise(mistake)
        separately { rejected(register(**plugin_manifest), 'bundle') }
        allow(Rails.logger).to receive(:warn).and_raise(mistake)
        separately { rejected(register(**plugin_manifest), 'bundle') }
      end
      expect(subscriber).to have_received(:report).exactly(10).times
    end

    it 'does without a log' do
      allow(Rails).to receive(:logger).and_return(nil)
      rejected(register(**plugin_manifest), 'bundle')
      expect(reports.size).to eq(1)
    end
  end

  describe 'the registry' do
    it 'keeps a rejected plugin with its reason, its code and a frozen copy of its manifest' do
      manifest = plugin_manifest(data_use: :stores_data, experimental: { surfaces: { personal_overview: { full_row: true, deferred: false } }, other: [1, 1.5, nil] })
      registration = register(**manifest)
      entry = registry.entry('sample-plugin')
      expect(entry).to have_attributes(id: 'sample-plugin', registration:, code: :data_use_not_accepted, warnings: [], manifest:)
      expect([entry, entry.manifest, entry.manifest[:api], entry.manifest[:surfaces], entry.manifest.dig(:surfaces, :personal_overview, :partial), entry.manifest.dig(:experimental, :other), entry.warnings]).to all(be_frozen)
      expect(registry.entries).to eq([entry])
      expect(registry.accepted).to be_empty
    end

    it 'does not follow the caller who changes the manifest afterwards' do
      manifest = plugin_manifest(api: +'~> 9.0', surfaces: { personal_overview: { partial: +'sample_plugin/overview', label: :'sample_plugin.overview' } })
      before = plugin_manifest(api: '~> 9.0')
      registration = register(**manifest)
      manifest[:api] << '.1'
      manifest[:surfaces][:personal_overview][:partial] << '_changed'
      manifest[:surfaces][:organisation_dashboard] = {}
      expect(registry.entry('sample-plugin').manifest).to eq(before)
      expect(register(**before)).to equal(registration)
      expect(register(**manifest)).to have_attributes(accepted?: false, rejection_reason: include('already registered'))
    end

    it 'gives a repetition the same result' do
      registration = register(**plugin_manifest)
      expect(register(**plugin_manifest)).to equal(registration)
      expect(registry.entries.size).to eq(1)
    end

    it 'gives a repetition the same result also where a number of the manifest does not equal itself' do
      bundle_with(sample_gem)
      manifest = -> { plugin_manifest(experimental: { ratio: 0.0 / 0.0, limit: 1.0 / 0, share: 0.5 }) }
      registration = register(**manifest.call)
      expect(registration).to be_accepted
      expect(register(**manifest.call)).to equal(registration)
      expect(registry.entry('sample-plugin').manifest[:experimental]).to include(limit: Float::INFINITY, share: 0.5)
    end

    it 'rejects a second registration with other data and leaves the first as it was' do
      first = register(**plugin_manifest(data_use: :stores_data))
      entry = registry.entry('sample-plugin')
      second = register(**plugin_manifest(data_use: :stores_data, version: '0.2.0'))
      rejected(second, 'sample-plugin is already registered with other data, that registration stays')
      expect(second).not_to equal(first)
      expect(registry.entry('sample-plugin')).to equal(entry)
      expect(entry.registration).to equal(first)
    end

    it 'leaves the first registration as it was also when the second one ends by mistake' do
      first = register(**plugin_manifest)
      allow(Gem).to receive(:loaded_specs).and_raise(IOError)
      rejected(register(**plugin_manifest), 'unexpected IOError')
      expect(registry.entry('sample-plugin').registration).to equal(first)
    end

    it 'leaves the first registration as it was also when the data of the second one cannot be copied' do
      bundle_with(sample_gem)
      first = register(**plugin_manifest)
      allow(Lalabase::PluginApi::Internal::PlainCopy).to receive(:call).and_wrap_original do |copy, value|
        value.is_a?(Hash) && value.key?(:api) ? raise(IOError) : copy.call(value)
      end
      rejected(register(**plugin_manifest(version: '0.2.0')), 'unexpected IOError')
      expect(registry.entry('sample-plugin').registration).to equal(first)
      expect(registry.accepted.map(&:id)).to eq(['sample-plugin'])
    end

    it 'leaves the first registration as it was also when the second one brings an object whose class has a name in another encoding' do
      bundle_with(sample_gem)
      first = register(**plugin_manifest)
      rejected(register(**plugin_manifest(version: oddly_named.new)), 'sample-plugin is already registered with other data, that registration stays')
      expect(registry.entry('sample-plugin').registration).to equal(first)
      expect(registry.accepted.map(&:id)).to eq(['sample-plugin'])
    end

    it 'settles one registration at a time' do
      entered = Queue.new
      leave = Queue.new
      allow(Gem).to receive(:loaded_specs).and_wrap_original do |original|
        entered << true
        leave.pop
        original.call
      end
      first = Thread.new { register(**plugin_manifest) }
      expect(entered.pop(timeout: 30)).to be(true)
      second = Thread.new { register(**plugin_manifest(version: '0.2.0')) }
      Thread.pass until second.stop?
      2.times { leave << true }
      expect([first, second].map { |thread| thread.value.rejection_reason }).to match([include('bundle'), include('already registered')])
      expect(registry.entry('sample-plugin').manifest[:version]).to eq('0.1.0')
    end
  end

  # Lalabase has to boot without a database: to build its assets, or to create one. So this counts
  # everything, also the questions about the schema that `capture_sql` leaves out.
  it 'asks the database nothing, for a plugin it accepts and for one it rejects' do
    bundle_with(sample_gem)
    results = []
    statements = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { statements << payload[:sql] }, 'sql.active_record') do
      results << register(nil, **plugin_manifest) << register('rake', **plugin_manifest('rake')) << register(**plugin_manifest)
    end
    expect(results.map(&:accepted?)).to eq([false, false, true])
    expect(statements).to eq([])
  end
end
