# frozen_string_literal: true

require 'rails_helper'

# A source that changes past Embeddings::SourceChanges leaves a vector behind
# that nobody removes. The concern binds the models; this holds the list of
# them against the registries, the tables and the raw statements in the code.
RSpec.describe EmbeddingSource, :ci_guard do
  let(:tree) { Embeddings::SourceChanges::Tree }

  before { Rails.application.eager_load! }

  it 'binds every model that stands on the table of a source' do
    models = ApplicationRecord.descendants.reject(&:abstract_class?).select { |model| model.name && tree::TYPES.key?(model.table_name) }
    expect(models.map(&:table_name).uniq).to match_array(tree::TYPES.keys)
    expect(models.reject { |model| model < described_class }).to be_empty
  end

  it 'answers the bulk writes of both kinds of relation in every one of them' do
    tree::NODES.each_key do |name|
      described_class::RELATIONS.each do |relation|
        delegate = name.constantize.relation_delegate_class(relation)
        %i[update_all delete_all insert_all insert_all! upsert_all].each do |write|
          expect(delegate.instance_method(write).owner).to eq(Embeddings::SourceChanges::BulkWrites), "#{name} #{relation} #{write}"
        end
      end
    end
  end

  # The proxy of an association hands every other write to the relation of its
  # association (ActiveRecord::Associations::CollectionProxy).
  it 'sends the update_all of an association through the relation of the association' do
    tree::NODES.each_key do |name|
      proxy = name.constantize.relation_delegate_class(ActiveRecord::Associations::CollectionProxy)
      expect(proxy.instance_method(:update_all).owner).to eq(Embeddings::SourceChanges::BulkWrites::Proxy), name
      %i[delete_all insert_all insert_all! upsert_all].each do |write|
        expect(proxy.instance_method(write).owner).to eq(ActiveRecord::Associations::CollectionProxy), "#{name} #{write}"
      end
    end
  end

  it 'knows every owner and every input of the index' do
    known = Embeddings::ContentTypes.entries.map(&:model_name) + Embeddings::OrganisationReindexer::TARGETS.pluck(:model)
    expect(known - tree::NODES.keys).to be_empty
  end

  it 'names only columns the tables have, and every foreign key between two sources' do
    tree::NODES.each do |name, node|
      model = name.constantize
      expect(node.columns - model.column_names).to be_empty, name
      keys = ApplicationRecord.connection.foreign_keys(model.table_name).select { |key| tree::TYPES.key?(key.to_table) }
                              .to_h { |key| [key.column, tree::TYPES.fetch(key.to_table)] }
      expect(node.above.merge(node.pointer.index_with('DocumentVersion'))).to include(keys), "#{name}: #{keys}"
    end
  end

  # A statement written by hand passes every model. These are all there are.
  describe 'raw statements' do
    let(:known) do
      # Renumbers versions: the number is no part of any input.
      { 'app/services/documents/number_versions.rb' => 1 }
    end

    it 'writes a source by hand nowhere else' do
      tables = tree::TYPES.keys.join('|')
      write = /\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM|TRUNCATE(?:\s+TABLE)?|COPY)\s+"?(?:#{tables})\b/i
      found = Rails.root.glob('{app,lib}/**/*.{rb,rake,erb}').filter_map do |path|
        count = path.readlines.reject { |line| line.strip.start_with?('#') }.join.scan(write).size
        [path.relative_path_from(Rails.root).to_s, count] if count.positive?
      end
      expect(found.to_h).to eq(known)
    end
  end
end
