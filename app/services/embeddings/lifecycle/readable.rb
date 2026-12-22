# frozen_string_literal: true

# Which vectors of a generation may answer a search, as conditions of the statement.
# Entry point: call
module Embeddings
  class Lifecycle
    # A vector exists only for an input that passed every rule in Ruby, and a
    # change that touches a rule removes it. This is the second look, on the
    # rows as they stand now: the source, its parents, its release and its text.
    # It stands in front of the LIMIT, so a row that may not answer never takes
    # the place of one that may.
    #
    # The releases come from ContentTypes, the hash from the reindexer. Nothing
    # here words a rule of its own.
    module Readable
      module_function

      # sources: a relation on the class of one vector type, already narrowed
      # to what the person asking may read.
      def call(sources:, org:, generation_id:, dims:)
        klass = sources.klass
        return sources.none if klass != Fragment && !org.code_indexing?

        sources.joins("INNER JOIN embedding_vectors ON embedding_vectors.embeddable_id = #{klass.table_name}.id")
               # Spelled like the predicate of the partial indexes.
               .where('embedding_vectors.embeddable_type = ? AND embedding_vectors.embedding_dims = ?', klass.name, dims)
               .where('embedding_vectors.organisation_id = ? AND embedding_vectors.generation_id = ?', org.id, generation_id)
               .where("embedding_vectors.source_hash = #{OrganisationReindexer.source_hash_expression(klass).to_sql}")
               .where(klass.table_name => { organisation_id: org.id })
               .where(released(klass))
      end

      def released(klass)
        case klass.name
        when 'Fragment' then "(#{ContentTypes.entries.map { |entry| owner(entry) }.join(' OR ')}) AND #{one_version}"
        when 'CodeSymbol'
          exists('project_repositories', 'JOIN projects ON projects.id = project_repositories.project_id',
                 'project_repositories.id = code_symbols.project_repository_id', 'code_symbols')
        when 'ProjectCapability', 'ProjectLayer4Vision'
          exists('projects', nil, "projects.id = #{klass.table_name}.project_id", klass.table_name)
        else raise Refused, :invalid_input
        end
      end
      private_class_method :released

      def owner(entry)
        joins = [entry.join, entry.project_join, "JOIN projects ON projects.id = #{entry.project_column}"].compact.join(' ')
        found = exists(entry.table, joins, "#{entry.table}.id = fragments.fragmentable_id AND (#{entry.opt_in})", 'fragments')
        "(fragments.fragmentable_type = '#{entry.model_name}' AND #{found})"
      end
      private_class_method :owner

      # The project stands for the parents in between: each of them hangs on it.
      def exists(table, joins, condition, source)
        "EXISTS (SELECT 1 FROM #{table} #{joins} WHERE #{condition} " \
          "AND #{table}.organisation_id = #{source}.organisation_id AND projects.organisation_id = #{source}.organisation_id)"
      end
      private_class_method :exists

      # A text that is being replaced has fragments of two versions.
      def one_version
        "fragments.version_token <> '' AND NOT EXISTS (SELECT 1 FROM fragments sibling " \
          'WHERE sibling.fragmentable_type = fragments.fragmentable_type AND sibling.fragmentable_id = fragments.fragmentable_id ' \
          'AND sibling.version_token IS DISTINCT FROM fragments.version_token)'
      end
      private_class_method :one_version
    end
  end
end
