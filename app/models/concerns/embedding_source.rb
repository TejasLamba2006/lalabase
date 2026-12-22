# frozen_string_literal: true

# A record the search index is made from, or one such records hang on
# (Embeddings::SourceChanges::Tree). Whoever takes part in the changes of the
# sources is asked in front of every write, also in front of those that run no
# callback. Nobody takes part by default, and then none of this runs a statement.
module EmbeddingSource
  extend ActiveSupport::Concern

  # The class methods of a relation that is no proxy. A collection proxy hands
  # its inserts and deletes to the relation of its association, and its
  # update_all through BulkWrites::Proxy.
  RELATIONS = [ActiveRecord::Relation, ActiveRecord::AssociationRelation].freeze

  included do
    before_save :join_source_changes, prepend: true
    before_update { Embeddings::SourceChanges.current&.revise(self, changes_to_save.transform_values(&:last)) }
    after_create { announce_embedding_source }
    before_destroy :revise_removed_source, prepend: true

    RELATIONS.each { |relation| relation_delegate_class(relation).include(Embeddings::SourceChanges::BulkWrites) }
    relation_delegate_class(ActiveRecord::Associations::CollectionProxy).include(Embeddings::SourceChanges::BulkWrites::Proxy)
  end

  # A row that is locked before it is changed: the lock of the organisation comes
  # first here as well. Also behind #with_lock.
  def lock!(*)
    join_source_changes if Embeddings::SourceChanges.current && self.class.connection.transaction_open?
    super
  end

  def update_columns(attributes)
    session = Embeddings::SourceChanges.current
    changes = Embeddings::SourceChanges::BulkWrites.changes(self.class, attributes) if session
    return super unless persisted? && session&.concerns?(self.class, changes)

    self.class.transaction do
      session.revise(self, changes)
      super
    end
  end

  def delete
    session = Embeddings::SourceChanges.current
    return super unless session && persisted?

    self.class.transaction do
      session.revise(self, nil)
      super
    end
  end

  private

  def join_source_changes
    Embeddings::SourceChanges.current&.join(organisation_id_in_database, organisation_id)
  end

  def revise_removed_source
    Embeddings::SourceChanges.current&.revise(self, nil)
  end

  def announce_embedding_source
    session = Embeddings::SourceChanges.current
    session&.created(Embeddings::SourceChanges::Tree.type_of(self.class), [id], organisation_id)
  end
end
