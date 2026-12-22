# frozen_string_literal: true

# The writes of a relation that run no callback, answered like every other change.
# Entry point: update_all, delete_all, insert_all, insert_all!, upsert_all
module Embeddings
  module SourceChanges
    # Part of the relations of a source (EmbeddingSource). `insert`, `upsert`,
    # `delete_by`, `touch_all`, a batch and the dependents of an association end
    # in one of these five.
    module BulkWrites
      # A collection proxy runs update_all as a relation of its own, and with it
      # touch_all and update_counters. This sends it through the relation of its
      # association, where BulkWrites answers it, and unloads the proxy after
      # it as Rails does.
      module Proxy
        def update_all(updates)
          scope.update_all(updates).tap { reset }
        end
      end

      UPDATE = ActiveRecord::Relation.instance_method(:update_all)
      DELETE = ActiveRecord::Relation.instance_method(:delete_all)

      # What an update sets, column => value. In SQL text a mention is enough,
      # and what it sets stays unknown.
      def self.changes(klass, updates)
        return updates.to_h { |name, value| [klass.attribute_aliases.fetch(name.to_s, name.to_s), value] } if updates.is_a?(Hash)

        text = Array(updates).first.to_s
        klass.column_names.select { |name| text.match?(/\b#{Regexp.escape(name)}\b/i) }.index_with(:unknown)
      end

      def update_all(updates)
        session = SourceChanges.current
        changes = BulkWrites.changes(klass, updates) if session
        return super unless session&.concerns?(klass, changes)

        session.revise_all(self, changes) { |rows| UPDATE.bind_call(rows, updates) }
      end

      def delete_all
        session = SourceChanges.current
        return super unless session

        session.revise_all(self, nil) { |rows| DELETE.bind_call(rows) }
      end

      def insert_all(attributes, returning: nil, **)
        inserting(attributes, returning) { |answer| super(attributes, returning: answer, **) }
      end

      def insert_all!(attributes, returning: nil, **)
        inserting(attributes, returning) { |answer| super(attributes, returning: answer, **) }
      end

      def upsert_all(attributes, returning: nil, **)
        changes = attributes.flat_map(&:keys).map(&:to_s).uniq.index_with(:unknown).except('id', 'organisation_id')
        inserting(attributes, returning, changes:) { |answer| super(attributes, returning: answer, **) }
      end

      private

      # While somebody takes part, the answer always names the ids.
      def inserting(attributes, returning, changes: nil)
        session = SourceChanges.current
        return yield(returning) unless session

        organisations = attributes.map { |row| row.fetch(:organisation_id) { row['organisation_id'] } }
        organisations += [scope_for_create['organisation_id'], ActsAsTenant.current_tenant&.id]
        session.inserted(klass, organisations, changes:) { yield([:id, *Array(returning)].uniq(&:to_s)) }
      end
    end
  end
end
