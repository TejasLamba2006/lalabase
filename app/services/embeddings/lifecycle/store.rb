# frozen_string_literal: true

# Tenant-scoped records and permission checks for one database transaction.
# Entry point: target, generation, create_order
module Embeddings
  class Lifecycle
    # A write locks in one order: the tenant lock and the organisation (taken
    # by the caller), packages, tiers and accesses by id, the orders, people.
    # Rows shared by several tenants are only shared, so that one tenant's
    # long comparison holds back an edit of its access and nobody else.
    class Store
      RUNNING = %w[approved building paused ready].freeze
      SHARED = 'FOR SHARE'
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
      attr_reader :org, :authority, :active, :pending, :history, :selection_tier_key

      def initialize(org:, authority:, write:, package_id: nil, tier_key: nil)
        @org = org
        @authority = authority
        @write = write
        @history = Transition.where(organisation_id: org.id)
        load_access(package_id, tier_key)
        load_orders(lock: true) if write
        raise Refused, :conflict if !active && history.exists?(state: 'completed')
        raise Refused, :conflict if pending && pending.from_activation_id != active&.id

        @targets = {}
        @generations = {}
        @authorized = {}
        @quota = {}
        @served = {}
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

        # Withdrawal from the catalogue prevents new choices. Existing
        # grants still require the exact, live, enabled access.
        @packages[id].tap { |selected| raise Refused, :unavailable_package unless selected&.curated? }
      end

      def selected_package_id
        org.ai_package_id unless @packages[org.ai_package_id]&.kind == 'custom'
      end

      def recipient(package_id, target)
        Lalabase::Llm::Factory.generation_recipient(org, package: package(package_id), stamp: target) if target
      end

      # Only the public facts shown by the settings.
      Disclosure = Data.define(:name, :recipient, :effective_jurisdiction, :derived_training_usage, :derived_retention)

      def disclosure(package_id, target)
        selected = package_with_terms(package_id) if package_id
        Disclosure.new(selected&.name, recipient(package_id, target), selected&.effective_jurisdiction,
                       selected&.derived_training_usage, selected&.derived_retention)
      end

      # The current search can still use a different package from the one
      # selected. Only attribute its terms to a recipient we can still verify.
      def active_disclosure
        return unless active

        id = active.approval.fetch('package_id')
        current = generation(active)
        known = begin
          current.compare(target(id, retained: current)) == :same
        rescue Refused
          false
        end
        return disclosure(id, current) if known

        Disclosure.new(id && package_with_terms(id)&.name, :unknown, nil, nil, nil)
      end

      def target(package_id, retained: nil)
        @targets[[package_id, retained]] ||= Lalabase::Llm::Factory.generation_target(org, package: package(package_id), authority:, retained:)
      end

      def check_model!(package_id, target)
        raise Refused, :invalid_profile unless profile_fits?(target)
        return unless target.provider == AiCredential::PROVIDER_GOOGLE

        served = @served.fetch([package_id, target.model]) { |key| @served[key] = served?(package_id, target.model) }
        raise Refused, :invalid_model unless served
      end

      def served?(package_id, model)
        credential = package(package_id)&.embedding_credential
        credential.present? && !AiPackage.unavailable_vertex_region(credential:, model:)
      end

      # Only apply known native lengths to the original provider. A compatible
      # endpoint may give a deployment the same name with a different length.
      NATIVE_DIMENSIONS = {
        AiCredential::PROVIDER_OPENAI => { 'text-embedding-3-small' => 1536, 'text-embedding-3-large' => 3072, 'text-embedding-ada-002' => 1536 }.freeze,
        AiCredential::PROVIDER_GOOGLE => { 'text-embedding-005' => 768, 'text-multilingual-embedding-002' => 768, 'gemini-embedding-001' => 3072 }.freeze
      }.freeze

      def profile_fits?(target)
        native = NATIVE_DIMENSIONS.dig(target.provider, target.model)
        return false if native && target.dims > native
        return target.profile == Lalabase::Llm::GoogleVertexProvider::OUTPUT_DIMENSIONALITY_PROFILE if target.provider == AiCredential::PROVIDER_GOOGLE

        case target.profile
        when Lalabase::Llm::OpenAiProvider::NATIVE_PROFILE
          target.provider != AiCredential::PROVIDER_OPENAI || target.dims == (native || Lalabase::Llm::Provider::DEFAULT_EMBEDDING_DIMS)
        when Lalabase::Llm::OpenAiProvider::DIMENSIONS_PROFILE
          Lalabase::Llm::OpenAiProvider::EMBEDDING_DIMS_UNSUPPORTED_MODEL_MARKERS.none? { |marker| target.model.include?(marker) }
        end
      end

      # A cancelled order is no longer the pending one, and may still owe the
      # outcome of its last transfer.
      def settleable(id)
        history.lock(@write).find_by(id:)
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

      # What a transfer is refused for although its way is open: asked in front of
      # each request, and by a page that says whether one would be answered.
      def check_delivery!(route)
        raise Refused, :unsupported_adapter unless ADAPTERS.include?(route.target.provider)

        credential = package(route.package_id)&.embedding_credential
        raise Refused, :billable if credential && (credential.included_in_quota? || credential.embedding_cost_per_1m_cents != 0)

        building = route.role != :reader && %w[building ready].include?(route.state)
        raise Refused, :billable if building && pending.limit_units.positive?

        authority.allow_transport!(route)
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
        return kept(Beuser).find_by(id:)&.active_admin? if kind == 'operator'

        user = kept(User).find_by(id:, active: true, deleted_at: nil)
        membership = kept(Membership).active.find_by(organisation_id: org.id, user_id: id)
        role = kept(Role).find_by(organisation_id: org.id, id: membership.role_id) if membership
        user&.active_for_authentication? && role && AiSettingsPolicy.new(user, org).update?
      end

      # Whoever approved the open order. Their rights are asked with each command.
      def approver
        (pending.approver_kind == 'operator' ? Beuser : User).find_by(id: pending.approved_by_id) || raise(Refused, :unauthorized)
      end

      def tariff(package_id)
        credential = package(package_id)&.embedding_credential
        [credential.embedding_cost_per_1m_cents, credential.included_in_quota?] if credential
      end

      def validate_tier!(package_id, key)
        return if package_id.nil? && key.nil?
        raise Refused, :unavailable_package if package_id && !package(package_id).published?
        raise Refused, :invalid_tier unless package_id && AiPackageTier::KEYS.include?(key)

        raise Refused, :invalid_tier unless @tier && [@tier.ai_package_id, @tier.key] == [package_id, key] && !@tier.chat_failure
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

      private

      def package_with_terms(id)
        catalogue = AiPackage.where(kind: AiPackage::CURATED)
        if @write
          # Approval uses READ COMMITTED. Read both sides of the comparison
          # and the terms of every tier together in a single statement.
          @disclosed ||= catalogue.where(id: @packages.keys).eager_load(AiPackage::CUSTOMER_CLAIMS).index_by(&:id)
          return @disclosed[id]
        end

        @disclosed ||= catalogue.where(id: @packages.keys).with_customer_claims.index_by(&:id)
        @disclosed[id]
      end

      # The orders name the packages to lock before they are locked themselves.
      # Under the lock on the organisation nobody else can add or finish one.
      def load_access(package_id, tier_key)
        load_orders(lock: false)
        named = [org.ai_package_id, package_id, *[active, pending].compact.map { |row| row.approval['package_id'] }]
        @packages = by_id(AiPackage, named)
        if @packages.key?(package_id)
          # A review uses the tier in force on an existing choice or the
          # card's default for a new one. An explicit offer must still match.
          expected = package_id == selected_package_id ? org.ai_package_tier_key : AiPackageTier::DEFAULT_KEY
          tier_key ||= expected
          @tier = kept(AiPackageTier).find_by(ai_package_id: package_id, key: tier_key) if tier_key.is_a?(String)
          @selection_tier_key = expected if @tier&.key == expected
        end
        accesses = by_id(AiCredential, [*@packages.values.map(&:embedding_credential_id), @tier&.chat_credential_id])
        @packages.each_value { |row| row.association(:embedding_credential).target = accesses[row.embedding_credential_id] }
        @tier&.association(:chat_credential)&.target = accesses[@tier.chat_credential_id]
      end

      def load_orders(lock:)
        @active = history.lock(lock).find_by(state: 'completed', superseded_by_id: nil)
        @pending = history.lock(lock).find_by(state: RUNNING)
      end

      def by_id(model, ids)
        ids = ids.uniq.select { |id| Lifecycle.uuid?(id) }
        ids.any? ? kept(model).where(id: ids).order(:id).index_by(&:id) : {}
      end

      def kept(model)
        model.lock(@write && SHARED)
      end
    end
  end
end
