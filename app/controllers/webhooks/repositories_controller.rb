# frozen_string_literal: true

module Webhooks
  # Receives GitHub push webhooks and triggers an incremental re-index
  # (RepoReindexJob) for the affected repository.
  #
  # Security model:
  # - Public endpoint (no session, no CSRF). The ONLY proof of authenticity is
  #   the per-repo HMAC secret, verified over the RAW request body.
  # - Lookup runs WITHOUT a tenant: a webhook carries no session, so the repo
  #   UUID in the path is the sole identifier.
  # - "Repo not found", "no secret configured", "missing signature" and "bad
  #   signature" ALL return a bare 401 with no body, so the response can't be
  #   used to discover which repo UUIDs exist (no enumeration oracle).
  # - The payload is parsed and trusted only AFTER the signature verifies.
  # - Idempotent per GitHub delivery: a push that would enqueue a reindex is recorded
  #   by its X-GitHub-Delivery id first (WebhookDelivery), and a delivery recorded
  #   before is answered 200 {"status":"duplicate"} without a second job. GitHub signs
  #   the body only, so the delivery id is the replay protection; there is no
  #   timestamp to check. A request without the header is processed as it always was.
  class RepositoriesController < ApplicationController
    GITHUB_EVENT_HEADER     = 'X-GitHub-Event'
    GITHUB_DELIVERY_HEADER  = 'X-GitHub-Delivery'
    GITHUB_SIGNATURE_HEADER = 'X-Hub-Signature-256'
    SIGNATURE_PREFIX        = 'sha256='
    PUSH_EVENT              = 'push'
    # GitHub sends this all-zero SHA as `after` when a branch is deleted. There
    # is no commit to clone/index at that ref, so we accept-and-ignore it
    # instead of enqueuing a job that would only fail on checkout.
    BLANK_SHA = ('0' * 40).freeze

    skip_before_action :verify_authenticity_token
    skip_before_action :authenticate_user!

    def create
      repo = find_repository
      return reject unless repo && valid_signature?(repo)

      # Signature verified — the body is now trusted.
      return head :no_content unless github_event == PUSH_EVENT

      payload = JSON.parse(raw_body)
      return head :no_content unless default_branch_push?(repo, payload)

      after_sha = payload['after'].to_s
      return head :no_content if ignorable_sha?(after_sha)

      delivery = record_delivery(repo)
      return render(json: { status: 'duplicate' }, status: :ok) if delivery == :duplicate

      enqueue_reindex(repo, after_sha, delivery)
      head :accepted
    rescue JSON::ParserError
      head :bad_request
    end

    private

    def find_repository
      ActsAsTenant.without_tenant { ProjectRepository.find_by(id: params[:id]) }
    end

    def valid_signature?(repo)
      secret = repo.webhook_secret
      return false if secret.blank? # legacy repo never set up → cannot authenticate

      received = request.headers[GITHUB_SIGNATURE_HEADER].to_s
      return false if received.blank?

      expected = SIGNATURE_PREFIX + OpenSSL::HMAC.hexdigest('SHA256', secret, raw_body)
      ActiveSupport::SecurityUtils.secure_compare(received, expected)
    end

    # The id of the new WebhookDelivery row, :duplicate when this delivery was recorded
    # before, nil without a delivery id: another sender or a hand-made request carries
    # none, nothing tells its redelivery apart, and it is processed as before.
    def record_delivery(repo)
      delivery_id = request.headers[GITHUB_DELIVERY_HEADER].to_s
      return if delivery_id.blank?

      WebhookDelivery.record_first(repository: repo, delivery_id: delivery_id, event: github_event) || :duplicate
    end

    # A job that was not enqueued (refused by the queue, or raised) must not leave its
    # delivery recorded: GitHub's redelivery of it would be answered as a duplicate, and
    # the push never indexed.
    def enqueue_reindex(repo, after_sha, delivery)
      enqueued = Embeddings::SourceChanges.pass_on(RepoReindexJob, repo, after_sha: after_sha)
    ensure
      WebhookDelivery.where(id: delivery).delete_all if delivery && !enqueued
    end

    def default_branch_push?(repo, payload)
      payload['ref'] == "refs/heads/#{repo.default_branch}"
    end

    def ignorable_sha?(sha)
      sha.blank? || sha == BLANK_SHA
    end

    def github_event
      request.headers[GITHUB_EVENT_HEADER].to_s
    end

    # Raw body bytes for the HMAC — NEVER the parsed params: the signature is
    # over the exact bytes GitHub sent. Memoised + rewound so the verification
    # and the later JSON.parse read the same bytes.
    def raw_body
      @raw_body ||= request.body.read.tap { request.body.rewind }
    end

    def reject
      Rails.logger.warn("Webhooks::Repositories rejected id=#{params[:id]} from #{request.remote_ip}")
      head :unauthorized
    end
  end
end
