# frozen_string_literal: true

# Answers each change of a source while somebody takes part.
# Entry point: join, revise, revise_all, revise_part, inserted, look_again
module Embeddings
  module SourceChanges
    # The order of every change: the lock of the organisation, then what is
    # affected while it can still be found, then the change itself. The vectors
    # go in that same transaction, so an error brings both back.
    class Session
      SLICE = 1000

      delegate :accept, :write, to: :@participant

      def initialize(participant:)
        @participant = participant
        @held = {}.compare_by_identity
        @open = {}.compare_by_identity
        @changed = books
        @again = books
      end

      def join(*organisation_ids)
        missing = organisation_ids.compact.uniq.reject { |id| held?([:lock, id]) }
        return if missing.empty?

        @participant.join(missing)
        missing.each { |id| hold([:lock, id]) }
      end

      # Whether a change of these columns can change what the index is made from.
      def concerns?(klass, changes)
        Tree.node(Tree.type_of(klass)).columns.intersect?(changes.keys)
      end

      # One record. changes: column => new value, nil when the row goes.
      def revise(record, changes)
        type = Tree.type_of(record.class)
        organisation_id = record.organisation_id_in_database || record.organisation_id
        join(organisation_id)
        if changes
          rebind(type, [record.id], organisation_id, changes)
        else
          remove(type, [record.id], organisation_id, record.attributes)
        end
      end

      # Rows without callbacks, a slice at a time. The change is narrowed to
      # the rows that were answered for: one that starts to match in between
      # was not there yet when this began.
      def revise_all(relation, changes)
        type = Tree.type_of(relation.klass)
        conditions = relation.where_values_hash
        relation.klass.transaction do
          join(*organisations(relation, conditions))
          affected(relation).each_slice(SLICE).sum do |slice|
            slice.group_by(&:last).each do |organisation_id, rows|
              ids = rows.map(&:first)
              join(organisation_id)
              changes ? rebind(type, ids, organisation_id, changes) : remove(type, ids, organisation_id, conditions)
            end
            yield relation.except(:order, :limit, :offset).where(id: slice.map(&:first))
          end
        end
      end

      # New rows, or rows an upsert may have changed: which ones the database
      # tells only afterwards.
      def inserted(klass, organisation_ids, changes: nil)
        type = Tree.type_of(klass)
        klass.transaction do
          join(*organisation_ids)
          yield.tap do |result|
            written = type.constantize.unscoped.where(id: result.pluck('id')).pluck(:id, :organisation_id)
            written.group_by(&:last).each do |organisation_id, rows|
              ids = rows.map(&:first)
              changes ? rebind(type, ids, organisation_id, changes) : created(type, ids, organisation_id)
            end
          end
        end
      end

      # A fragment is made by the work on its owner, which goes on with it.
      def created(type, ids, organisation_id)
        deliver(organisation_id, type, ids) if type != 'Fragment' && [*Tree::INPUTS, *Tree::OWNERS].include?(type)
      end

      # The formatted text or the file of an owner, kept in a table of its own.
      # A new file is read by a job of its own, which then tells of the text.
      def revise_part(type, id, renewed:)
        return unless Tree::OWNERS.include?(type)

        organisation_id = type.constantize.unscoped.where(id:).pick(:organisation_id)
        return unless organisation_id

        join(organisation_id)
        withdraw(organisation_id, Tree.parts(type, Tree.rows(type, organisation_id).where(id:), organisation_id))
        deliver(organisation_id, type, [id]) if renewed
      end

      def look_again(rows, organisation_id)
        look_at([[Tree.type_of(rows.klass), rows]], organisation_id, into: @again)
      end

      # Kept until the last change of the outermost commit is counted, so what
      # is written several times is told once. A change that is rolled back, a
      # savepoint included, is never told. One whose transaction is over without
      # an answer was cut off by an error after the commit, and is not waited for.
      def deliver(organisation_id, type, ids, into: @changed)
        transaction = ApplicationRecord.current_transaction
        change = [organisation_id, type, ids]
        @open.delete_if { |_, earlier| earlier.closed? }
        @open[change] = transaction
        transaction.after_rollback { @open.delete(change) }
        transaction.after_commit do
          @open.delete(change)
          into[organisation_id][type].merge(ids)
          tell if @open.empty?
        end
      end

      private

      # organisation => type => ids
      def books
        Hash.new { |all, organisation_id| all[organisation_id] = Hash.new { |types, type| types[type] = Set.new } }
      end

      def rebind(type, ids, organisation_id, changes)
        return remove(type, ids, organisation_id, {}) if changes.key?('organisation_id')

        node = Tree.node(type)
        rows = Tree.rows(type, organisation_id).where(id: ids)
        withdraw(organisation_id, Tree.parts(type, rows, organisation_id), revoked: true) if closed?(node.release, changes)
        withdraw(organisation_id, inputs(Tree.below(type, rows, organisation_id), organisation_id), revoked: true) if closed?(node.gate, changes)
        if node.place.intersect?(changes.keys)
          move(type, Tree.family(type, rows, organisation_id), organisation_id)
        elsif node.content.intersect?(changes.keys)
          renew([[type, rows]], organisation_id)
        end
        look_at([[type, rows]], organisation_id) if opened?(node.release, changes)
        look_at(Tree.below(type, rows, organisation_id), organisation_id) if opened?(node.gate, changes)
      end

      def tell
        changed, again = [@changed, @again].map do |all|
          all.to_h { |organisation_id, types| [organisation_id, types.transform_values(&:to_a)] }.tap { all.clear }
        end
        (changed.keys | again.keys).each do |organisation_id|
          @participant.deliver(organisation_id, changed.fetch(organisation_id, {}), again: again.fetch(organisation_id, {}))
        end
      end

      # Anything but the plain value that opens counts as closed, so does an
      # expression only the database can work out.
      def closed?(release, changes)
        release.any? { |column, open| changes.key?(column) && !changes[column].eql?(open) }
      end

      def opened?(release, changes)
        release.any? { |column, open| changes.key?(column) && changes[column].eql?(open) }
      end

      def move(type, rows, organisation_id)
        renew([[type, rows], *Tree.below(type, rows, organisation_id)], organisation_id)
      end

      # The rows stay. What was made from them goes, and they are looked at again.
      def renew(branch, organisation_id)
        withdraw(organisation_id, inputs(branch, organisation_id))
        look_at(branch, organisation_id)
      end

      def look_at(branch, organisation_id, into: @changed)
        branch.flat_map { |type, rows| named(type, rows) }.group_by(&:first).each do |type, pairs|
          deliver(organisation_id, type, pairs.map(&:last).uniq.sort, into:)
        end
      end

      # A fragment is made by its owner.
      def named(type, rows)
        if type == 'Fragment'
          rows.distinct.pluck(:fragmentable_type, :fragmentable_id).select { |owner, _| Tree::OWNERS.include?(owner) }
        elsif Tree::OWNERS.include?(type) || Tree::INPUTS.include?(type)
          rows.ids.map { |id| [type, id] }
        else
          []
        end
      end

      # What hangs on a row that goes was answered for with it. Its dependents
      # come by one at a time and need no second statement each.
      def remove(type, ids, organisation_id, attributes)
        unless gone_with_parent?(type, attributes)
          rows = Tree.rows(type, organisation_id).where(id: ids)
          withdraw(organisation_id, inputs([[type, rows], *Tree.below(type, rows, organisation_id)], organisation_id), revoked: true)
          leave_children(type, ids, organisation_id)
        end
        ids.each { |id| hold([:gone, type, id]) }
      end

      # The database sets the parent of a subtask to nil by itself.
      def leave_children(type, ids, organisation_id)
        column = Tree.node(type).above.key(type)
        return unless column

        children = Tree.rows(type, organisation_id).where(column => ids).where.not(id: ids).ids
        move(type, Tree.family(type, Tree.rows(type, organisation_id).where(id: children), organisation_id), organisation_id) if children.any?
      end

      def gone_with_parent?(type, attributes)
        return held?([:gone, *attributes.values_at('fragmentable_type', 'fragmentable_id')]) if type == 'Fragment'

        Tree.node(type).above.any? { |column, above| above != type && held?([:gone, above, attributes[column]]) }
      end

      def inputs(branch, organisation_id)
        branch.flat_map { |type, rows| Tree.parts(type, rows, organisation_id) }
      end

      # revoked: the content may not be found any more, so the rows of the
      # standard index go as well. A record that only moved keeps those.
      def withdraw(organisation_id, sources, revoked: false)
        return if sources.empty?

        @participant.withdraw(organisation_id, sources)
        return unless revoked

        legacy = ContentEmbedding.unscoped.where(organisation_id:)
        sources.each { |source| legacy.purge_for(embeddable_type: source.klass.name, embeddable_ids: source.select(:id)) }
      end

      def organisations(relation, conditions)
        named = Array(conditions['organisation_id'] || ActsAsTenant.current_tenant&.id)
        named.presence || affected(relation).map(&:last)
      end

      def affected(relation)
        table = relation.klass.arel_table
        relation.except(:select, :lock).pluck(table[:id], table[:organisation_id])
      end

      # Bound to the open transaction, a savepoint included: whatever it took
      # is given back when it is rolled back.
      def hold(entry)
        @held.delete_if { |transaction, _| transaction.closed? }
        (@held[ApplicationRecord.current_transaction] ||= Set.new) << entry
      end

      def held?(entry)
        @held.any? { |transaction, entries| transaction.open? && entries.include?(entry) }
      end
    end
  end
end
