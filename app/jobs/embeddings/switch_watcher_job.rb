# frozen_string_literal: true

module Embeddings
  # Carries every organisation's staged embedding switch to its end — the step that
  # makes P4a's trigger self-sustaining (KI-Pakete P4d, doc/ki_pakete_p4_plan.md E2).
  #
  # Until now nothing finished what a package choice started: Actors::SelectAiPackage
  # enqueues the build, and Actors::FlipEmbeddingModel had only two callers, both in
  # lib/tasks/embeddings.rake. A customer switch would have run, cost quota, and then
  # sat in `configured != active` forever — search reading from the old space for good.
  #
  # A WATCHER rather than a job chain (E2): the flip is a CONDITION ("the target space
  # is complete"), not a moment. Conditions get asked, not hung off the end of a chain
  # that snaps when a job dies — and dying is the normal case here, since the indexing
  # queue declares no retry.
  #
  # It does BOTH halves of that promise: flip what is ready, and re-drive the build for
  # what is not. A watcher that only ever flipped would wait forever on a dead build
  # while the customer watches a progress hint that never moves.
  #
  # Candidate selection (E2.1): a deliberately over-inclusive SQL prefilter plus an
  # authoritative Ruby check. The prefilter is a HINT, never an answer — over-inclusive
  # costs one discarded check, under-inclusive loses an organisation forever.
  class SwitchWatcherJob < ApplicationJob
    queue_as :default

    def perform
      Organisation.where(ai_enabled: true).find_each { |organisation| advance(organisation) }
    end

    private

    # Resolve each candidate under the same lock as a package selection.
    # Do the expensive corpus checks outside the lock. The actor rechecks
    # the grant immediately before moving the pointer.
    def advance(organisation)
      ActsAsTenant.with_tenant(organisation) do
        next unless Lalabase::Llm::Factory.embedding_switch_pending?(organisation)

        target = Embeddings::EnsureSpace.call(organisation:, staged: true)
        attempt_flip(organisation, target) if target
      end
    rescue Lalabase::Llm::Provider::Error => e
      Rails.logger.warn("#{self.class}: organisation #{organisation.id} skipped — #{e.class}")
    rescue StandardError => e
      Rails.logger.error("#{self.class}: organisation #{organisation.id} skipped — #{e.class}")
    end

    def attempt_flip(organisation, target_space)
      result = Actors::FlipEmbeddingModel.call(organisation:, target_space:, current_user: nil, staged: true)
      return if result.success?

      return unless result.code == :incomplete_target

      organisation.with_lock do
        factory = Lalabase::Llm::Factory
        next unless organisation.ai_enabled? && factory.embedding_switch_pending?(organisation)
        next unless factory.embedding_space_for(organisation, space: :configured) == target_space.triple

        credential = factory.embedding_billing_credential(organisation)
        Lalabase::Llm::Gate.ensure_within_quota!(organisation, credential:)
        Embeddings::ReindexOrganisationJob.perform_later(organisation)
      end
    rescue Lalabase::Llm::QuotaExceededError
      Rails.logger.info("#{self.class}: organisation #{organisation.id} — switch paused, AI quota exhausted")
    end
  end
end
