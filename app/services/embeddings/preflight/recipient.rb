# frozen_string_literal: true

# Compare evidence within one organisation. Only stored v1 recipients have a
# durable account binding. Never substitute a live credential or a key digest.
# Entry point: compare
module Embeddings
  module Preflight
    module Recipient
      UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/
      LOCATION = /\A[a-z]+-[a-z]+[0-9]+\z/
      FIELDS = %w[version provider kind account_id credential_id endpoint provider_organization_id region project_id location].freeze

      module_function

      def compare(left:, right:)
        a = evidence(left)
        b = evidence(right)
        return :different if a.any? { |key, value| b.key?(key) && b[key] != value }
        return :same if a == left && b == right && a == b && a.keys.sort == FIELDS.sort

        :unknown
      end

      # A missing system pin can mean a deleted credential. A system space
      # often has no snapshot of the header or address at all.
      def legacy(space:)
        binding = { 'provider' => space.embedding_provider, 'version' => 1 }
        own = space.access_token_before_type_cast.present?
        return binding if own && space.ai_credential_id

        if own || space.ai_credential_id
          binding['kind'] = own ? 'own' : 'system'
          binding['credential_id'] = space.ai_credential_id
        end
        binding['provider_organization_id'] = space.organization_id.presence if own || space.organization_id.present?
        with_address(binding, space.api_base)
      end

      # The schema specifies a digest but no canonicalisation algorithm.
      # Keep comparisons of two known compatible URLs separate from that
      # field. ruby-openai appends its version unless already in the base.
      def with_address(binding, base)
        return binding unless binding['provider'] == AiCredential::PROVIDER_OPENAI_COMPATIBLE && base.is_a?(String)

        uri = URI.parse(base)
        return binding unless uri.is_a?(URI::HTTP) && uri.hostname.present? && !uri.userinfo && !uri.query && !uri.fragment

        version = OpenAI::Configuration::DEFAULT_API_VERSION
        path = base.include?(version) ? uri.path : File.join(uri.path, version)
        route = [uri.scheme, uri.hostname.downcase, uri.port, File.join(path, 'embeddings')]
        binding.merge('route' => Digest::SHA256.hexdigest(route.to_json))
      rescue URI::InvalidURIError
        binding
      end

      # A contradiction in one known field stands even if another is missing.
      # The provider lives outside the JSON and survives a format change.
      def evidence(binding)
        return {} unless binding.is_a?(Hash)

        values = {}
        provider = binding['provider']
        values['provider'] = provider if AiCredential.embedding_capable_providers.include?(provider)
        return values unless binding['version'] == 1

        vertex = provider == AiCredential::PROVIDER_GOOGLE
        binding.each do |key, value|
          valid = case key
                  when 'version' then true
                  when 'kind' then value == 'system' || (!vertex && value == 'own')
                  when 'credential_id' then binding['kind'] == 'own' ? value.nil? : value.is_a?(String) && UUID.match?(value)
                  when 'account_id' then value.is_a?(String) && UUID.match?(value)
                  when 'endpoint', 'route' then value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
                  when 'region' then value.nil? || name?(value)
                  when 'provider_organization_id' then value.nil? || (!vertex && name?(value))
                  when 'project_id' then vertex ? name?(value) : value.nil?
                  when 'location' then vertex ? value.is_a?(String) && LOCATION.match?(value) : value.nil?
                  end
          values[key] = value if valid
        end
        values
      end
      private_class_method :evidence

      def name?(value)
        value.is_a?(String) && value.match?(/\A[^[:space:]]+\z/)
      end
      private_class_method :name?
    end
  end
end
