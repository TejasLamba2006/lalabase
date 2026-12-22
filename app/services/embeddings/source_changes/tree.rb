# frozen_string_literal: true

# What hangs on what among the sources of the index, and which column decides about it.
# Entry point: node, below, parts, family
module Embeddings
  module SourceChanges
    # The nine kinds of owners and the inputs that carry a vector come from
    # ContentTypes and OrganisationReindexer. This is what stands above them.
    module Tree
      # above:   column => what the row hangs on
      # pointer: columns that choose which row below counts
      # content: columns the row's own input is made of
      # release: column => the one value with which the row's own input may be found
      # gate:    the same for everything below the row
      # state:   columns that vouch for what stands beside the row. They take
      #          nothing away, and still may not change under a final comparison.
      Node = Data.define(:above, :pointer, :content, :release, :gate, :state) do
        def initialize(above: {}, pointer: [], content: [], release: {}, gate: {}, state: []) = super

        # The row stands elsewhere, and everything below it with it.
        def place = above.keys + pointer

        def columns = [*place, *content, *release.keys, *gate.keys, *state, 'organisation_id']
      end

      OPT_IN = { 'create_embeddings' => true }.freeze
      TEXT = %w[plain_text_version].freeze

      NODES = {
        'Project' => Node.new,
        'ProjectRepository' => Node.new(above: { 'project_id' => 'Project' }),
        'ProjectIndex' => Node.new(above: { 'project_repository_id' => 'ProjectRepository' },
                                   state: %w[status layer_1_status layer_4_status last_indexed_commit]),
        'ProjectIndexRun' => Node.new(above: { 'project_repository_id' => 'ProjectRepository' }),
        'CodeSymbol' => Node.new(above: { 'project_repository_id' => 'ProjectRepository' }, content: %w[signature]),
        'ProjectCapability' => Node.new(above: { 'project_id' => 'Project' }, content: %w[description]),
        'ProjectLayer4Vision' => Node.new(above: { 'project_id' => 'Project' }, content: %w[content]),
        'Note' => Node.new(above: { 'project_id' => 'Project' }, content: TEXT, release: OPT_IN),
        'Ticket' => Node.new(above: { 'project_id' => 'Project', 'parent_id' => 'Ticket' }, content: %w[title]),
        'TicketDocument' => Node.new(above: { 'ticket_id' => 'Ticket' }, content: TEXT, release: OPT_IN),
        # A private comment stays searchable for its recipient. Its files do not.
        'Post' => Node.new(above: { 'ticket_id' => 'Ticket' }, content: TEXT, release: OPT_IN, gate: { 'is_private' => false }),
        'PostDocument' => Node.new(above: { 'post_id' => 'Post' }, content: TEXT, release: OPT_IN),
        # Only the version in front is embedded.
        'Document' => Node.new(above: { 'project_id' => 'Project' }, pointer: %w[current_version_id]),
        'DocumentVersion' => Node.new(above: { 'document_id' => 'Document' }, content: TEXT, release: OPT_IN),
        'DocumentationSet' => Node.new(above: { 'project_id' => 'Project', 'project_repository_id' => 'ProjectRepository' },
                                       state: %w[last_synced_commit]),
        'DocumentationSyncRun' => Node.new(above: { 'documentation_set_id' => 'DocumentationSet' }),
        'DocumentationPage' => Node.new(above: { 'documentation_set_id' => 'DocumentationSet' },
                                        content: %w[markdown_body git_blob_sha], release: { 'removed_at' => nil }),
        'Meeting' => Node.new(above: { 'project_id' => 'Project' }, content: TEXT + %w[notes transcript], release: OPT_IN),
        'MeetingAnalysis' => Node.new(above: { 'meeting_id' => 'Meeting' }, content: %w[content source_context],
                                      release: { 'is_private' => false, 'include_in_search' => true }),
        # Hangs on its owner by type and id, see #parts.
        'Fragment' => Node.new(content: %w[fragmentable_type fragmentable_id version_token plain_text_content])
      }.freeze

      # The column whose text a vector is made of, per kind that has one.
      TEXTS = OrganisationReindexer::TARGETS.to_h { |target| [target.fetch(:model), target.fetch(:text)] }.freeze
      INPUTS = TEXTS.keys.freeze
      OWNERS = ContentTypes.entries.map(&:model_name).freeze
      TYPES = NODES.keys.index_by { |name| name.constantize.table_name }.freeze

      module_function

      def node(type)
        NODES.fetch(type)
      end

      # A second model on the same table answers for the same rows.
      def type_of(klass)
        TYPES.fetch(klass.table_name)
      end

      # Never by the tenant of the moment: a change is answered for the
      # organisation the row belongs to.
      def rows(type, organisation_id)
        type.constantize.unscoped.where(organisation_id:)
      end

      # Everything below these rows, as [type, relation]. Nothing is loaded.
      # Subtasks are not below: they stay when their parent goes.
      def below(type, relation, organisation_id)
        children(type).flat_map do |child, column|
          found = rows(child, organisation_id).where(column => relation.select(:id))
          [[child, found], *below(child, found, organisation_id)]
        end
      end

      def children(type)
        NODES.flat_map { |child, node| node.above.filter_map { |column, above| [child, column] if above == type && child != type } }
      end
      private_class_method :children

      # What of these rows carries a vector, as a relation on its class.
      def parts(type, relation, organisation_id)
        if INPUTS.include?(type) then [relation]
        elsif OWNERS.include?(type)
          [rows('Fragment', organisation_id).where(fragmentable_type: type, fragmentable_id: relation.select(:id))]
        else []
        end
      end

      # A ticket with all its subtasks: whether one is valid is read off the
      # whole line. UNION ends a corrupt circle.
      def family(type, relation, organisation_id)
        return relation unless node(type).above.value?(type)

        rows(type, organisation_id).where("tickets.id IN (WITH RECURSIVE line AS (#{relation.select(:id).to_sql} " \
                                          'UNION SELECT tickets.id FROM tickets JOIN line ON tickets.parent_id = line.id) SELECT id FROM line)')
      end
    end
  end
end
