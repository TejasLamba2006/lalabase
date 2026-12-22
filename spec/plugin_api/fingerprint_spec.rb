# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Lalabase::PluginApi do
  def signature(method)
    parameters = method.parameters.map { |kind, name| kind == :key ? "#{name}: optional" : "#{kind} #{name}" }
    "#{method.name}(#{parameters.join(', ')})"
  end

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
      names.sort.map { |method| "reader.#{signature(value.instance_method(method))}" }
    elsif value < ::Data
      expect(names).to match_array(value.members)
      "#{label}(#{value.members.join(', ')})"
    else
      expect(names).to be_empty
      "#{label} < #{value.superclass}"
    end
  end

  it 'matches the public names, ordered fields and parameter kinds exactly' do
    lines = ['# Plugin API under construction']
    lines.concat(described_class.constants(false).sort.flat_map { |name| contract_lines(name) })
    described_class.singleton_methods(false).sort.each do |name|
      lines << "#{described_class}.#{signature(described_class.method(name))}"
    end
    actual = lines.join("\n") << "\n"
    expected = File.read(File.join(__dir__, 'fingerprint.txt'))
    expect(actual).to eq(expected), "For an intentional change, replace fingerprint.txt with:\n#{actual}"
  end
end
