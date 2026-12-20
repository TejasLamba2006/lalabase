# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('db/migrate/20261220120000_create_embedding_generations')
require_relative 'embedding_schema_helpers'

# CI starts from schema.rb. Replay the upgrade in a separate namespace and
# compare the database objects, including the triggers Rails cannot dump.
RSpec.describe CreateEmbeddingGenerations, :ci_guard do
  include EmbeddingSchemaHelpers

  def definitions
    db.select_values(<<~SQL).sort
      SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid IN (#{tables})
      UNION ALL SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE NOT tgisinternal AND tgrelid IN (#{tables})
      UNION ALL SELECT pg_get_indexdef(indexrelid) FROM pg_index WHERE indrelid IN (#{tables})
    SQL
  end

  def tables
    "'embedding_generations'::regclass, 'embedding_vectors'::regclass, 'embedding_transitions'::regclass"
  end

  it 'installs the same constraints, indexes and triggers through both paths and protects migrated rows' do
    loaded = definitions
    namespace = "embedding_migration_#{SecureRandom.hex(6)}"
    db.transaction(requires_new: true) do
      db.execute("CREATE SCHEMA #{namespace}")
      db.execute("SET LOCAL search_path TO #{namespace}, public")
      db.execute('CREATE TABLE organisations (id uuid PRIMARY KEY)')
      migration = described_class.new
      migration.verbose = false
      migration.migrate(:up)
      expect(definitions.map { |definition| definition.gsub("#{namespace}.", 'public.') }).to eq(loaded)

      owner = Organisation.new(id: SecureRandom.uuid)
      insert_row(:organisations, id: owner.id)
      generation(owner)
      rejects { db.execute("UPDATE embedding_generations SET embedding_model = 'changed'") }
      expect { migration.migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration)
      raise ActiveRecord::Rollback
    end
  end

  # The development page "Run pending migrations" dumps the schema inside the
  # web server, which loads no rake tasks. A process of its own, because this
  # one may have loaded them for another spec.
  it 'keeps the trigger installer in a schema dumped outside rake' do
    script = <<~RUBY
      raise 'rake tasks loaded' if defined?(Rake::Task) && Rake::Task.tasks.any?
      ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, $stdout)
    RUBY
    output, status = Open3.capture2e({ 'RAILS_ENV' => 'test' }, 'bin/rails', 'runner', script, chdir: Rails.root.to_s)
    expect(status).to be_success, output
    # Inside Schema.define, where `connection` exists: the last lines before its end.
    expect(output).to match(/^  require_relative 'embedding_integrity_v1'\n  EmbeddingIntegrityV1\.install\(connection\)\nend\n\z/)
  end
end
