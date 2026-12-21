# frozen_string_literal: true

# Tenant-scoped records and permission checks for one database transaction.
# Entry point: target, generation, create_order
module Embeddings
  class Lifecycle
    class Store
      class Generation < ApplicationRecord
        self.table_name = 'embedding_generations'
        acts_as_tenant :organisation

        def readonly? = persisted?
      end

      class Transition < ApplicationRecord
        self.table_name = 'embedding_transitions'
        acts_as_tenant :organisation
        attr_readonly :id, :organisation_id, :kind, :from_activation_id, :target_generation_id, :restore_activation_id,
                      :approved_by_id, :approver_kind, :approval, :approved_at, :limit_units

        def receipt
          Order.new(**attributes.symbolize_keys.slice(*Order.members))
        end
      end

      private_constant :Generation, :Transition
      attr_reader :org, :authority, :active, :pending, :history

      def initialize(org:, authority:, write:)
        @org = org
        @authority = authority
        @write = write
        @history = Transition.where(organisation_id: org.id)
        @active = history.lock(write).find_by(state: 'completed', superseded_by_id: nil)
        @pending = history.lock(write).find_by(state: %w[approved building paused ready])
        raise Refused, :conflict if !active && history.exists?(state: 'completed')
        raise Refused, :conflict if pending && pending.from_activation_id != active&.id

        @packages = {}
        @targets = {}
        @generations = {}
        @authorized = {}
        @quota = {}
        @restored = {}
      end

      def generation(row)
        return unless row

        @generations[row.target_generation_id] ||= begin
          record = Generation.find_by(organisation_id: org.id, id: row.target_generation_id) || raise(Refused, :missing_generation)
          Target.from_generation(record)
        end
      end

      def package(id)
        return if id.nil?
        raise Refused, :unavailable_package unless Lifecycle.uuid?(id)

        @packages[id] ||= begin
          selected = AiPackage.lock(@write).find_by(id:) || raise(Refused, :unavailable_package)
          # Withdrawal from the catalogue prevents new choices. Existing
          # grants still require the exact, live, enabled access.
          raise Refused, :unavailable_package unless selected.curated?

          credential = AiCredential.lock(@write).find_by(id: selected.embedding_credential_id)
          selected.association(:embedding_credential).target = credential
          selected
        end
      end

      def target(package_id, retained: nil)
        @targets[[package_id, retained]] ||= Lalabase::Llm::Factory.generation_target(org, package: package(package_id), authority:, retained:)
      end

      def check_model!(package_id, target)
        if target.profile == 'v1:dimensions'
          unsupported = Lalabase::Llm::OpenAiProvider::EMBEDDING_DIMS_UNSUPPORTED_MODEL_MARKERS
          raise Refused, :invalid_profile if unsupported.any? { |marker| target.model.include?(marker) }
        end
        return unless target.provider == AiCredential::PROVIDER_GOOGLE

        credential = package(package_id)&.embedding_credential
        raise Refused, :invalid_model unless credential && !AiPackage.unavailable_vertex_region(credential:, model: target.model)
      end

      def restored_activation(id)
        @restored[id] ||= history.where.not(superseded_by_id: nil).find_by(id:, state: 'completed')
      end

      def check_access!(package_id, expected)
        raise Refused, :ai_disabled unless org.ai_enabled?

        live = target(package_id, retained: expected)
        comparison = expected.compare(live)
        raise Refused, comparison unless comparison == :same

        check_model!(package_id, expected)
        raise Refused, :quota unless @quota.fetch(package_id) { @quota[package_id] = within_quota?(package_id) }
      end

      def within_quota?(package_id)
        Lalabase::Llm::Gate.ensure_within_quota!(org, credential: package(package_id)&.embedding_credential)
        true
      rescue Lalabase::Llm::QuotaExceededError
        false
      end

      def authorize_actor!(kind, id)
        key = [kind, id]
        allowed = @authorized.fetch(key) { @authorized[key] = authorized?(kind, id) }
        raise Refused, :unauthorized unless allowed
      end

      def authorized?(kind, id)
        return Beuser.lock(@write).find_by(id:)&.active_admin? if kind == 'operator'

        user = User.lock(@write).find_by(id:, active: true, deleted_at: nil)
        membership = Membership.lock(@write).active.find_by(organisation_id: org.id, user_id: id)
        role = Role.lock(@write).find_by(organisation_id: org.id, id: membership.role_id) if membership
        user&.active_for_authentication? && role && AiSettingsPolicy.new(user, org).update?
      end

      def tariff(package_id)
        credential = package(package_id)&.embedding_credential
        [credential.embedding_cost_per_1m_cents, credential.included_in_quota?] if credential
      end

      def validate_tier!(package_id, key)
        return if package_id.nil? && key.nil?
        raise Refused, :unavailable_package if package_id && !package(package_id).published?
        raise Refused, :invalid_tier unless package_id && AiPackageTier::KEYS.include?(key)

        tier = AiPackageTier.lock(@write).find_by(ai_package_id: package_id, key:)
        raise Refused, :invalid_tier unless tier

        tier.association(:chat_credential).target = AiCredential.lock(@write).find_by(id: tier.chat_credential_id)
        raise Refused, :invalid_tier if tier.chat_failure
      end

      def create_order(offer)
        subject = offer.subject
        target_id = subject.restore_generation_id || Generation.create!(organisation_id: org.id, **subject.target.attributes).id
        approval = subject.to_h.slice(:package_id, :scope, :keep_source).merge(offer.price.to_h.except(:limit_units))
        history.create!(id: offer.id, target_generation_id: target_id, approval:, limit_units: offer.price.limit_units,
                        approved_at: Time.current, **subject.to_h.slice(:kind, :approver_kind, :approved_by_id,
                                                                        :from_activation_id, :restore_activation_id)).receipt
      end

      def history_size
        @history_size ||= history.count
      end
    end
  end
end
