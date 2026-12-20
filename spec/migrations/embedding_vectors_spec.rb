# frozen_string_literal: true

require 'rails_helper'
require_relative 'embedding_schema_helpers'

RSpec.describe 'Embedding vectors', :ci_guard do
  include EmbeddingSchemaHelpers

  let(:org) { create(:organisation, :ai_disabled) }
  let(:other) { create(:organisation, :ai_disabled) }
  let(:source) { source_for(org, :project_capability) }

  def source_for(owner, factory)
    ActsAsTenant.with_tenant(owner) do
      project = create(:project, organisation: owner)
      case factory
      when :fragment
        note = create(:note, project:, organisation: owner, create_embeddings: false)
        create(:fragment, organisation: owner, fragmentable: note)
      when :code_symbol
        create(:code_symbol, project_repository: create(:project_repository, project:))
      else
        create(factory, project:)
      end
    end
  end

  def vector(dims)
    "[#{Array.new(dims, 0.1).join(',')}]"
  end

  def attributes_for_vector(record, generation_id)
    { organisation_id: org.id, generation_id:, embeddable_type: record.class.name, embeddable_id: record.id,
      embedding_dims: 768, embedding: vector(768), source_hash: 'a' * 64, embedded_at: Time.current }
  end

  it 'allows the same source and model triple under two accounts, once per generation' do
    first = attributes_for_vector(source, generation(org))
    second = first.merge(generation_id: generation(org))
    insert_row(:embedding_vectors, **first)
    insert_row(:embedding_vectors, **second)
    expect(db.select_values('SELECT generation_id FROM embedding_vectors')).to contain_exactly(first[:generation_id], second[:generation_id])
    rejects(ActiveRecord::RecordNotUnique) { insert_row(:embedding_vectors, **first) }
  end

  it 'binds each vector to its generation, organisation and dimension' do
    row = attributes_for_vector(source, generation(org))
    foreign_id = generation(other)
    rejects(ActiveRecord::InvalidForeignKey) { insert_row(:embedding_vectors, **row, generation_id: foreign_id) }
    rejects(ActiveRecord::InvalidForeignKey) { insert_row(:embedding_vectors, **row, generation_id: SecureRandom.uuid) }
    rejects(ActiveRecord::InvalidForeignKey) { insert_row(:embedding_vectors, **row, embedding_dims: 1024, embedding: vector(1024)) }
    rejects { insert_row(:embedding_vectors, **row, embedding: vector(1024)) }
  end

  it 'refreshes a vector in place but never moves it to another source or generation of the organisation' do
    generation_id = generation(org)
    insert_row(:embedding_vectors, **attributes_for_vector(source, generation_id))
    where = "WHERE generation_id = '#{generation_id}'"
    db.execute("UPDATE embedding_vectors SET source_hash = '#{'b' * 64}', embedded_at = now() #{where}")
    expect(db.select_value("SELECT source_hash FROM embedding_vectors #{where}")).to eq('b' * 64)
    sibling = source_for(org, :project_capability)
    rejects(ActiveRecord::InvalidForeignKey) do
      db.execute("UPDATE embedding_vectors SET embeddable_id = '#{sibling.id}' #{where}")
    end
    rejects(ActiveRecord::InvalidForeignKey) do
      db.execute("UPDATE embedding_vectors SET generation_id = '#{generation(org)}' #{where}")
    end
  end

  it 'rejects an unsupported source type and a source hash that is no lowercase SHA-256' do
    row = attributes_for_vector(source, generation(org))
    rejects { insert_row(:embedding_vectors, **row, embeddable_type: 'Ticket') }
    ['A' * 64, 'a' * 63, 'g' * 64].each do |source_hash|
      rejects { insert_row(:embedding_vectors, **row, source_hash:) }
    end
  end

  it 'keeps the source type check when the source trigger is gone (defense in depth)' do
    row = attributes_for_vector(source, generation(org))
    rejects do
      db.execute('ALTER TABLE embedding_vectors DISABLE TRIGGER embedding_vector_source')
      insert_row(:embedding_vectors, **row, embeddable_type: 'Ticket')
    end
  end

  it 'goes with its organisation, while its generation can never be deleted from under it' do
    keys = db.foreign_keys(:embedding_vectors).index_by(&:to_table)
    expect(keys.fetch('organisations').on_delete).to eq(:cascade)
    expect(keys.fetch('embedding_generations').on_delete).to be_nil
  end

  %i[fragment code_symbol project_capability project_layer4_vision].each do |factory|
    it "accepts a local #{factory} and rejects a different organisation's source on insert and update" do
      row = attributes_for_vector(source_for(org, factory), generation(org))
      foreign_id = source_for(other, factory).id
      rejects(ActiveRecord::InvalidForeignKey) { insert_row(:embedding_vectors, **row, embeddable_id: foreign_id) }
      insert_row(:embedding_vectors, **row)
      rejects(ActiveRecord::InvalidForeignKey) do
        db.execute("UPDATE embedding_vectors SET embeddable_id = '#{foreign_id}' WHERE generation_id = '#{row[:generation_id]}'")
      end
    end
  end

  Organisation::SUPPORTED_DIMS.each do |dims|
    # The two types with an ANN index, queried with the operator the seam uses.
    %w[Fragment CodeSymbol].each do |type|
      operator = Embeddings::NearestNeighbors::OPERATORS.fetch(Embeddings::NearestNeighbors::METRICS.fetch(type))
      it "can use the partial HNSW index for #{type} at #{dims} dimensions" do
        cast = Embeddings::NearestNeighbors::INDEX_CAST_TYPE.fetch(dims)
        sql = <<~SQL.squish
          SELECT embeddable_id FROM embedding_vectors
          WHERE embeddable_type = '#{type}' AND embedding_dims = #{dims}
          ORDER BY (embedding::#{cast}(#{dims})) #{operator} '#{vector(dims)}'::#{cast}(#{dims})
          LIMIT 15
        SQL
        plan = query_plan(sql, analyze: %w[embedding_vectors], costs: false)
        index = db.indexes(:embedding_vectors).select do |candidate|
          candidate.using == :hnsw && plan.include?("Index Scan using #{candidate.name} on ")
        end.sole
        expect(index.where).to include("'#{type}'", "embedding_dims = #{dims}")
      end
    end
  end
end
