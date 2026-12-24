# frozen_string_literal: true

module Lalabase
  module Llm
    # Picks the right Provider instance for an organisation.
    #
    # ONE resolution path, branching on the org's PACKAGE (KI-Pakete P2, E1-C,
    # doc/ki_pakete_plan.md §6.1):
    #
    #   curated — the package names the credential (BY ID), the tier names the
    #             chat model, and the package names the whole embedding triple.
    #   custom  — the org's own columns, i.e. everything below. `ai_package_id
    #             IS NULL` behaves exactly like a `custom` package, which is why
    #             existing orgs need no data migration.
    #
    # Chat requires the selected tier or a complete own access. System
    # credentials serve chat only through a tier that references them.
    #
    # Embeddings require their own explicit selection, either a curated
    # package or a usable own access. A space only identifies existing data.
    module Factory
      class MissingCredentialError < Provider::Error
        attr_reader :reason, :provider_name

        def initialize(message = nil, reason: nil, provider_name: nil)
          @reason = reason
          @provider_name = provider_name
          super(message || hint)
        end

        def hint(locale: I18n.locale)
          return unless reason

          label = ::AiCredential.provider_display_names[provider_name] || provider_name
          I18n.t("shared.ai.unavailable.#{reason}", provider: label, locale: locale)
        end
      end

      # Keys come from the provider vocabulary (AiCredential::PROVIDER_*), not from
      # repeated literals: these keys ARE the routing contract that
      # AiCredentialProviderRules, the org columns and every provider_name derive
      # from, so a typo here would silently unregister a provider.
      PROVIDER_CLASSES = {
        ::AiCredential::PROVIDER_OPENAI => OpenAiProvider,
        ::AiCredential::PROVIDER_ANTHROPIC => AnthropicProvider,
        ::AiCredential::PROVIDER_OPENAI_COMPATIBLE => OpenAiCompatibleProvider,
        # Gemini via Vertex AI (service-account auth, regional EU endpoint).
        # Registering here is what makes 'google' selectable/activatable again
        # (AiCredentialProviderRules derives from these keys).
        ::AiCredential::PROVIDER_GOOGLE => GoogleVertexProvider
      }.freeze

      # Answer object of .routing_disclosure — see there.
      # `search_on_package_lane`: nil without a package; with one, whether the
      # SERVING space is the package's own lane — the notice states the
      # package's jurisdiction only while that is true.
      Disclosure = Struct.new(:chat_provider_name, :embedding_provider_name,
                              :chat_provider_label, :embedding_provider_label,
                              :package, :search_on_package_lane, keyword_init: true)

      module_function

      # Returns a Provider configured for the org's preferred chat provider.
      #
      # FEATURELESS, and therefore always the ORG's rung (P3): a caller that does
      # not name a feature cannot be a utility path, because "is this helper
      # work?" is a property of the registry row, not of the call. Utility routing
      # is reachable only through #for_feature — which is the point, since the
      # rung has to be paired with a gate that judges the same one.
      def for_chat(organisation)
        build_chat(organisation, utility: false)
      end

      def build_chat(organisation, utility:)
        ensure_ai_enabled!(organisation)
        org = current_chat_organisation(organisation)
        ensure_ai_enabled!(org)
        access = resolve_chat(org, utility: utility)
        Gate.ensure_within_quota!(org, credential: access[:credential])
        instantiate_chat(org, access, utility: utility)
      end
      private_class_method :build_chat

      # THE branch point of E1-C, and the only one in this module: which package
      # governs this org's routing. `ai_package_id IS NULL` and `kind: custom`
      # answer the same nil, so "custom" is the ABSENCE of a curated package
      # rather than a case of its own (§6.1).
      # @return [AiPackage, nil] nil = read the org's own columns
      def curated_package(organisation)
        package = organisation.try(:ai_package)
        package if package&.curated?
      end
      private_class_method :curated_package

      # Utility work has a fixed tier, regardless of the organisation's main choice.
      def curated_chat_tier(organisation, utility: false)
        package = curated_package(organisation)
        return unless package
        return package.utility_tier if utility

        key = organisation.ai_package_tier_key
        package.tier_for(key) if ::AiPackageTier::KEYS.include?(key)
      end

      def chat_provider_name(organisation, utility: false)
        resolve_chat(organisation, utility: utility)[:provider]
      rescue MissingCredentialError
        nil
      end

      def own_chat_access?(organisation, utility: false)
        resolve_chat(organisation, utility: utility)[:credential].nil?
      rescue MissingCredentialError
        false
      end

      def chat_failure(organisation, utility:)
        resolve_chat(organisation, utility: utility)
        nil
      rescue MissingCredentialError => e
        [e.reason, e.provider_name]
      end

      # Everything the Art. 13 transparency notice may state about this org's
      # routing, from ONE resolution (KI-Pakete P5). `package` is nil under
      # custom semantics — including the physical `kind: custom` row — because
      # a custom setup routes off the org columns, and presenting it as a
      # curated jurisdiction claim would be exactly the notice/routing drift
      # the provider-name methods above exist to prevent.
      #
      # The embedding side is the SEARCH's recipient: the same space choice the
      # :semantic_search read path makes (the held active row, else the
      # configured lane) — NOT embedding_provider_name, which always answers
      # the configured lane. During a staged switch (P4a starts it, P4d's
      # watcher flips it) the two differ, and every query input really goes to
      # the space that SERVES; a notice reading the configured lane would name
      # the new provider while the old one still receives the input (P5
      # review, MAJOR 1).
      #
      # While that window is open, `search_on_package_lane` is false and the
      # notice DROPS the package's jurisdiction line instead of claiming
      # "Europäisch" over input that still flows to the old provider (pre-
      # landing review, KRITISCH 1). The chat input reaches exactly two
      # recipients — the chat provider and the serving search space; the
      # configured lane receives the org's CONTENT via reindexing (tickets,
      # notes, …, covered by the privacy policy), but chatposts are not
      # indexed, so it is deliberately not named here.
      #
      # Show public labels and the serving compatible host. A credential's
      # internal name can identify an account and never belongs in the notice.
      # Chat is resolved WITHOUT `utility:`: the notice sits on the chat page
      # and describes the path the user is about to use, not the helper rung.
      def routing_disclosure(organisation)
        package = curated_package(organisation)
        chat_name = chat_provider_name(organisation)
        reader = search_access(organisation)
        label = chat_recipient(reader.provider_name, reader.credential, reader.api_base).label if reader
        Disclosure.new(
          chat_provider_name: chat_name, embedding_provider_name: reader&.provider_name,
          chat_provider_label: chat_recipient_label(organisation), embedding_provider_label: label,
          package: package, search_on_package_lane: package && reader.present? && reader.credential&.id == package.embedding_credential_id
        )
      end

      def chat_recipient_label(organisation, utility: false)
        recipient_for(resolve_chat(organisation, utility: utility)).label
      rescue MissingCredentialError
        nil
      end

      def own_chat_recipient_label(organisation)
        recipient_for(resolve_chat(organisation, own: true)).label
      rescue MissingCredentialError
        nil
      end

      def tier_recipient_label(tier)
        return unless tier&.usable_for_chat?

        credential_recipient_label(tier.chat_credential)
      end

      def credential_recipient_label(credential)
        return unless credential

        chat_recipient(credential.provider, credential, credential.effective_api_base).label
      end

      # ── live speech recognition (the microphone button) ─────────────────────────
      #
      # A lane of its own: no provider class answers it, it has a protocol of its
      # own (Lalabase::Speech), and the credential of the chat says nothing about
      # it. Who hears a person's voice follows the choice the organisation made for
      # its chat:
      #
      # * Its chat runs on ITS OWN key: speech runs on that key as well, where the
      #   service behind it has live speech recognition, and nowhere else. Such an
      #   organisation chose whom its data goes to; a quiet way around that choice,
      #   through a credential of the operator, would be the one thing it ruled out.
      # * It is on a package: a speech credential of the operator, and only one that
      #   keeps what the package says about the data (AiPackage#admits?).
      # * Everybody else: a speech credential of the operator, and never one that
      #   leaves the EU where the chat credential it chose (its `ai_provider`, which
      #   outlives a removed key: Actors::RemoveAiConfiguration) stays in it, by the
      #   company's seat or by where it processes (#keeps_chat_choice?).
      #
      # Never in the public demo: everybody there is the same person, and the audio
      # comes over a cable connection, which no request limit counts.

      # Why speech has no route, or where it goes: the ONE resolution the gate
      # (FeatureRegistry) and the routing (#for_speech) both read.
      #   refusal        a reason of FeatureRegistry::REASONS, nil when it is usable
      #   provider_name  the routing key the answer is about
      SpeechAccess = Data.define(:refusal, :protocol, :credential, :provider_name)

      # @return [SpeechAccess]
      def speech_access(organisation)
        return no_speech(:speech_not_set_up) if Lalabase::Demo.enabled?

        package = curated_package(organisation)
        return operator_speech_access(package, nil) if package

        # Speech has its own model. An own key still binds the recipient
        # while chat is incomplete, including during initial setup.
        name = AiCredential.normalize_provider(organisation.ai_provider)
        if organisation.ai_access_token.present?
          return no_speech(:own_key_without_speech) if name.nil?

          return own_speech_access(organisation, name)
        end

        operator_speech_access(nil, ::AiCredential.active_for_provider(name || AiCredential::PROVIDER_OPENAI))
      end

      def no_speech(refusal, provider_name = nil)
        SpeechAccess.new(refusal: refusal, protocol: nil, credential: nil, provider_name: provider_name)
      end
      private_class_method :no_speech

      def operator_speech_access(package, chat_credential)
        stored = ::AiCredential.for_speech
        stored = stored.includes(:contracts) if package
        candidates = stored.select { |credential| credential.usable_for?(:speech) }
        return no_speech(:speech_not_set_up) if candidates.empty?

        credential = candidates.detect do |candidate|
          package ? package.admits?(candidate) : keeps_chat_choice?(chat_credential, candidate)
        end
        return no_speech(package ? :speech_outside_package : :speech_outside_choice, candidates.first.provider) unless credential

        SpeechAccess.new(refusal: nil, credential: credential, provider_name: credential.provider,
                         protocol: speech_protocol(credential.provider, credential.effective_api_base))
      end
      private_class_method :operator_speech_access

      # An organisation without a package chose the provider of its chat, and with it
      # where its data goes. A speech credential may be no less European on either
      # axis: an EU seat stays an EU seat, EU processing stays EU processing. Unknown
      # on the speech side counts as outside; a chat credential that is not in the EU
      # (or none at all) promised nothing to keep.
      def keeps_chat_choice?(chat_credential, speech_credential)
        return true unless chat_credential

        eu_seat = ::AiCredential::COMPANY_DOMICILE_EU
        return false if chat_credential.company_domicile == eu_seat && speech_credential.company_domicile != eu_seat
        return false if processes_in_eu?(chat_credential) && !processes_in_eu?(speech_credential)

        true
      end
      private_class_method :keeps_chat_choice?

      # The processing axis as a package reads it: the region, and for Vertex the
      # location of the credential (AiPackage#eu_processing_credential?).
      def processes_in_eu?(credential)
        return credential.region == AiPackage::EU_REGION unless credential.provider == AiPackage::FOREIGN_PROVIDER_IN_EU

        credential.additional_config.to_h['location'].to_s.start_with?(AiPackage::VERTEX_EU_LOCATION_PREFIX)
      end
      private_class_method :processes_in_eu?

      def own_speech_access(organisation, name)
        protocol = speech_protocol(name, organisation.try(:ai_api_base))
        return no_speech(:own_key_without_speech, name) unless protocol

        SpeechAccess.new(refusal: nil, protocol: protocol, credential: nil, provider_name: name)
      end
      private_class_method :own_speech_access

      def speech_protocol(provider_name, api_base)
        Lalabase::Speech::Protocols.for(provider: provider_name, api_base: api_base)
      end
      private_class_method :speech_protocol

      # @return [Lalabase::Speech::Route]
      # @raise [AiDisabledError, MissingCredentialError, QuotaExceededError] in the
      #   order of #build_chat
      def for_speech(organisation)
        ensure_ai_enabled!(organisation)
        access = speech_access(organisation)
        raise MissingCredentialError, "No live speech recognition for this organisation (#{access.refusal})" if access.refusal

        Gate.ensure_within_quota!(organisation, credential: access.credential)
        Lalabase::Speech::Route.new(
          protocol: access.protocol, credential: access.credential, provider_name: access.provider_name,
          model: access.credential&.default_model.presence || access.protocol.default_model,
          api_key: access.credential ? access.credential.access_token : organisation.ai_access_token,
          recipient: speech_recipient_of(access)
        )
      end
      private_class_method :for_speech

      # Whom a person's voice goes to, named before they speak: the label for the
      # page, and a key that changes with it. The page sends the key back, so
      # nobody is heard by a service the page had not named.
      # @return [ChatRecipient, nil] nil where there is no live speech recognition
      def speech_recipient(organisation)
        access = speech_access(organisation)
        speech_recipient_of(access) unless access.refusal
      end

      def speech_recipient_of(access)
        chat_recipient(access.provider_name, access.credential, access.protocol::ADDRESS)
      end
      private_class_method :speech_recipient_of

      ChatRecipient = Data.define(:label, :key)

      # A disclosure for private messages. Include the endpoint in its identity:
      # two compatible providers can share a routing key and a display name.
      def translation_recipient(organisation)
        recipient_for(resolve_chat(organisation, utility: true))
      rescue MissingCredentialError
        nil
      end

      def recipient_for(access)
        chat_recipient(access[:provider], access[:credential], access[:api_base])
      end
      private_class_method :recipient_for

      def served_translation_recipient(provider)
        chat_recipient(provider.provider_name, provider.billing_credential, provider.api_base)
      end

      def chat_recipient(name, credential, endpoint)
        label = credential&.display_name.presence || disclosure_label(name)
        host = recipient_host(endpoint) if endpoint.present? && name == AiCredential::PROVIDER_OPENAI_COMPATIBLE
        label = "#{label} (#{host})" if host.present?
        key = Digest::SHA256.hexdigest([name, credential&.id, endpoint.to_s, label].to_json)
        ChatRecipient.new(label: label, key: key)
      end
      private_class_method :chat_recipient

      def recipient_host(endpoint)
        URI.parse(endpoint).host
      rescue URI::InvalidURIError
        nil
      end
      private_class_method :recipient_host

      # Name the routes before opt-in without sending anything. Helper tasks may
      # have a separate tier. During a switch the live index still serves search.
      def activation_recipients(organisation)
        {
          chat: activation_chat_label(organisation, utility: false),
          utility: activation_chat_label(organisation, utility: true),
          search: activation_embedding_label(organisation, :active),
          indexing: activation_embedding_label(organisation, :configured),
          dictation: activation_speech_label(organisation)
        }.compact
      end

      # An independent speech or search setup may opt in before chat is
      # ready. An operator default alone is no evidence of a search choice.
      def activation_ready?(organisation)
        return true if chat_provider_name(organisation) || chat_provider_name(organisation, utility: true)
        return true if activation_speech_label(organisation)

        activation_embedding_label(organisation, :configured).present?
      end

      # Return only locations known for the actual recipients. Do not infer
      # a region from a provider name or a historical room.
      def activation_regions(organisation)
        keys = { chat: false, utility: true }.transform_values do |utility|
          resolve_chat(organisation, utility: utility)[:credential]
        rescue MissingCredentialError
          nil
        end
        keys[:dictation] = speech_access(organisation).credential
        keys[:search] = search_access(organisation)&.credential
        regions = keys.transform_values { |credential| processing_region(credential) }
        regions.merge(indexing: embedding_region(organisation, package: :current)).compact
      end

      def embedding_region(organisation, package:)
        processing_region(configured_descriptor(organisation, package).credential)
      rescue MissingCredentialError
        nil
      end

      def processing_region(credential)
        return unless credential

        if credential.provider == AiCredential::PROVIDER_GOOGLE
          credential.additional_config&.dig('location').presence
        else
          credential.region.presence
        end
      end
      private_class_method :processing_region

      def activation_chat_label(organisation, utility:)
        access = resolve_chat(organisation, utility: utility)
        activation_label(access[:provider], access[:credential], access[:api_base])
      rescue MissingCredentialError
        nil
      end
      private_class_method :activation_chat_label

      def activation_embedding_label(organisation, space)
        access = embedding_descriptor(organisation, space)
        activation_label(access.provider_name, access.credential, access.api_base)
      rescue MissingCredentialError, ActiveRecord::Encryption::Errors::Decryption
        nil
      end
      private_class_method :activation_embedding_label

      def activation_speech_label(organisation)
        speech = speech_access(organisation)
        activation_label(speech.provider_name, speech.credential, speech.protocol::ADDRESS) unless speech.refusal
      rescue ActiveRecord::Encryption::Errors::Decryption
        nil
      end
      private_class_method :activation_speech_label

      # A credential's internal name can identify an account. Show only its public
      # label and, for compatible services, the actual host without URL parameters.
      def activation_label(name, credential, endpoint)
        label = credential&.display_name.presence
        if name == AiCredential::PROVIDER_OPENAI_COMPATIBLE
          host = recipient_host(endpoint) if endpoint.present?
          return if host.blank?

          label ? "#{label} (#{host})" : host
        else
          # Two accounts with the same display name can be at different providers.
          [disclosure_label(name), label].compact.uniq.join(' – ')
        end
      end
      private_class_method :activation_label

      def disclosure_label(provider_name)
        ::AiCredential.provider_display_names[provider_name]
      end
      private_class_method :disclosure_label

      # The two vector spaces an org has (embedding v2 PR 6a, series plan §5.3):
      #
      #   :configured — the explicit package or own access for new writes.
      #   :active     — which space SERVES queries (organisations.active_embedding_space_id
      #                 → embedding_spaces snapshot). Every read path.
      #
      # Separating them is the whole point of the staged switch: a config change alone
      # must NOT move serving, or retrieval breaks for the entire build window (B1).
      SPACES = %i[active configured].freeze

      # Returns the embedding provider for the org in the given space.
      #
      # `space:` is a MANDATORY kwarg with NO default, deliberately. Both conceivable
      # defaults carry a SILENT failure mode — :configured would let a new read path
      # embed queries against the wrong space (B1 itself), :active would let a new
      # write path fill the space it is supposed to be replacing. This lane's faults
      # are silent by nature, so the one loud option wins: a caller that does not say
      # gets an ArgumentError instead of a plausible-looking wrong answer.
      def for_embeddings(organisation, space:)
        provider_for_space(organisation, space)
      end

      # Feature-keyed routing (doc/ai_feature_registry_plan.md R1): reads the SAME
      # registry row Organisation#ai_available_for? uses to select the lane and tier.
      #
      # ADVISORY-FREE by design: this method only routes. It asks no availability
      # question and skips no gate — the lane entry points above still run
      # ensure_ai_enabled! and Gate.ensure_within_quota! themselves, which is what
      # keeps the fail-closed guarantee independent of any UI pre-check (§7.3).
      #
      # @param lane [Symbol, nil] required for a multi-lane feature (repository
      #   indexing builds both) — there is no safe default when the lanes route to
      #   different providers.
      # @param space [Symbol] mandatory on the embedding lane, for the same reason
      #   for_embeddings demands it: both conceivable defaults fail SILENTLY.
      def for_feature(key, organisation, lane: nil, space: nil)
        feature = FeatureRegistry.fetch(key)
        return for_speech(organisation) if effective_lane(feature, lane) == :speech

        if effective_lane(feature, lane) == :embedding
          raise ArgumentError, "Feature #{key.inspect} needs an embedding space (space: :active | :configured)" if space.nil?

          return for_embeddings(organisation, space: space)
        end

        # Loud on a surplus space: (adversarial review B4) — silently ignoring it
        # would let a caller believe it addressed a vector space while routing
        # chat, the same silent-failure class the space: kwarg exists to prevent.
        raise ArgumentError, "Feature #{key.inspect} routes the chat lane — space: does not apply" unless space.nil?

        build_chat(organisation, utility: feature.utility?)
      end

      def effective_lane(feature, lane)
        return feature.lanes.first if lane.nil? && !feature.multi_lane?
        raise ArgumentError, "Feature #{feature.key.inspect} spans #{feature.lanes.inspect} — pass lane:" if lane.nil?
        raise ArgumentError, "Feature #{feature.key.inspect} has no #{lane.inspect} lane" unless feature.lanes.include?(lane)

        lane
      end
      private_class_method :effective_lane

      # This metadata is also used to inspect an index while AI is off. Knowing
      # a triple alone never grants access to an adapter or a vector search.
      def embedding_space_for(organisation, space:)
        validate_space!(space)
        row = active_space_row(organisation) if space == :active
        row&.triple || configured_descriptor(organisation).triple
      end

      # A caller can supply a precomputed vector. Gate the actual read too,
      # without charging quota twice for a query that just spent its last credit.
      def search_space_for(organisation, vector:)
        ::Organisation.uncached do
          org = current_embedding_organisation(organisation)
          access = embedding_descriptor(org, :active)
          raise MissingCredentialError.new(reason: :access_changed) if vector.is_a?(::Lalabase::QueryEmbedding::Vector) && vector.source_key != embedding_source_key(org, access)

          access.triple
        end
      end

      def embedding_triple_for(organisation, package:)
        configured_descriptor(organisation, package).triple
      end

      def embedding_billing_credential(organisation, package: :current)
        configured_descriptor(organisation, package).credential
      end

      # A missing destination has no migration cost. On first setup there is
      # no previous target to compare against, but a real destination to fill.
      def embedding_switch?(organisation, package:)
        return false unless organisation

        destination = embedding_identity_for(organisation, package: package)
        previous = begin
          current_embedding_identity(organisation)
        rescue MissingCredentialError
          nil
        end
        destination != previous
      rescue MissingCredentialError
        false
      end

      def embedding_identity_for(organisation, package:)
        descriptor = configured_descriptor(organisation, package)
        identity = { triple: descriptor.triple, api_base: descriptor.api_base.presence }
        identity[:vertex] = descriptor.additional_config.values_at('project_id', 'location') if descriptor.provider_name == AiCredential::PROVIDER_GOOGLE
        identity
      end

      def current_embedding_identity(organisation)
        embedding_identity_for(organisation, package: :current)
      end

      def embedding_provider_name(organisation)
        package = curated_package(organisation)
        package ? package.embedding_credential&.provider : AiCredential.normalize_provider(organisation&.embedding_provider)
      end

      # Configuration and preview run before opt-in. The actual calls below
      # additionally require current opt-in and quota.
      def embedding_failure(organisation, space: :configured, package: :current)
        embedding_descriptor(organisation, space, package)
        nil
      rescue MissingCredentialError => e
        e.reason || :no_credential
      end

      def embedding_recipient_label(organisation, package:)
        target = configured_descriptor(organisation, package)
        activation_label(target.provider_name, target.credential, target.api_base)
      rescue MissingCredentialError
        nil
      end

      def embedding_destination_key(organisation, package:)
        configured_descriptor(organisation, package).key
      rescue MissingCredentialError
        nil
      end

      def embedding_source_key(organisation, access = search_access(organisation))
        Digest::SHA256.hexdigest([organisation.id, organisation.active_embedding_space_id, access&.key].to_json)
      end

      # Record the previously authorised reader in the existing package
      # selection audit. Never infer a switch just from two different triples.
      def embedding_transition_parameters(organisation, package:)
        { 'embedding_source_space_id' => organisation.active_embedding_space_id,
          'embedding_source_key' => search_access(organisation)&.destination,
          'embedding_target_key' => configured_descriptor(organisation, package).destination }
      end

      def embedding_switch_pending?(organisation)
        return false unless organisation.active_embedding_space_id

        row = active_space_row(organisation)
        target = configured_descriptor(organisation)
        return false if row.triple == target.triple

        selection = switch_selection(organisation, row, target)
        # A rollback retires the destination again. The old selection still
        # identifies the authorised reader, but its build has already finished.
        selection.present? && (target.retired_at.nil? || target.retired_at < selection.created_at)
      rescue MissingCredentialError
        false
      end

      def switch_selection(organisation, row, target)
        selection = ActsAsTenant.with_tenant(organisation) do
          Activity.where(organisation_id: organisation.id, trackable: organisation, action: AiProtocolActions::PACKAGE_SELECTED)
                  .reorder(created_at: :desc, id: :desc).select(:parameters, :created_at).first
        end
        params = selection&.parameters
        return unless params && params['to_package_id'] == organisation.ai_package_id
        return unless params['embedding_lane_moved'] == true || params['embedding_switch_continued'] == true
        return unless params['embedding_source_space_id'] == row.id && params['embedding_target_key'] == target.destination

        selection
      end
      private_class_method :switch_selection

      # Only the operator's explicit rollback may address a different held
      # space. A normal direct call must name the actual authorised reader.
      def for_embedding_space(embedding_space, organisation, rollback: false)
        raise Provider::Error, "Embedding space #{embedding_space.id} does not belong to organisation #{organisation&.id.inspect}" unless embedding_space.persisted? && embedding_space.organisation_id == organisation&.id

        provider_for_space(organisation, :active, row_id: embedding_space.id, rollback: rollback)
      end

      def embedding_credentials_for(organisation)
        target = configured_descriptor(organisation)
        if target.credential
          { api_base: nil, access_token: nil, organization_id: nil, ai_credential_id: target.credential.id }
        else
          { api_base: target.api_base, access_token: target.api_key, organization_id: target.organization_id, ai_credential_id: nil }
        end
      end

      def active_space_credential_error(organisation)
        row = active_space_row(organisation)
        descriptor_from_space(row) if row
        nil
      rescue MissingCredentialError => e
        MissingCredentialError.new("Embedding space #{organisation.active_embedding_space_id}: #{e.message}", reason: e.reason)
      end

      # The existing descriptor carries the resolved access through quota,
      # construction and billing. Never put secrets in a form or an activity.
      Descriptor = Struct.new(:provider_name, :model, :dims, :api_key, :organization_id,
                              :api_base, :additional_config, :credential, :triple, :retired_at, keyword_init: true) do
        def destination
          Digest::SHA256.hexdigest([triple, credential&.id, api_base.presence, organization_id.presence,
                                    credential&.region, additional_config&.values_at('project_id', 'location')].to_json)
        end

        def key
          Digest::SHA256.hexdigest([destination, api_key, credential&.included_in_quota?, additional_config].to_json)
        end
      end

      def search_access(organisation)
        embedding_descriptor(organisation, :active)
      rescue MissingCredentialError
        nil
      end
      private_class_method :search_access

      def embedding_descriptor(organisation, space, package = :current)
        validate_space!(space)
        target = configured_descriptor(organisation, package)
        return target if space == :configured

        row = active_space_row(organisation)
        return target unless row
        raise MissingCredentialError.new(reason: :conflict) if row.retired_at

        source = descriptor_from_space(row)
        # Same destination, possibly a rotated own key: the same vectors with
        # the current access. The snapshot takes a rotated key only when
        # EnsureSpace runs next, so the reader must not wait for it.
        return target if source.destination == target.destination

        params = switch_selection(organisation, row, target)&.parameters
        raise MissingCredentialError.new(reason: :conflict) unless params && params['embedding_source_key'] == source.destination && source.triple != target.triple

        # A package can supersede an own access while the own settings are
        # retained. Removing those credentials revokes the old reader too.
        raise MissingCredentialError.new(reason: :access_changed) if source.credential.nil? && configured_descriptor(organisation, nil).key != source.key

        source
      rescue ActiveRecord::Encryption::Errors::Decryption
        raise MissingCredentialError.new(reason: :no_credential)
      end
      private_class_method :embedding_descriptor

      def validate_space!(space)
        return if SPACES.include?(space)

        raise ArgumentError, "Unknown embedding space #{space.inspect} (expected :active or :configured)"
      end
      private_class_method :validate_space!

      # What a request of the standard way names, whatever model the package
      # names: a native access has always been asked for the one model below, and
      # its stored vectors are stamped with it. Another name here would search them
      # with vectors of another space. A compatible endpoint is asked for the model
      # that was configured. Only a generation is bound to the resolved model of
      # every provider (.generation_client).
      STANDARD_EMBEDDING_MODELS = {
        ::AiCredential::PROVIDER_OPENAI => OpenAiProvider::DEFAULT_EMBEDDING_MODEL,
        ::AiCredential::PROVIDER_GOOGLE => GoogleVertexProvider::DEFAULT_EMBEDDING_MODEL
      }.freeze

      def standard_embedding_model(descriptor)
        STANDARD_EMBEDDING_MODELS.fetch(descriptor.provider_name, descriptor.model)
      end
      private_class_method :standard_embedding_model

      def configured_descriptor(organisation, package = :current)
        raise MissingCredentialError.new(reason: :not_configured) unless organisation

        if package == :current
          package = organisation.ai_package
          raise MissingCredentialError.new(reason: :invalid_embedding_access) if organisation.ai_package_id && !package&.curated? && package&.kind != 'custom'

          package = nil if package&.kind == 'custom'
        end

        descriptor = if package
                       credential = package.embedding_credential
                       system_descriptor(credential, package.embedding_model, package.embedding_dims)
                     else
                       own_embedding_access(organisation)
                     end
        validate_embedding!(descriptor)
        # `model` stays the one that was configured, so that a missing one is
        # seen. What is sent and stamped is the standard way's (see above). A
        # stored reader, in contrast, keeps the model of its row (see below).
        descriptor.triple = ::Lalabase::Indexer::EmbeddingColumns.from(
          build_provider(descriptor, organisation, nil, :configured, model: standard_embedding_model(descriptor))
        )
        descriptor.retired_at = check_held_destination!(organisation, descriptor)&.retired_at
        descriptor
      rescue ActiveRecord::Encryption::Errors::Decryption
        raise MissingCredentialError.new(reason: :no_credential)
      end
      private_class_method :configured_descriptor

      # Internal generation selection deliberately ignores the legacy pointer,
      # held triples and adapter defaults. Never return the live descriptor.
      def generation_target(organisation, package:, authority:, retained: nil)
        access = generation_descriptor(organisation, package, retained:)
        ::Embeddings::Lifecycle::Target.from_access(organisation, package, access, authority)
      end

      # Who gets the texts of a generation, and where that is: the public label and
      # the location of the very access it goes through. What the standard index
      # holds under the same model, or what the package names by now, is no part of it.
      def generation_recipient(organisation, package:, stamp:)
        access = generation_descriptor(organisation, package, retained: stamp)
        [activation_label(access.provider_name, access.credential, access.api_base), processing_region(access.credential)]
      rescue ::Embeddings::Lifecycle::Refused
        nil
      end

      # Validate the model actually being used. An invalid proposal cannot
      # invalidate a retained stamp or supply an alternate access.
      def generation_descriptor(org, package, retained:)
        if package
          settings = package.embedding_credential&.additional_config
          raise MissingCredentialError unless settings.nil? || settings.is_a?(Hash)

          access = system_descriptor(package.embedding_credential, retained&.model || package.embedding_model,
                                     retained&.dims || package.embedding_dims)
        else
          access = own_embedding_access(org)
          if retained
            access.model = retained.model
            access.dims = retained.dims
          end
        end
        validate_embedding!(access)
        access
      rescue MissingCredentialError, ActiveRecord::Encryption::Errors::Decryption, TypeError
        raise ::Embeddings::Lifecycle::Refused.new(:invalid_access), cause: nil
      end
      private_class_method :generation_descriptor

      # Only the pre-send guard can request another construction. An
      # ambiguous HTTP result never goes back through the retry path.
      class RotatedBeforeSend < StandardError; end
      private_constant :RotatedBeforeSend

      # Where a provider takes one text per request, a list is that many requests,
      # each with its own look at the permission and its own second construction.
      # One text that was sent is never sent again for the sake of the next one.
      #
      # `not_sent` is said only while nothing of the whole call has left. After
      # that, a failure is a transport error, whichever request it came from.
      def embed_generation(lifecycle, route:, input:, &last_check)
        sent = false
        question = lambda do |org|
          last_check&.call(org)
          sent = true
        end
        # A Vertex list takes one request per text. Stop at the first
        # unusable answer, before any more texts leave the process.
        answers = generation_inputs(route, input).map do |part|
          answer = generation_answer(lifecycle, route, part, &question)
          ::Embeddings::Lifecycle::Answer.validate!(answer.fetch(:embeddings), inputs: Array(part).size, dims: route.target.dims)
          answer
        end
        raise ::Embeddings::Lifecycle::Refused, :stale unless lifecycle.current?(route)

        { embeddings: answers.flat_map { |answer| answer.fetch(:embeddings) }, total_tokens: answers.sum { |answer| answer.fetch(:total_tokens) } }
      rescue Provider::InvalidEmbeddingError
        raise ::Embeddings::Lifecycle::Refused.new(:invalid_answer), cause: nil
      rescue ::Embeddings::Lifecycle::Refused
        raise
      rescue StandardError
        raise ::Embeddings::Lifecycle::Refused.new(sent ? :transport_error : :not_sent), cause: nil
      end

      # How many texts one request to this provider may carry, nil without a limit.
      def texts_per_embedding_request(provider_name)
        PROVIDER_CLASSES.fetch(provider_name).texts_per_embedding_request
      end

      def generation_inputs(route, input)
        limit = texts_per_embedding_request(route.target.provider) if input.is_a?(Array)
        limit ? input.each_slice(limit).to_a : [input]
      end
      private_class_method :generation_inputs

      def generation_answer(lifecycle, route, input, &)
        generation_request(generation_client(lifecycle, route, &), route, input)
      rescue RotatedBeforeSend
        generation_request(generation_client(lifecycle, route, &), route, input)
      end
      private_class_method :generation_answer

      def generation_request(provider, route, input)
        if input.is_a?(Array)
          # A repeated or missing position would file a vector under the wrong text.
          return provider.embed_batch_with_usage(texts: input, model: route.target.model) do |positions|
            raise ::Embeddings::Lifecycle::Refused, :invalid_answer unless Provider.embedding_positions_match?(positions, count: input.size)
          end
        end

        # A single answer may leave its position out, and name no other one.
        result = provider.embed_with_usage(text: input, model: route.target.model) do |positions|
          raise ::Embeddings::Lifecycle::Refused, :invalid_answer unless Provider.embedding_positions_match?(positions, count: 1, allow_missing: true)
        end
        { embeddings: [result.fetch(:embedding)], total_tokens: result.fetch(:total_tokens) }
      end
      private_class_method :generation_request

      def generation_client(lifecycle, route, &last_check)
        raise ::Embeddings::Lifecycle::Refused, :unauthorized unless lifecycle.instance_of?(::Embeddings::Lifecycle)

        provider = nil
        lifecycle.with_transport_access(route) do |org, package|
          access = generation_descriptor(org, package, retained: route.target)
          guard = lambda do |&question|
            lifecycle.with_transport_access(route) do |current, selection|
              fresh = generation_descriptor(current, selection, retained: route.target)
              raise RotatedBeforeSend unless access.api_key == fresh.api_key

              question&.call(current)
            end
          end
          # The guard also stands in front of the exchange of a token, which
          # carries no text. Only the dispatch says that one is about to leave.
          provider = build_provider(access, org, guard, :generation, model: route.target.model, embedding_profile: route.target.profile,
                                                                     embedding_dispatch: -> { guard.call(&last_check) },
                                                                     **token_options(lifecycle, access))
        end
        # An adapter normally builds what it sends with lazily, after its
        # guard. Finish construction before the final access check.
        provider.prepare_embedding_transport!
        provider
      end
      private_class_method :generation_client

      # A token of Google belongs to the key, not to the route, and is kept for
      # one lifecycle object, which is one pass.
      def token_options(lifecycle, access)
        access.provider_name == AiCredential::PROVIDER_GOOGLE ? { service_accounts: lifecycle.service_accounts } : {}
      end
      private_class_method :token_options

      def own_embedding_access(organisation)
        name = AiCredential.normalize_provider(organisation.embedding_provider)
        raise MissingCredentialError.new(reason: :not_configured) unless name

        ensure_embedding_provider!(name)
        raise MissingCredentialError.new(reason: :not_configured) if organisation.embedding_access_token.blank?
        raise MissingCredentialError.new(reason: :no_credential, provider_name: name) unless organisation.has_own_embedding_credentials?(name)

        model = organisation.embedding_model
        model ||= OpenAiProvider::DEFAULT_EMBEDDING_MODEL if name == AiCredential::PROVIDER_OPENAI
        Descriptor.new(provider_name: name, model: model, dims: organisation.embedding_dims,
                       api_key: organisation.embedding_access_token, organization_id: organisation.embedding_organization_id,
                       api_base: organisation.embedding_api_base)
      end
      private_class_method :own_embedding_access

      def system_descriptor(credential, model, dims)
        raise MissingCredentialError.new(reason: :no_credential) unless credential&.usable_for?(:embedding)
        raise MissingCredentialError.new(reason: :invalid_embedding_access) if dims.nil?

        Descriptor.new(provider_name: credential.provider, model: model, dims: dims, credential: credential,
                       api_key: credential.access_token, organization_id: credential.organization_id,
                       api_base: credential.effective_api_base, additional_config: credential.additional_config)
      end
      private_class_method :system_descriptor

      def ensure_embedding_provider!(name)
        raise MissingCredentialError.new(reason: :unsupported_provider, provider_name: name) unless PROVIDER_CLASSES.key?(name)
        return if PROVIDER_CLASSES.fetch(name).supports_embeddings?

        raise MissingCredentialError.new(reason: :provider_incapable, provider_name: name)
      end
      private_class_method :ensure_embedding_provider!

      def validate_embedding!(descriptor)
        name = descriptor.provider_name
        ensure_embedding_provider!(name)
        raise MissingCredentialError.new(reason: :no_credential, provider_name: name) if descriptor.api_key.blank?
        raise MissingCredentialError.new(reason: :missing_embedding_model) if descriptor.model.blank?

        return if ::Organisation::SUPPORTED_DIMS.include?(descriptor.dims || Provider::DEFAULT_EMBEDDING_DIMS) && valid_embedding_endpoint?(descriptor)

        raise MissingCredentialError.new(reason: :invalid_embedding_access)
      end
      private_class_method :validate_embedding!

      def valid_embedding_endpoint?(descriptor)
        case descriptor.provider_name
        when AiCredential::PROVIDER_OPENAI_COMPATIBLE
          uri = URI.parse(descriptor.api_base.to_s)
          return false unless uri.is_a?(URI::HTTP) && uri.hostname.present? && !uri.userinfo && !uri.query && !uri.fragment
          return true if descriptor.credential

          uri.is_a?(URI::HTTPS) && Lalabase::PublicAddress.public_literal?(uri.hostname)
        when AiCredential::PROVIDER_GOOGLE
          config = descriptor.additional_config
          account = JSON.parse(descriptor.api_key)
          config.is_a?(Hash) && config['project_id'].present? && config['location'].to_s.match?(/\A[a-z]+-[a-z]+\d+\z/) &&
            account.is_a?(Hash) && AiCredentialProviderRules::GOOGLE_SERVICE_ACCOUNT_KEYS.all? { |key| account[key].present? }
        else
          descriptor.api_base.blank? &&
            (descriptor.credential.present? || (descriptor.api_key.size > 20 && descriptor.api_key.start_with?('sk-', 'org-')))
        end
      rescue URI::InvalidURIError, JSON::ParserError, TypeError
        false
      end
      private_class_method :valid_embedding_endpoint?

      # The unique index is per triple. It cannot safely hold vectors from
      # two deployments under the same name, even for an explicit new choice.
      def check_held_destination!(organisation, descriptor)
        return unless organisation.persisted?

        row = held_row(organisation, **descriptor.triple)
        return unless row

        stored = descriptor_from_space(row)
        return row if stored.destination == descriptor.destination

        raise MissingCredentialError.new(reason: :conflict)
      end
      private_class_method :check_held_destination!

      def descriptor_from_space(row)
        if row.access_token.present?
          raise MissingCredentialError.new(reason: :conflict) if row.ai_credential_id

          descriptor = Descriptor.new(provider_name: row.embedding_provider, model: row.embedding_model, dims: row.embedding_dims,
                                      api_key: row.access_token, api_base: row.api_base, organization_id: row.organization_id)
        else
          credential = space_credential(row)
          if (row.api_base.present? && row.api_base != credential.effective_api_base) ||
             (row.organization_id.present? && row.organization_id != credential.organization_id)
            raise MissingCredentialError.new(reason: :conflict)
          end

          descriptor = system_descriptor(credential, row.embedding_model, row.embedding_dims)
        end
        validate_embedding!(descriptor)
        descriptor.triple = row.triple
        descriptor
      rescue ActiveRecord::Encryption::Errors::Decryption
        raise MissingCredentialError.new(reason: :no_credential)
      end
      private_class_method :descriptor_from_space

      def space_credential(row)
        raise MissingCredentialError.new(reason: :conflict) if row.ai_credential_id.blank?

        credential = AiCredential.find_by(id: row.ai_credential_id)
        return credential if credential&.provider == row.embedding_provider && credential.usable_for?(:embedding)

        raise MissingCredentialError.new(reason: :invalid_embedding_access)
      end
      private_class_method :space_credential

      def active_space_row(organisation)
        return if organisation&.active_embedding_space_id.blank?

        held_space(organisation, organisation.active_embedding_space_id)
      end
      private_class_method :active_space_row

      def held_space(organisation, id)
        held_row(organisation, id:) || raise(MissingCredentialError.new(reason: :conflict))
      end
      private_class_method :held_space

      # A page that preloaded the spaces reads them from memory.
      def held_row(organisation, **attributes)
        spaces = organisation.association(:embedding_spaces) if organisation.association_cached?(:embedding_spaces)
        if spaces&.loaded?
          spaces.target.detect { |space| space.organisation_id == organisation.id && attributes.all? { |key, value| space.public_send(key) == value } }
        else
          ActsAsTenant.without_tenant { ::EmbeddingSpace.find_by(organisation_id: organisation.id, **attributes) }
        end
      end
      private_class_method :held_row

      # Read from storage on construction AND immediately before each
      # transmission. A long-lived worker can span revocation or a switch.
      def current_embedding_access(organisation, space, row_id:, rollback:)
        ::Organisation.uncached do
          org = current_embedding_organisation(organisation)
          if rollback
            configured_descriptor(org)
            descriptor = descriptor_from_space(held_space(org, row_id))
          else
            raise MissingCredentialError.new(reason: :conflict) if row_id && row_id != org.active_embedding_space_id

            descriptor = embedding_descriptor(org, space)
          end
          Gate.ensure_within_quota!(org, credential: descriptor.credential)
          [org, descriptor]
        end
      end
      private_class_method :current_embedding_access

      # Call inside Organisation.uncached: the stored selection, not a cached one.
      def current_embedding_organisation(organisation)
        org = ::Organisation.eager_load(ai_package: :embedding_credential).find_by(id: organisation.id)
        ensure_ai_enabled!(org)
        org
      end
      private_class_method :current_embedding_organisation

      def provider_for_space(organisation, space, row_id: nil, rollback: false)
        ensure_ai_enabled!(organisation)
        options = { row_id: row_id, rollback: rollback }
        org, access = current_embedding_access(organisation, space, **options)
        original = [org.ai_package_id, org.active_embedding_space_id, access.key]
        guard = lambda do
          current, latest = current_embedding_access(org, space, **options)
          raise MissingCredentialError.new(reason: :access_changed) unless original == [current.ai_package_id, current.active_embedding_space_id, latest.key]
        end
        build_provider(access, org, guard, rollback ? :rollback : space, model: access.triple.fetch(:embedding_model))
      end
      private_class_method :provider_for_space

      # model: what the requests name. For the standard way that is the model of
      # the stamp, for a generation the one of its target.
      def build_provider(descriptor, organisation, guard, space, model:, **)
        klass = PROVIDER_CLASSES.fetch(descriptor.provider_name)
        klass.new(api_key: descriptor.api_key, organisation_id_param: descriptor.organization_id,
                  organisation: organisation, uri_base: descriptor.api_base,
                  embedding_model: model, additional_config: descriptor.additional_config,
                  embedding_dims: descriptor.dims, billing_credential: descriptor.credential,
                  embedding_guard: guard, embedding_space: space,
                  search_key: (embedding_source_key(organisation, descriptor) if space == :active),
                  operator_endpoint: operator_endpoint?(descriptor.api_base, descriptor.credential), **)
      end
      private_class_method :build_provider

      # Did an operator choose this endpoint? Only when it is exactly the one an
      # AiCredential names. A BYOK endpoint comes with no credential, and a space row
      # whose own api_base differs from its credential's is not the operator's choice
      # either. Everything that is not provably the operator's is judged again for every
      # request (PublicEndpointAdapter); a self-hosted model server next to the app
      # belongs on a system credential for exactly that reason.
      def operator_endpoint?(api_base, credential)
        credential.present? && api_base.present? && api_base == credential.effective_api_base
      end
      private_class_method :operator_endpoint?

      # Diagnostics send only synthetic content. Listing an own access is
      # possible during setup, including while a package governs real work.
      def chat_probe(organisation)
        org = current_chat_organisation(organisation)
        instantiate_chat(org, resolve_chat(org, probe: true), probe: true)
      end

      def own_chat_probe(organisation)
        org = current_chat_organisation(organisation)
        instantiate_chat(org, resolve_chat(org, own: true, probe: true), own: true, probe: true)
      rescue MissingCredentialError
        nil
      end

      # Read the complete assignment in a single statement. This avoids
      # mixing an old organisation, a new tier and a cached credential.
      def current_chat_organisation(organisation)
        raise MissingCredentialError.new(reason: :no_chat_access) unless organisation.is_a?(::Organisation) && organisation.persisted?

        ::Organisation.uncached do
          ::Organisation.eager_load(ai_package: { tiers: :chat_credential }).where(id: organisation.id).to_a.first ||
            raise(MissingCredentialError.new(reason: :no_chat_access))
        end
      end
      private_class_method :current_chat_organisation

      # Both the registry and execution read this assignment. A dangling
      # reference is a failed package lookup, never an implicit deselection.
      def resolve_chat(organisation, utility: false, own: false, probe: false)
        raise MissingCredentialError.new(reason: :no_chat_access) unless organisation

        package = organisation.try(:ai_package) unless own
        if package&.curated?
          tier = curated_chat_tier(organisation, utility: utility)
          raise MissingCredentialError.new(reason: utility ? :missing_utility_tier : :missing_tier) unless tier

          return tier_access(tier)
        end
        raise MissingCredentialError.new(reason: :unsuitable_access) if !own && organisation.try(:ai_package_id) && package&.kind != 'custom'

        own_access(organisation, probe: probe)
      rescue ActiveRecord::Encryption::Errors::Decryption
        raise MissingCredentialError.new(reason: :unsuitable_access)
      end
      private_class_method :resolve_chat

      def own_access(org, probe:)
        name = AiCredential.normalize_provider(org.try(:ai_provider))
        raise MissingCredentialError.new(reason: :missing_provider) if name.nil?
        raise MissingCredentialError.new(reason: :unsupported_provider, provider_name: name) unless PROVIDER_CLASSES.key?(name)
        # Without a key nothing was chosen: the provider column may hold only its default.
        raise MissingCredentialError.new(reason: :no_chat_access) if org.try(:ai_access_token).blank?
        raise MissingCredentialError.new(reason: :own_vertex, provider_name: name) unless AiCredential.own_chat_providers.include?(name)
        raise MissingCredentialError.new(reason: :unsuitable_access, provider_name: name) unless org.own_ai_token_usable?(name)
        raise MissingCredentialError.new(reason: :missing_model, provider_name: name) unless probe || org.preferred_chat_model.present?

        { provider: name, api_key: org.ai_access_token, organization_id: org.ai_organization_id,
          api_base: org.ai_api_base, chat_model: org.preferred_chat_model.presence, credential: nil }
      end
      private_class_method :own_access

      def tier_access(tier)
        credential = tier.chat_credential
        reason = tier.chat_failure
        raise MissingCredentialError.new(reason: reason, provider_name: credential&.provider) if reason

        { provider: credential.provider, tier_id: tier.id, api_key: credential.access_token,
          organization_id: credential.organization_id, api_base: credential.effective_api_base,
          chat_model: tier.effective_chat_model, display_name: credential.display_name.presence,
          additional_config: credential.additional_config, credential: credential }
      end
      private_class_method :tier_access

      def instantiate_chat(org, access, **options)
        klass = PROVIDER_CLASSES.fetch(access[:provider])
        klass.new(api_key: access[:api_key], organisation_id_param: access[:organization_id],
                  organisation: org, uri_base: access[:api_base], chat_model: access[:chat_model],
                  provider_name: access[:display_name], additional_config: access[:additional_config],
                  billing_credential: access[:credential], chat_guard: chat_guard(org, access, options),
                  operator_endpoint: operator_endpoint?(access[:api_base], access[:credential]))
      end
      private_class_method :instantiate_chat

      # Never swap destinations during a tool loop. Check the effective
      # access, including rotation without a timestamp change, immediately
      # before dispatch. No lock is held across a network request.
      def chat_guard(org, access, options)
        original = chat_signature(org, access)
        lambda do
          current = current_chat_organisation(org)
          raise MissingCredentialError unless options[:probe] || current.ai_enabled?

          latest = resolve_chat(current, **options)
          raise MissingCredentialError unless original == chat_signature(current, latest)
        rescue MissingCredentialError
          raise MissingCredentialError.new(reason: :access_changed)
        end
      end
      private_class_method :chat_guard

      def chat_signature(org, access)
        credential = access[:credential]
        Digest::SHA256.digest([org.id, org.ai_enabled?, org.ai_package_id,
                               access.except(:credential), credential&.id, credential&.included_in_quota?].to_json)
      end
      private_class_method :chat_signature

      # GDPR org-level opt-in gate (audit 2026-07-03, item 1.2): no tenant content
      # may leave towards an LLM provider unless an org admin explicitly enabled
      # AI features.
      #
      # Enforcement model — read before "cleaning up" checks elsewhere:
      # * This raise is the BACKSTOP GUARANTEE. The legacy seam
      #   Organisation#ai_client delegates here, so both seams share one
      #   implementation.
      # * Pipeline entry points (EmbeddingProcessingService, indexer jobs,
      #   reindex/reprocessing services) additionally PRE-check ai_enabled? —
      #   those are quiet-skip/UX optimisations so jobs don't fail on an
      #   expected state. They may be removed without opening a bypass;
      #   this gate may not.
      def ensure_ai_enabled!(organisation)
        return if organisation&.ai_enabled?

        raise AiDisabledError, "AI features are not enabled for organisation #{organisation&.id || '(none)'}"
      end
    end
  end
end
