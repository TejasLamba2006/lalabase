# frozen_string_literal: true

# THE requirements side of the AI features — which lane, which tier, which metering
# action, which seam. Read by the UI gate (Organisation#ai_available_for?) AND by the
# routing (Lalabase::Llm::Factory.for_feature), so the two cannot drift apart.
# Entry point: fetch
module Lalabase
  module Llm
    # One entry per ROUTING DECISION (doc/ai_feature_registry_plan.md E2) — not per
    # call site, and not per ActionRegistry action: `summary` is booked by three
    # services with two different routing decisions, so an action-keyed table could
    # not answer for it. The criterion cuts in both directions, which is how you can
    # tell it is doing work: the three meetings services get three entries although
    # they share ONE inherited for_feature call site in BaseLlmService (their configuration is per subclass and
    # can diverge), while the assistant's surfaces share ONE entry (same job, one
    # decision) -- as the project chat did with it before projekt_chat_abbau.
    #
    # Why a registry at all: "may I offer this?" and "where does this go?" used to be
    # two independent derivations that agreed only by convention — and that
    # convention broke three times in one week (plan §1.2). Both questions now read
    # THIS table.
    #
    # The requirements are stated against what the FACTORY resolves for an org, never
    # against the org's provider columns (plan E7). That is what keeps this table
    # independent of the packages domain: when doc/ki_pakete_plan.md P2 changes how a
    # provider is resolved, it changes the innards of the resolution, and not one
    # line here.
    #
    # Factory.embedding_space_for exposes local index metadata for maintenance.
    # Actual vector searches must use Factory.search_space_for, which checks
    # current opt-in and the serving access even with a precomputed vector.
    module FeatureRegistry
      class InvalidFeatureError < StandardError; end

      # Chat and embeddings route independently (chat off ai_*, embeddings off embedding_*)
      # and their switching costs differ by orders of magnitude: a chat switch takes
      # effect immediately, an embedding switch forces a full reindex — without which
      # every search silently returns zero hits (plan §7.1, real incident 2026-07-30).
      # An entry therefore declares a SET of lanes, and the reason for a "no" always
      # names the lane it came from.
      #
      # `speech` is live speech recognition (the microphone button). It is a lane and
      # not a chat feature because nothing of the chat's routing answers for it: no
      # provider class, another protocol, a credential of its own
      # (Factory#speech_access).
      LANES = %i[chat embedding speech].freeze

      # Quota has a separate, dynamic gate. The UI can keep the button visible
      # and explain the current budget in its quota banner.
      REASONS = %i[ai_disabled no_chat_access no_credential provider_incapable unsupported_provider
                   not_configured conflict invalid_embedding_access missing_embedding_model
                   missing_model missing_tier missing_utility_tier missing_provider unsuitable_access own_vertex access_changed
                   speech_not_set_up own_key_without_speech speech_outside_package speech_outside_choice].freeze

      Feature = Struct.new(:key, :lanes, :action, :seam, :utility, keyword_init: true) do
        # A HELPER path (KI-Pakete P3, doc/ki_pakete_plan.md §2.1): it takes the
        # package's fast tier no matter which rung the org picked, because an
        # expensive model buys almost nothing here.
        def utility?
          !!utility
        end

        def multi_lane?
          lanes.size > 1
        end
      end

      # The answer, not a boolean (plan E4): a surface that only knows "no" cannot say
      # anything useful, and asking a second time for the reason would run the
      # resolution twice — two runs that can disagree.
      #
      # For a lane failure the hint uses the provider from that resolution.
      # On success there is no failed lane and no provider to look up again.
      Availability = Struct.new(:available, :reason, :provider_name, :lane, keyword_init: true) do
        def available?
          !!available
        end
      end

      module_function

      # Public so the guard spec can exercise it against a SYNTHETIC bad entry
      # without a fixture (precedent: ServiceConventionDetectors). Runs at load time
      # for every entry below, so a half-defined feature cannot be deployed.
      def validate_entry!(feature)
        raise InvalidFeatureError, "Feature #{feature.key.inspect} declares no lane" if feature.lanes.blank?

        unknown = feature.lanes - LANES
        raise InvalidFeatureError, "Feature #{feature.key.inspect} declares unknown lane(s) #{unknown.inspect}" if unknown.any?
      end

      def build_feature(key:, lanes:, action:, seam:, utility: false)
        Feature.new(key: key, lanes: lanes.freeze, action: action, seam: seam, utility: utility)
               .tap { |feature| validate_entry!(feature) }
      end

      # The 15 entries: the 12 of plan §E2, since K5b the glossary extraction, the
      # translation of a draft and, at the end, dictation. `action:` REFERENCES the ActionRegistry constant
      # rather than repeating its string, so a renamed action breaks loudly here
      # instead of quietly mis-attributing metering (plan §7.7).
      #
      # The Factory resolves each tier's provider, credential and model.
      # Helper features use the cheapest tier (utility: true). Other chat features
      # use the organisation's chosen tier. Their providers can differ. With a
      # single chat configuration, both paths use that configuration.
      FEATURES = [
        # The assistant's write paths (AssistantChatsController and
        # AssistantChatpostsController) enqueue the very same ChatResponseJob, so this
        # is one routing decision. Whoever wants a separate route splits the entry then.
        # Customer-facing answers use the organisation's selected tier.
        build_feature(key: :chat, lanes: %i[chat],
                      action: ActionRegistry::CHAT_MESSAGE, seam: 'ChatResponseJob'),
        build_feature(key: :document_summary, lanes: %i[chat], utility: true,
                      action: ActionRegistry::SUMMARY, seam: 'SummaryProcessingService'),
        build_feature(key: :ticket_summary, lanes: %i[chat], utility: true,
                      action: ActionRegistry::SUMMARY, seam: 'TicketSummaryService'),
        build_feature(key: :ask_ai_post, lanes: %i[chat],
                      action: ActionRegistry::POST_AI, seam: 'Actors::CreateAiPost'),
        build_feature(key: :customer_description, lanes: %i[chat],
                      action: ActionRegistry::CUSTOMER_DESCRIPTION, seam: 'CustomerDescriptionGenerator'),
        # Extraction, not composition: the answer is a list of names out of a
        # transcript, and the cheap model finds them.
        build_feature(key: :meeting_participant_detection, lanes: %i[chat], utility: true,
                      action: ActionRegistry::PARTICIPANT_DETECTION,
                      seam: 'Meetings::ParticipantDetectionService'),
        # The two READING features of the meeting pipeline stay on the org's own
        # rung: a meeting summary and an analysis are what the customer reads and
        # judges the AI by, so the quality choice is theirs to make.
        build_feature(key: :meeting_summary, lanes: %i[chat],
                      action: ActionRegistry::SUMMARY, seam: 'Meetings::SummaryService'),
        build_feature(key: :meeting_analysis, lanes: %i[chat],
                      action: ActionRegistry::MEETING_ANALYSIS, seam: 'Meetings::AnalysisService'),
        # Proposals the user reviews and accepts one by one before anything is
        # created — a wrong suggestion costs a click, not a wrong artefact.
        build_feature(key: :meeting_ticket_suggestions, lanes: %i[chat], utility: true,
                      action: ActionRegistry::TICKET_SUGGESTIONS,
                      seam: 'Meetings::TicketSuggestionService'),
        build_feature(key: :content_indexing, lanes: %i[embedding],
                      action: ActionRegistry::DOCUMENT_INDEXING, seam: 'EmbeddingProcessingService'),
        build_feature(key: :semantic_search, lanes: %i[embedding],
                      action: ActionRegistry::SEMANTIC_SEARCH, seam: 'Lalabase::QueryEmbedding'),
        # BOTH lanes in one operation (ProjectIndexerJob#generate_layer_4_and_3 builds
        # a chat provider AND an embedding provider), which is why an entry declares a
        # SET of lanes at all.
        #
        # action: nil is a VERIFIED fact, not an omission — this path books no
        # UsageTracking record today, neither for the Layer-4 chat call nor for the
        # embeddings (checked across app/jobs/project_indexer_job.rb and
        # app/services/lalabase/indexer/). That is a metering gap (plan §7.7), and
        # naming an action here would paper over it.
        #
        # utility: true covers the CHAT half only — the embedding lane has no
        # ladder to be cheap on (a package carries exactly one embedding model,
        # §2). The chat half writes the Layer-4 vision and the capability
        # descriptions that feed retrieval; that is indexing scaffolding, read by
        # the RAG pipeline rather than by a person, and it runs over whole
        # repositories, which is where an expensive rung would be felt most.
        build_feature(key: :repository_indexing, lanes: %i[chat embedding], utility: true,
                      action: nil, seam: 'ProjectIndexerJob'),
        # The glossary extraction (K5b): one call per batch of up to 60 candidate
        # terms, out of the texts of the whole organisation. Deliberately NOT
        # utility: telling the product and field names of an organisation from
        # ordinary words over its whole catalogue is the product here, not a
        # helper, and every candidate a weaker model gets wrong costs a person a
        # decision on a proposal (or loses a term nobody proposes). So it runs on
        # the organisation's own rung, like the meeting analysis.
        build_feature(key: :glossary_extraction, lanes: %i[chat],
                      action: ActionRegistry::GLOSSARY_EXTRACTION, seam: 'Glossary::Classifier'),
        # The translate button of a field somebody writes to others in (a message,
        # later a comment and a ticket): the writer's own draft, in another
        # language. Utility: the writer reads the result in the field before it is
        # sent and can take it back, a small model translates a message well, and
        # the button is pressed while somebody waits, so the faster rung is also
        # the better one.
        build_feature(key: :draft_translation, lanes: %i[chat], utility: true,
                      action: ActionRegistry::TRANSLATION, seam: 'Translations::Draft'),
        # The microphone button of a field somebody writes in: their voice goes to a
        # live speech recognition and comes back as words while they speak. The only
        # row of the speech lane, and never utility: that lane has no rungs.
        build_feature(key: :dictation, lanes: %i[speech],
                      action: ActionRegistry::DICTATION, seam: 'Dictations::Session')
      ].freeze

      BY_KEY = FEATURES.index_by(&:key).freeze

      # Files that resolve a provider through the raw lanes (Factory.for_chat /
      # for_embeddings) WITHOUT a registry row of their own. Read by the R5
      # completeness guard (feature_registry_guard_spec, plan §5.3 Guard B): a file
      # that routes and is neither a registered seam nor listed here breaks the
      # build. Classify-or-explain, the UserDataExports::Registry::EXCLUDED
      # contract — and like there, the REASON is the entry: an entry that cannot
      # say why it is no feature does not belong on this list, it belongs in
      # FEATURES.
      #
      # Shrink-only: an entry leaves when its caller either gets a registry row or
      # dies. It never absorbs a new caller silently — the guard's stale check
      # fails on entries that stopped routing.
      #
      # `calls:` is why an exemption cannot quietly grow. An entry excuses a
      # FILE, and without a count the file may then collect any number of further
      # routing calls — possibly for a real feature — because "at least one call
      # is still here" stays true (cross-model review 2026-08-03). The number is
      # the inventory: changing it is a reviewed diff, which is the whole point
      # of the list.
      EXCLUDED_CALLERS = {
        'app/services/lalabase/llm/connection_check.rb' => {
          calls: 1,
          reason: 'the connection test: probes the org\'s ACTUAL chat resolution once and renders a ' \
                  'flash — diagnostics for the settings screen, not a user-facing feature, so a registry ' \
                  'row would put a probe on the gate map and hand it an Availability nobody reads. ' \
                  'MOVED here from ai_settings_controller.rb with S7, together with the probe itself: ' \
                  'it now has two buttons behind it and routes through Factory#chat_probe, the gate-free ' \
                  'twin of the chat lane (doc/ki_bereich_navigation_plan.md, gap L6). ' \
                  '⚠️ Spelled with a # on purpose — the guard greps this file too, and the dotted form ' \
                  'in a reason string makes the registry look like a routing caller of itself'
        },
        'app/services/lalabase/llm/model_catalogue.rb' => {
          calls: 1,
          reason: 'the model choice of "Eigene Konfiguration": lists the chat models of the ' \
                  'organisation\'s OWN key through Factory#own_chat_probe, also while a package routes ' \
                  'its chat. A models list sends no tenant content and spends nothing, so it asks no ' \
                  'gate, and no chat runs through it: a registry row would gate a feature that is none. ' \
                  '⚠️ Spelled with a # on purpose, as above'
        },
        'app/services/embeddings/organisation_reindexer.rb' => {
          calls: 1,
          reason: 'ops machinery (embedding v2): rebuilds vector spaces for a model flip under operator ' \
                  'control — not a user feature, and it must keep working for orgs whose FEATURE gates ' \
                  'say no (that is what a repair tool is for); the factory\'s own fail-closed gates still apply'
        }
      }.freeze

      # Factory resolutions that must NEVER get a registry row (plan §7.5) because
      # they never call a provider. Listed with a reason so a completeness sweep
      # cannot "tidy them up" into features.
      UNGATED_RESOLUTIONS = {
        'Lalabase::Llm::Factory.embedding_space_for' =>
          'resolves local index metadata for maintenance even when AI is off. ' \
          'It grants no access to vector search and never sends data or consumes quota.'
      }.freeze

      # @raise [KeyError] for an unknown key — loudly on purpose: a typo in a gate
      #   must not answer "not available" and hide a working feature.
      def fetch(key)
        BY_KEY.fetch(key.to_sym) do
          raise KeyError, "Unknown AI feature #{key.inspect} (known: #{keys.join(', ')})"
        end
      end

      def keys
        BY_KEY.keys
      end

      def all
        FEATURES
      end

      # Would the routing for this feature succeed for this org? The gate is DEFINED
      # as that question (plan §5.3 point 1) rather than derived alongside it, which
      # is what makes gate and route structurally unable to disagree.
      #
      # Beratend / advisory only: the fail-closed gates at the seam
      # (Factory#ensure_ai_enabled!, Gate.ensure_within_quota!) stay where they are
      # and run regardless (plan §7.3).
      # @return [Availability]
      def resolve(key, organisation)
        feature = fetch(key)
        # Opt-in first, in the same fail-closed order as the seam: an org without the
        # GDPR opt-in has ONE problem, and naming a credential problem instead sends
        # its admin to the wrong settings page.
        #
        # Deliberately WITHOUT an i18n text of its own: :ai_disabled reuses the
        # canonical shared.ai.disabled_member_hint / _admin_hint (plan E4 — reuse, do
        # not fork), which is why shared.ai.unavailable carries no ai_disabled key.
        return Availability.new(available: false, reason: :ai_disabled) unless organisation&.ai_enabled?

        feature.lanes.each do |lane|
          reason, provider = lane_failure(lane, feature, organisation)
          next if reason.nil?

          # First failure wins, in DECLARED lane order — reason and lane belong
          # together, so an org missing both configurations is told about one lane at
          # a time instead of getting a mixed answer.
          return Availability.new(available: false, reason: reason, provider_name: provider, lane: lane)
        end

        Availability.new(available: true)
      end

      # The sentence a surface shows when it withholds a feature. ONE place, because
      # the reason set and its copy are the same contract this module already owns —
      # the guard spec below already enforces a shared.ai.unavailable.<reason> per
      # locale for every reason but :ai_disabled.
      #
      # :ai_disabled deliberately reuses the canonical opt-in copy rather than a forked
      # key (E4) — the same decision the locale file records above the block.
      # A nil availability means "no organisation at all", which resolve(key, nil)
      # answers as :ai_disabled too; saying it here keeps every caller's nil branch out.
      # KNOWN LIMIT (adversarial review R3-B4, deferred to the flat R4 rollout):
      # :ai_disabled always answers with the MEMBER copy — this method has no user
      # context, so an admin reads "an administrator can enable it" about themself.
      # The admin/member split lives with the surfaces that know their audience.
      # @return [String, nil] nil for an available feature
      def unavailable_hint(availability, _organisation)
        return nil if availability&.available?
        return I18n.t('shared.ai.disabled_member_hint') if availability.nil? || availability.reason == :ai_disabled

        I18n.t("shared.ai.unavailable.#{availability.reason}", provider: provider_label(availability.provider_name))
      end

      # The name an admin knows from the AI settings screen, not the routing key —
      # "OpenAI (GPT)" says something to them, "openai" does not.
      def provider_label(name)
        ::AiCredential.provider_display_names.fetch(name, name)
      end
      private_class_method :provider_label

      # @return [Array(Symbol, String), nil] [reason, provider] on failure, nil when
      #   the lane is usable.
      def lane_failure(lane, feature, organisation)
        case lane
        when :embedding then embedding_failure(organisation, feature.key == :semantic_search ? :active : :configured)
        when :speech then speech_failure(organisation)
        else chat_failure(feature, organisation)
        end
      end
      private_class_method :lane_failure

      # Nothing is derived here: the Factory resolves the lane once and names the
      # reason with it, so this gate cannot answer for another credential than the
      # one a dictation runs on.
      def speech_failure(organisation)
        access = Factory.speech_access(organisation)
        [access.refusal, access.provider_name] if access.refusal
      end
      private_class_method :speech_failure

      def chat_failure(feature, organisation)
        Factory.chat_failure(organisation, utility: feature.utility?)
      end
      private_class_method :chat_failure

      def embedding_ready?(organisation)
        embedding_failure(organisation).nil?
      end

      def embedding_failure(organisation, space = :configured)
        reason = Factory.embedding_failure(organisation, space: space)
        [reason, Factory.embedding_provider_name(organisation)] if reason
      end
      private_class_method :embedding_failure

      private_class_method :build_feature
    end
  end
end
