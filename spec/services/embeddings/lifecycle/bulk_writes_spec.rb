# frozen_string_literal: true

require 'rails_helper'

# Which columns a write sets, and which of them can change an input of the
# index. Everything else of a write passes by the session.
RSpec.describe Embeddings::SourceChanges::BulkWrites, :aggregate_failures do
  let(:tree) { Embeddings::SourceChanges::Tree }

  describe '.changes' do
    it 'names the columns of a hash with their values' do
      expect(described_class.changes(Note, { create_embeddings: false, 'title' => 'Other' })).to eq('create_embeddings' => false, 'title' => 'Other')
    end

    it 'names every column a statement mentions, as a whole word and in any case, with an unknown value' do
      expect(described_class.changes(CodeSymbol, 'QUALIFIED_NAME = signature')).to eq('qualified_name' => :unknown, 'signature' => :unknown)
      expect(described_class.changes(CodeSymbol, ['name = ?', 'qualified_name'])).to eq('name' => :unknown)
      expect(described_class.changes(MeetingAnalysis, 'embeddings_creation_flag = true')).to eq('embeddings_creation_flag' => :unknown)
    end
  end

  describe 'what concerns a source' do
    let(:session) { Embeddings::SourceChanges::Session.new(participant: nil) }

    def parts(node) = [*node.above.keys, *node.pointer, *node.content, *node.release.keys, *node.gate.keys, *node.state, 'organisation_id']

    it 'is a change of any column a node names, in each of its parts' do
      tree::NODES.each do |name, node|
        parts(node).each { |column| expect(session.concerns?(name.constantize, { column => nil })).to be(true), "#{name}.#{column}" }
      end
    end

    it 'is no change of any other column' do
      tree::NODES.each do |name, node|
        model = name.constantize
        (model.column_names - parts(node)).each { |column| expect(session.concerns?(model, { column => nil })).to be(false), "#{name}.#{column}" }
      end
    end

    it 'is answered for a second model on the table of a source as for the first' do
      expect(session.concerns?(Admin::Project, { 'organisation_id' => nil })).to be(true)
      expect(session.concerns?(Admin::Project, { 'name' => nil })).to be(false)
    end
  end
end
