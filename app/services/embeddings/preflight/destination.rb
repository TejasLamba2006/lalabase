# frozen_string_literal: true

# The price target is the explicit configuration. Also show the effective
# stamp that the current adapter would use, even before the first activation.
module Embeddings
  module Preflight
    class Destination
      attr_reader :provider, :model, :dims, :profile, :kind, :credential, :recipient, :report, :blockers, :uncertainties

      def self.call(organisation:)
        ActsAsTenant.with_tenant(organisation) do
          current = Organisation.preload(:embedding_spaces, ai_package: :embedding_credential).find(organisation.id)
          new(organisation: current)
        end
      end

      # Names are editable, including on historical spaces. Never echo a URL,
      # auth header, token or free-form text in place of a model identifier.
      def self.stamp(provider:, model:, dims:, profile: nil)
        known = AiCredential.embedding_capable_providers.include?(provider)
        safe = known && model.to_s.match?(/\A(?!sk-|org-|AIza)[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}\z/)
        { provider: known ? provider : nil, model: safe ? model : nil, dims: dims, profile: profile }
      end

      def self.profile_for(provider:, name:, explicit_dims:, config:)
        return 'v1:output_dimensionality' if provider == AiCredential::PROVIDER_GOOGLE

        unsupported = Lalabase::Llm::OpenAiProvider::EMBEDDING_DIMS_UNSUPPORTED_MODEL_MARKERS
        return 'v1:native' unless explicit_dims && unsupported.none? { |key| name.include?(key) }

        if provider == AiCredential::PROVIDER_OPENAI_COMPATIBLE
          flag = config[Lalabase::Llm::OpenAiCompatibleProvider::SEND_DIMENSIONS_KEY]
          return 'v1:native' unless ActiveModel::Type::Boolean.new.cast(flag)
        end
        'v1:dimensions'
      end

      def initialize(organisation:)
        @org = organisation
        @blockers = []
        @uncertainties = []
        @blockers << :ai_disabled unless @org.ai_enabled?
        @effective = effective_stamp
        selection
        @profile = request_profile(model)
        @recipient = current_recipient
        @report = summary
      end

      private

      def selection
        package = @org.ai_package
        if package&.curated?
          @kind = 'system'
          @credential = package.embedding_credential
          @provider = credential.provider if AiCredential.embedding_capable_providers.include?(credential&.provider)
          @model = package.embedding_model.presence
          @explicit_dims = package.embedding_dims
        elsif @org.ai_package_id.nil? || package&.kind == 'custom'
          return if @access == :missing && @org.embedding_model.blank?

          name = AiCredential.normalize_provider(@org.embedding_provider)
          return unless AiCredential.embedding_capable_providers.include?(name) && name != AiCredential::PROVIDER_GOOGLE

          @provider = name
          @kind = 'own'
          @model = @org.embedding_model
          @model ||= Lalabase::Llm::OpenAiProvider::DEFAULT_EMBEDDING_MODEL if provider == AiCredential::PROVIDER_OPENAI
          @explicit_dims = @org.embedding_dims
        end
        @dims = Organisation::SUPPORTED_DIMS.include?(@explicit_dims) ? @explicit_dims : nil
        @dims = Lalabase::Llm::Provider::DEFAULT_EMBEDDING_DIMS if @explicit_dims.nil? && kind == 'own' && model.present?
        settings = credential&.additional_config
        @config = settings.is_a?(Hash) ? settings : {}
        return unless provider == AiCredential::PROVIDER_OPENAI_COMPATIBLE && !settings.nil? && !settings.is_a?(Hash)

        # A separate api_base can mask invalid JSON settings in the
        # factory, but the adapter still reads the dimensions flag.
        @access = :invalid
        @effective = nil
      end

      # The factory's metadata path only validates local access and reads the
      # adapter stamp. Preloading spaces above keeps model names out of SQL.
      def effective_stamp
        @access, triple = resolve(@org)
        # A revoked or unreadable credential in the legacy space can fail
        # the same validation as the selected access. The factory checks
        # held spaces only on persisted organisations. An unsaved copy
        # isolates the current selection without changing the original.
        if @access == :invalid && @org.embedding_spaces.any?
          current, = resolve(@org.dup)
          @access = :conflict if current == :available
        end
        triple
      end

      def resolve(organisation)
        [:available, Lalabase::Llm::Factory.embedding_triple_for(organisation, package: :current)]
      rescue Lalabase::Llm::Factory::MissingCredentialError => e
        state = { not_configured: :missing, conflict: :conflict }.fetch(e.reason, :invalid)
        [state, nil]
      rescue TypeError, NoMethodError => e
        # Malformed additional_config can fail during endpoint lookup
        # (dig) or when the factory compares a stored space (values_at).
        raise if e.is_a?(NoMethodError) && %i[dig values_at].exclude?(e.name)

        [:invalid, nil]
      end

      def current_recipient
        return {} unless provider

        vertex = provider == AiCredential::PROVIDER_GOOGLE
        header = credential ? credential.organization_id : @org.embedding_organization_id
        address = { 'version' => 1, 'provider' => provider, 'kind' => kind, 'credential_id' => credential&.id,
                    'provider_organization_id' => vertex ? nil : header.presence, 'region' => credential&.region.presence,
                    'project_id' => vertex ? @config['project_id'].to_s.strip.presence : nil,
                    'location' => vertex ? @config['location'] : nil }
        base = credential ? credential.api_base.presence || @config['uri_base'] : @org.embedding_api_base
        Recipient.with_address(address, base)
      end

      def request_profile(name)
        return unless name.present? && dims && provider && @access != :invalid

        self.class.profile_for(provider:, name:, explicit_dims: @explicit_dims, config: @config)
      end

      def summary
        case @access
        when :missing then @blockers << :no_embedding_access
        when :invalid then @blockers << :invalid_embedding_access
        when :conflict then @uncertainties << :legacy_conflict
        end
        configured = self.class.stamp(provider:, model:, dims:, profile:) if kind
        if @effective
          actual = @effective.fetch(:embedding_model)
          effective = self.class.stamp(provider:, model: actual, dims: @effective.fetch(:embedding_dims), profile: request_profile(actual))
          @uncertainties << :adapter_model_mismatch if actual != model
        end
        @uncertainties.push(:account_unbound, :endpoint_unverified) if provider
        change = legacy_switch
        @uncertainties << :legacy_switch_unknown if change == :unknown
        { configured:, effective:, ai_enabled: @org.ai_enabled?, access: @access, recipient: recipient_summary, legacy_switch: change }
      end

      def legacy_switch
        return :no_pointer unless @org.active_embedding_space_id

        active = @org.embedding_spaces.detect { |space| space.id == @org.active_embedding_space_id }
        return :no_stamp_change if active && !active.retired_at && active.triple == @effective

        :unknown
      end

      def recipient_summary
        region = recipient['region']
        location = recipient['location']
        { kind:, region: [AiPackage::US_REGION, AiPackage::EU_REGION].include?(region) ? region : nil,
          location: Recipient::LOCATION.match?(location.to_s) ? location : nil,
          provider_header_set: recipient['provider_organization_id'].present?, project_set: recipient['project_id'].present?,
          endpoint_kind: endpoint_kind, account_bound: false }
      end

      def endpoint_kind
        case provider
        when AiCredential::PROVIDER_OPENAI then :fixed
        when AiCredential::PROVIDER_OPENAI_COMPATIBLE then :custom
        when AiCredential::PROVIDER_GOOGLE then :regional
        end
      end
    end
  end
end
