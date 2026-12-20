# frozen_string_literal: true

# Rails' Ruby schema dumper omits PostgreSQL triggers. Keep their versioned
# installer inside Schema.define so schema:load and db:prepare both run it.
#
# An initializer, not a rake file: the development page "Run pending
# migrations" dumps the schema inside the web server, which loads no rake
# tasks, and wrote schema.rb without the installer.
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

ActiveSupport.on_load(:active_record) do
  ActiveRecord::SchemaDumper.prepend(EmbeddingSchemaDump)
end
