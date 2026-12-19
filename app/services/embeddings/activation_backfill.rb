# frozen_string_literal: true

module Embeddings
  # Runs once when an organisation ACTIVATES the AI opt-in (D2 review
  # decision): everything the pipelines deliberately skipped while AI was off
  # must catch up, or RAG chat and semantic search stay silently incomplete.
  #
  # Three halves by now:
  # 0. The vector-space POINTER (KI-Pakete P4b precondition 3). Nothing gave a newly
  #    activated org an active_embedding_space_id: the column's only writers were
  #    Actors::FlipEmbeddingModel — which only ever runs for an org that already has a
  #    staged switch to finish — and the one-off `embeddings:backfill_spaces` task.
  #    See #ensure_active_space_pointer.
  # 1. Content embeddings — delegates to EmbeddingReprocessingService, which
  #    only enqueues records whose embeddings_creation_flag is still unset.
  #    Cost is proportional to what was actually missed.
  # 2. Repo indexes — the indexer settles indexes as failed-with-marker while
  #    AI is off (JobSupport#ai_enabled_or_settle_index!), and connect-created
  #    indexes may still sit at 'pending' if their job never ran. Exactly those
  #    two states are re-enqueued; real failures (other error_message) are NOT
  #    retried here — retrying e.g. an auth failure would just fail again and
  #    hide the actionable error from the admin.
  #
  # Extracted from AiSettingsController#activate so the revive filter is unit-
  # testable without request-level after_commit timing interference.
  class ActivationBackfill
    def self.call(organisation)
      new(organisation).call
    end

    def initialize(organisation)
      @organisation = organisation
    end

    # @return [Hash] the EmbeddingReprocessingService result ({success:, total_jobs:, …}).
    #   RETURNED rather than discarded: that service reports its refusals (AI off, quota
    #   exhausted) and its own rescue in the RETURN VALUE, never by raising. Dropping it
    #   here made a catch-up that enqueued nothing indistinguishable from one that enqueued
    #   five hundred, and the caller then announced plain success either way. The repo-index
    #   revive stays a side effect: it has no failure to report that is not already logged.
    def call
      # BEFORE the embedding work, so the pointer already names the space those
      # vectors land in (writes go to the CONFIGURED triple, which is exactly what
      # EnsureSpace resolves).
      @organisation.with_lock { ensure_active_space_pointer if @organisation.ai_enabled? }
      result = EmbeddingReprocessingService.new(@organisation).call
      revive_gate_settled_repository_indexes
      result
    end

    # The decision point of the revive half, kept as a PURE class method so the
    # filter can be unit-tested with plain ProjectIndex instances — no repo
    # factories, whose connect callback enqueues jobs and muddies spy counts.
    def self.revivable_index?(index)
      return false if index.nil?
      return true if index.status == 'pending'

      index.status == 'failed' &&
        index.error_message == Lalabase::Indexer::JobSupport::AI_DISABLED_ERROR_MESSAGE
    end

    private

    # Initialise the reader only for an explicitly selected destination.
    # An existing pointer survives reactivation. Its use still depends on
    # current access, and a missing choice must not prevent chat opt-in.
    def ensure_active_space_pointer
      return if @organisation.active_embedding_space_id.present?

      space = ::Embeddings::EnsureSpace.call(organisation: @organisation)
      # update_column, matching Actors::FlipEmbeddingModel: this is a pointer move, not
      # a state change of the organisation — no validations, no callbacks.
      @organisation.update_column(:active_embedding_space_id, space.id)
      Rails.logger.info("Embeddings::ActivationBackfill: organisation #{@organisation.id} " \
                        "now serves from #{space.label}")
    rescue StandardError => e
      Rails.logger.warn("Embeddings::ActivationBackfill: organisation #{@organisation.id} " \
                        "activated WITHOUT a vector-space pointer (#{e.class}). " \
                        'Staged switches are unavailable until it has one — run ' \
                        "\"embeddings:backfill_spaces[#{@organisation.id}]\" once credentials resolve.")
    end

    def revive_gate_settled_repository_indexes
      # Without the operator switch the indexer job would skip anyway — don't enqueue
      # guaranteed no-ops.
      return unless @organisation.code_indexing?
      return if EmbeddingReprocessingService.pause_reason(@organisation)

      ProjectRepository.where(organisation: @organisation).includes(:project_index).find_each do |repo|
        next unless self.class.revivable_index?(repo.project_index)

        ProjectIndexerJob.perform_later(repo)
      end
    end
  end
end
