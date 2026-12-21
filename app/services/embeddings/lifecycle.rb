# frozen_string_literal: true

# Decide which generation may serve and serialize explicit changes for one tenant.
# Entry point: resolve, preview, approve, execute, embed, current?
module Embeddings
  # Internal only. Reads use a fresh snapshot. Each command owns its commit,
  # including the deferred predecessor check. Never wrap transport in either.
  class Lifecycle
    class Refused < StandardError
      def reason = message.to_sym
    end

    Subject = Data.define(:organisation_id, :from_activation_id, :kind, :approver_kind, :approved_by_id, :package_id,
                          :target, :tariff, :scope, :keep_source, :restore_activation_id, :restore_generation_id)
    Command = Data.define(:order, :actor_kind, :actor_id, :reason, :units, :batch_id)
    Offer = Data.define(:id, :subject, :tier_key, :selection, :history_size, :price, :seal)
    Route = Data.define(:organisation_id, :role, :activation_id, :generation_id, :target, :package_id,
                        :order_id, :attempt, :state, :history_size, :reason)
    Decision = Data.define(:activation_id, :active, :proposal, :proposal_error, :recipient_change, :order,
                           :approved, :reader, :writer, :build, :action, :gap)
    Order = Data.define(:organisation_id, :id, :from_activation_id, :target_generation_id, :state, :attempt,
                        :reserved_units, :limit_units, :inflight_batch, :reason)

    def initialize(organisation_id:, authority: Authority.new)
      raise Refused, :invalid_organisation unless Lifecycle.uuid?(organisation_id)
      raise Refused, :missing_authority unless authority.is_a?(Authority)

      @organisation_id = organisation_id
      @authority = authority
    end

    def self.uuid?(value)
      value.is_a?(String) && Preflight::Recipient::UUID.match?(value)
    end

    def preview(**options)
      snapshot { |store| Commands.new(store:).preview(**options) }
    end

    def approve(offer:, actor:)
      snapshot(write: true) { |store| Commands.new(store:).approve(offer:, actor:) }
    end

    def execute(action, actor:, order:, **options)
      snapshot(write: true) { |store| Commands.new(store:).execute(action, actor:, order:, **options) }
    end

    def resolve
      snapshot { |store| Resolution.new(store:).decision }
    end

    Result = Data.define(:route, :vectors, :total_tokens)

    def embed(route:, input:)
      result = Lalabase::Llm::Factory.embed_generation(self, route:, input:)
      Result.new(route, result.fetch(:embeddings), result.fetch(:total_tokens))
    end

    # Used only by the factory, before building the client and again inside
    # the adapter guard. The block must finish before the HTTP request.
    def with_transport_access(route)
      raise Refused, :stale unless route.is_a?(Route) && !route.reason && %i[reader writer build].include?(route.role)

      snapshot do |store|
        live = Resolution.new(store:).decision.public_send(route.role)
        raise Refused, :stale unless route == live
        raise Refused, :unsupported_adapter unless live.target.provider == AiCredential::PROVIDER_OPENAI_COMPATIBLE

        package = store.package(live.package_id)
        credential = package&.embedding_credential
        raise Refused, :billable if credential && (credential.included_in_quota? || credential.embedding_cost_per_1m_cents != 0)

        building = live.role != :reader && %w[building ready].include?(live.state)
        raise Refused, :billable if building && store.pending.limit_units.positive?

        @authority.allow_transport!(live)
        yield store.org, package if block_given?
        nil
      end
    end

    def current?(route)
      with_transport_access(route)
      true
    rescue Refused
      false
    end

    private

    def snapshot(write: false)
      raise Refused, :transaction_open if ApplicationRecord.connection.transaction_open?

      Rails.logger.silence do
        ApplicationRecord.uncached do
          ApplicationRecord.transaction(isolation: write ? :read_committed : :repeatable_read) do
            ApplicationRecord.connection.execute('SET TRANSACTION READ ONLY') unless write
            org = Organisation.lock(write).find_by(id: @organisation_id) || raise(Refused, :invalid_organisation)
            ActsAsTenant.with_tenant(org) { yield Store.new(org:, authority: @authority, write:) }
          end
        end
      end
    rescue ActiveRecord::StatementInvalid, ActiveRecord::RecordNotSaved, ActiveRecord::RecordInvalid
      raise Refused.new(:conflict), cause: nil
    end
  end
end
