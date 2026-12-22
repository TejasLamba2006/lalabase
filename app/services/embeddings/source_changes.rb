# frozen_string_literal: true

# Lets trusted code take part in every change of what a search index is made from.
# Entry point: with, current, join, look_again, pass_on
module Embeddings
  # A vector outlives its source unless somebody removes it in the transaction
  # that changes the source. The writes of the application call no such code by
  # themselves, some of them skip every callback. So the place that writes asks
  # here whether somebody takes part.
  #
  # Nobody does by default: then nothing here runs a statement, and every write
  # is what it was. A participant is an object that trusted code built and holds
  # for the length of a block. No row, no setting and no parameter names one.
  #
  # The models are bound by the concern EmbeddingSource, what hangs on what is
  # in Tree, and one run keeps its books in Session.
  module SourceChanges
    KEY = :embeddings_source_changes

    module_function

    def with(participant)
      previous = current
      raise ArgumentError, 'not a participant' unless participant.is_a?(Participant)

      ActiveSupport::IsolatedExecutionState[KEY] = Session.new(participant:)
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[KEY] = previous
    end

    # The session of the block this runs in, or nil.
    def current
      ActiveSupport::IsolatedExecutionState[KEY]
    end

    # For a transaction that locks rows before it changes one: the lock of the
    # organisation comes first, always.
    def join(organisation_id = ActsAsTenant.current_tenant&.id)
      current&.join(organisation_id)
    end

    # Rows that stay as they are when somebody has their origin read again. Who
    # takes part looks for what is still missing for them, unless that is under
    # way already. Nothing else ever brings back work that was given up.
    def look_again(rows, organisation_id)
      current&.look_again(rows, organisation_id)
    end

    # A repository changed outside: it was connected, somebody pushed, or a
    # person says so. Only the places that know this ask here. Work that merely
    # looks for gaps enqueues the job itself, which then stays what it was.
    # Returns what the queue answered.
    def pass_on(job, repository, **arguments)
      current&.accept(job, repository, arguments) || job.perform_later(repository, **arguments)
    end
  end
end
