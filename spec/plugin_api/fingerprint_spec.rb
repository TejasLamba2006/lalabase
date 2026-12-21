# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Lalabase::PluginApi do
  def signature(method)
    parameters = method.parameters.map { |kind, name| kind == :key ? "#{name}: optional" : "#{kind} #{name}" }
    "#{method.name}(#{parameters.join(', ')})"
  end

  def contract_lines(name)
    value = described_class.const_get(name, false)
    label = "#{described_class}::#{name}"
    if value == described_class::Reader
      value.public_instance_methods(false).sort.map { |method| "reader.#{signature(value.instance_method(method))}" }
    elsif value.is_a?(Class) && value < ::Data
      expect(value.public_instance_methods(false)).to match_array(value.members)
      "#{label}(#{value.members.join(', ')})"
    elsif value.is_a?(Class)
      "#{label} < #{value.superclass}"
    else
      "#{label} = #{value.inspect}"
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
