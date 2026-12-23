# frozen_string_literal: true

require 'rails_helper'
require 'lalabase/plugin_api/test_kit'

RSpec.describe Lalabase::PluginApi do
  # Everything behind Internal is no part of the contract. The kit has a part of its own below.
  let(:public_constants) { described_class.constants(false).excluding(:Internal, :TestKit).sort }
  let(:manifest) { described_class::Internal::Manifest }

  def parameters(method)
    method.parameters.map do |kind, name|
      { req: name, key: "#{name}: optional", keyreq: "#{name}:", keyrest: "**#{name}" }.fetch(kind) { "#{kind} #{name}" }
    end
  end

  def signature(method) = "#{method.name}(#{parameters(method).join(', ')})"

  # What a class adds to a plain class of its kind, whether it defines the name
  # or a mixin brings it. Class methods and nested constants are never part of it.
  def instance_names(value)
    plain = value < ::Data ? ::Data.define : Class.new(value.superclass)
    extra = (value.public_methods - plain.public_methods) | value.constants(false)
    expect(extra).to be_empty, "#{value} has public names outside its instances: #{extra.join(', ')}"
    value.public_instance_methods(false) | (value.public_instance_methods - plain.public_instance_methods)
  end

  def contract_lines(name)
    value = described_class.const_get(name, false)
    label = "#{described_class}::#{name}"
    return "#{label} = #{value.inspect}" unless value.is_a?(Class)

    names = instance_names(value)
    if value == described_class::Reader
      signatures('reader', value, names)
    elsif value < ::Data
      expect(names).to match_array(value.members)
      "#{label}(#{value.members.join(', ')})"
    elsif value < StandardError
      expect(names).to be_empty
      "#{label} < #{value.superclass}"
    else
      expect(names.map { |method| value.instance_method(method).arity }).to all(be_zero)
      "#{label}(#{names.sort.join(', ')})"
    end
  end

  def signatures(receiver, value, names) = names.sort.map { |method| "#{receiver}.#{signature(value.instance_method(method))}" }

  def key_lines(types, presence, path: nil) = types.map { |key, type| "#{path}#{key}: #{type}, #{presence}" }

  # Each key, with the keys below it.
  def manifest_lines
    directories = described_class::Internal::AssetFiles::DIRECTORIES
    below = { surfaces: key_lines(manifest::SURFACE, 'required', path: 'surfaces.<surface>.'),
              assets: manifest::ASSETS.map { |key, type| "assets.#{key}: #{type}, optional, files below #{directories.fetch(key)}" } }
    lines = key_lines(manifest::REQUIRED, 'required') + key_lines(manifest::OPTIONAL, 'optional')
    lines.flat_map { |line| [line, *below[line[/\A\w+/].to_sym]] }
  end

  def data_use_lines
    manifest::DATA_USES.map { |data_use| manifest::ACCEPTED_DATA_USES.include?(data_use) ? "#{data_use}, accepted" : "#{data_use}, known and not accepted" }
  end

  def name_lines(names)
    ["identifier: #{names.class::ID.inspect}", "top key of the translations: #{names.translation_root}", "translation key: #{names.translation_key.inspect}",
     "asset file and import name: #{names.folder}/...", "controller identifier: #{names.controller_identifier.inspect}"]
  end

  # The keys that `gem:` takes are the parameters of the method that reads them, behind the root.
  def kit_lines
    expect(method(:kit).owner.instance_methods).to eq([:kit])
    kit_class = described_class::TestKit
    signatures('kit', kit_class, instance_names(kit_class)) << "gem of a fixture: #{parameters(kit_class.instance_method(:bundle)).drop(1).join(', ')}"
  end

  it 'matches the public names, ordered fields and parameter kinds exactly' do
    expect(described_class.instance_methods).to be_empty
    lines = ['# Plugin API under construction', *public_constants.flat_map { |name| contract_lines(name) }]
    # Without an argument it also names a method that comes by `extend`.
    described_class.singleton_methods.sort.each do |name|
      lines << "#{described_class}.#{signature(described_class.method(name))}"
    end
    sections = {
      'Keys of the manifest' => manifest_lines,
      'Surfaces' => manifest::SURFACES,
      'Classes of data use' => data_use_lines,
      'Metadata of the gemspec' => manifest::GEMSPEC_METADATA.map { |key, name| "#{name}: the same as #{key}" },
      'Names, here of the plugin sample-plugin' => name_lines(described_class::Internal::Names.new('sample-plugin')),
      'Experimental, read by nothing and without any promise' => manifest::EXPERIMENTAL.flat_map { |key, hints| hints.map { |hint| "experimental.#{key}.<surface>.#{hint}" } },
      'Test kit, in every example after require "lalabase/plugin_api/test_kit"' => kit_lines
    }
    sections.each { |title, section| lines.push('', "# #{title}", *section) }
    actual = lines.join("\n") << "\n"
    expected = File.read(File.join(__dir__, 'fingerprint.txt'))
    expect(actual).to eq(expected), "For an intentional change, replace fingerprint.txt with:\n#{actual}"
  end
end
