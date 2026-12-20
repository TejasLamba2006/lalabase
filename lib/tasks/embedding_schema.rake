# frozen_string_literal: true

# Rails' Ruby schema dumper omits PostgreSQL triggers. Keep their versioned
# installer inside Schema.define so schema:load and db:prepare both run it.
require 'active_record/schema_dumper'

module EmbeddingSchemaDump
  private

  def trailer(stream)
    if @connection.table_exists?(:embedding_generations)
      stream.puts <<~'SCHEMA'.indent(2)
        require_relative 'embedding_integrity_v1'
        EmbeddingIntegrityV1.install(connection)
      SCHEMA
    end
    super
  end
end

ActiveRecord::SchemaDumper.prepend(EmbeddingSchemaDump)
