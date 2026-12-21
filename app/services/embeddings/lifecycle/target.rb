# frozen_string_literal: true

# A non-secret generation identity independent of rotating credentials.
# Entry point: from_access, from_generation, compare
module Embeddings
  class Lifecycle
    # Only the effective deployment route enters the endpoint digest.
    # The version check mirrors ruby-openai's HTTP#uri, including a version
    # already present anywhere in the configured base.
    class Target < Data.define(:organisation_id, :provider, :model, :dims, :profile, :recipient)
      def self.from_generation(row)
        new(row.organisation_id, row.embedding_provider, row.embedding_model, row.embedding_dims,
            row.request_profile, row.recipient.freeze)
      end

      def self.from_access(org, package, descriptor, authority)
        provider = descriptor.provider_name
        credential = descriptor.credential
        config = descriptor.additional_config || {}
        vertex = provider == AiCredential::PROVIDER_GOOGLE
        project = config['project_id'].to_s.strip if vertex
        location = config['location'] if vertex
        binding = authority.binding(organisation: org, package:, credential:)
        if binding.is_a?(Authority::Binding) && binding.organisation_id == org.id &&
           binding.package_id == package&.id && binding.credential_id == credential&.id && Lifecycle.uuid?(binding.account_id)
          account = binding.account_id
        end
        recipient = {
          'version' => 1, 'kind' => credential ? 'system' : 'own', 'credential_id' => credential&.id,
          'account_id' => account, 'endpoint' => endpoint(provider, descriptor.api_base, project, location),
          'provider_organization_id' => vertex ? nil : descriptor.organization_id.presence,
          'region' => credential&.region.presence, 'project_id' => project, 'location' => location
        }
        stamp = Preflight::Destination.stamp(provider:, model: descriptor.model, dims: descriptor.dims)
        raise Refused, :invalid_model unless stamp[:model]
        raise Refused, :invalid_model if vertex && AiPackage.unavailable_vertex_region(credential:, model: descriptor.model)

        names = recipient.values_at('provider_organization_id', 'project_id', 'region', 'location').compact
        raise Refused, :invalid_recipient unless names.all? { |name| name.is_a?(String) && name.match?(/\A(?!sk-|AIza)[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/) }
        raise Refused, :invalid_recipient if [*names, descriptor.model].any? { |value| value.include?(descriptor.api_key) }

        profile = Preflight::Destination.profile_for(provider:, name: descriptor.model, explicit_dims: descriptor.dims, config:)
        new(org.id, provider, descriptor.model, descriptor.dims || Lalabase::Llm::Provider::DEFAULT_EMBEDDING_DIMS, profile, recipient.freeze)
      end

      def self.endpoint(provider, base, project, location)
        if provider == AiCredential::PROVIDER_GOOGLE
          raise Refused, :invalid_endpoint unless project.match?(/\A[a-zA-Z0-9._-]+\z/) && location.is_a?(String) && Preflight::Recipient::LOCATION.match?(location)

          adapter = Lalabase::Llm::GoogleVertexProvider
          path = adapter.model_path_for(project_id: project, location:, model: '{model}', action: :predict)
          uri = URI.parse(adapter.endpoint_host_for(location))
        else
          base = OpenAI::Configuration::DEFAULT_URI_BASE if provider == AiCredential::PROVIDER_OPENAI
          version = OpenAI::Configuration::DEFAULT_API_VERSION
          uri = URI.parse(base.include?(version) ? File.join(base, 'embeddings') : File.join(base, version, 'embeddings'))
          path = uri.path
        end
        Digest::SHA256.hexdigest([uri.scheme, uri.hostname.downcase, uri.port, path].to_json)
      end
      private_class_method :endpoint

      def compare(other)
        return :unknown unless other
        return :different unless organisation_id == other.organisation_id

        Preflight::Recipient.compare(left: recipient.merge('provider' => provider),
                                     right: other.recipient.merge('provider' => other.provider))
      end

      def attributes
        { embedding_provider: provider, embedding_model: model, embedding_dims: dims, request_profile: profile, recipient: }
      end
    end
  end
end
