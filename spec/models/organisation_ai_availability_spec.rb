# frozen_string_literal: true

require 'rails_helper'

# Compare chat availability against the independent credential predicate and
# assert failures explicitly. Embedding and speech have separate requirements.
RSpec.describe 'Organisation AI feature availability', :ci_guard do
  # AiCredential.active_for_provider caches for 5 minutes; a leftover key from a
  # neighbouring example would answer for this one.
  before { Rails.cache.clear }

  # ── the five org states of the DoD matrix ────────────────────────────────────
  # Each builder returns a FRESH org: availability memoises per instance, so a state
  # must never be a mutated twin of another.

  def state_without_opt_in
    create(:organisation, :ai_disabled, preferred_chat_model: 'gpt-test', ai_access_token: 'sk-org-own-1234567890abcdef')
  end

  def state_opted_in_without_credential
    create(:organisation, ai_enabled: true, ai_provider: 'openai')
  end

  # BOTH lanes BYOK — the org that needs nothing from us. The two token columns are
  # independent, which is exactly why the state has to set both to be "configured".
  def state_byok
    create(:organisation, ai_enabled: true, ai_provider: 'openai',
                          preferred_chat_model: 'gpt-test', ai_access_token: 'sk-org-own-1234567890abcdef',
                          embedding_provider: 'openai', embedding_access_token: 'sk-org-own-embed-1234567890')
  end

  def state_unassigned_credential
    create(:ai_credential, :active)
    create(:organisation, ai_enabled: true, ai_provider: 'openai')
  end

  # A long-lived org carrying a provider the Factory cannot build. Written with
  # update_columns because the inclusion validations reject the value today — which
  # is the point: this state exists only as legacy data, and the gate still has to
  # answer for it instead of offering a button that raises at the seam.
  def state_legacy_provider
    org = create(:organisation, ai_enabled: true, ai_provider: 'openai')
    org.update_columns(ai_provider: 'cohere', embedding_provider: 'cohere')
    org.reload
  end

  # ── the pre-registry formulas (the "ALT" side of the comparison) ─────────────

  # Exactly what every chat gate computed before R1 (spelled ai_enabled? &&
  # has_valid_ai_configuration?(chat_provider_name) then, and reachable through the
  # ai_available_for_chat? facade R2 deleted), written out here so the comparison
  # cannot become a tautology.
  def legacy_chat_availability(org)
    org.ai_enabled? && !!org.has_valid_ai_configuration?(Lalabase::Llm::Factory.chat_provider_name(org))
  end

  # A literal list keeps a missing registry entry visible.
  def chat_features
    %i[chat document_summary ticket_summary ask_ai_post meeting_participant_detection
       meeting_summary meeting_analysis meeting_ticket_suggestions customer_description
       glossary_extraction draft_translation]
  end

  embedding_features = %i[content_indexing semantic_search]

  # Check the reason independently of the yes/no answer for each organisation.
  [
    { label: 'kein Opt-in', builder: :state_without_opt_in,
      embedding: { available: false, reason: :ai_disabled, lane: nil },
      description: { available: false, reason: :ai_disabled } },
    { label: 'Opt-in ohne Credential', builder: :state_opted_in_without_credential,
      embedding: { available: false, reason: :not_configured, lane: :embedding },
      description: { available: false, reason: :no_chat_access } },
    { label: 'BYOK (beide Lanes)', builder: :state_byok,
      embedding: { available: true, reason: nil, lane: nil },
      description: { available: true, reason: nil } },
    { label: 'Nicht gewählter Systemzugang', builder: :state_unassigned_credential,
      embedding: { available: false, reason: :not_configured, lane: :embedding },
      description: { available: false, reason: :no_chat_access } },
    { label: 'Legacy-Provider (cohere)', builder: :state_legacy_provider,
      embedding: { available: false, reason: :unsupported_provider, lane: :embedding },
      description: { available: false, reason: :unsupported_provider } }
  ].each do |state|
    context "org state: #{state[:label]}" do
      let(:org) { send(state[:builder]) }

      it 'answers every chat feature exactly like the pre-registry formula' do
        expected = legacy_chat_availability(org)

        chat_features.each do |key|
          expect(org.ai_available_for?(key).available?).to be(expected), "#{key} diverged"
        end
      end

      it 'explains customer description availability using the chat lane' do
        availability = org.ai_available_for?(:customer_description)

        expect(availability.available?).to be(state[:description][:available])
        expect(availability.reason).to eq(state[:description][:reason])
        expect(availability.lane).to eq(org.ai_available_for?(:chat).lane)
        expect(availability.provider_name).to eq(org.ai_available_for?(:chat).provider_name)
      end

      embedding_features.each do |key|
        it "checks #{key} on the embedding lane" do
          availability = org.ai_available_for?(key)

          expect(availability.available?).to be(state[:embedding][:available]), "#{key} diverged"
          expect(availability.reason).to eq(state[:embedding][:reason]), "#{key} reason diverged"
          expect(availability.lane).to eq(state[:embedding][:lane]), "#{key} lane diverged"
        end
      end

      it 'answers the two-lane feature as the AND over both lanes' do
        both_lanes = legacy_chat_availability(org) && state[:embedding][:available]

        expect(org.ai_available_for?(:repository_indexing).available?).to be(both_lanes)
      end
    end
  end

  # R2 DISSOLVED the 'ai_available_for_chat? is answered BY the registry (E5)'
  # describe that stood here: E5 said "two names, one truth", and there is only one
  # name left. Neither half of it was dropped, both moved to where they still bite:
  #
  # * "the registry's answer WINS" only means something at a REAL call site now, so
  #   it moved to spec/requests/organisations/meetings_spec.rb ('each AI surface asks
  #   its own feature key'), same stubbing technique, aimed at a controller and three
  #   partials instead of at a facade.
  # * "there is only ONE resolution" is the memoisation block at the bottom of this
  #   file — with the facade gone, resolving once per instance IS the whole claim.
  #
  # Worth recording why the original was written at all: E5 was the one R1 claim that
  # nothing measured. With the facade reverted to its pre-R1 formula, this file,
  # organisation_spec.rb, all of spec/services/lalabase/llm and both meetings request
  # specs stayed green — 1008 examples, 0 failures.

  it 'allows customer descriptions with an Anthropic key and no system credential' do
    org = create(:organisation, ai_enabled: true, ai_provider: 'anthropic',
                                ai_access_token: "sk-ant-#{'a' * 95}", preferred_chat_model: 'claude-org')

    availability = org.ai_available_for?(:customer_description)

    expect(availability).to be_available
    expect(availability.reason).to be_nil
    expect(availability.provider_name).to be_nil
  end

  it 'refuses the embedding lane on a chat-only system credential' do
    create(:ai_credential, :active, :chat_only)
    org = create(:organisation, ai_enabled: true, ai_provider: 'openai')
    org.update!(ai_access_token: 'sk-test-0000000000000000', preferred_chat_model: 'gpt-test')

    expect(org.ai_available_for?(:chat)).to be_available
    expect(org.ai_available_for?(:semantic_search)).not_to be_available
    expect(org.ai_available_for?(:semantic_search).reason).to eq(:not_configured)
  end

  describe 'the reasons carry what a surface needs to explain them' do
    it 'names no lane and no provider for a missing opt-in — that org has one problem' do
      availability = state_without_opt_in.ai_available_for?(:chat)

      expect(availability.reason).to eq(:ai_disabled)
      expect(availability.lane).to be_nil
      expect(availability.provider_name).to be_nil
    end

    # Without a package or an own key nothing was chosen: the provider column may
    # hold only its default, and naming it would send the admin after the wrong access.
    it 'names no provider for chat when only the provider column names one' do
      org = state_opted_in_without_credential
      org.update!(ai_provider: 'google')

      expect(org.ai_available_for?(:chat)).to have_attributes(reason: :no_chat_access, provider_name: nil)
    end

    it 'raises on an unknown feature key instead of answering "not available"' do
      expect { state_byok.ai_available_for?(:no_such_feature) }.to raise_error(KeyError)
    end
  end

  # Plan §7.1: the two lanes must not merge. These two examples fail the moment an
  # embedding question is answered out of the chat columns (which is what
  # meetings/_search_status.html.erb does today) or vice versa.
  describe 'lane separation' do
    it 'offers chat but not search when only the chat lane is configured' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai',
                                  preferred_chat_model: 'gpt-test', ai_access_token: 'sk-org-own-1234567890abcdef')

      expect(org.ai_available_for?(:chat)).to be_available
      search = org.ai_available_for?(:semantic_search)
      expect(search).not_to be_available
      expect(search.reason).to eq(:not_configured)
      expect(search.lane).to eq(:embedding)
    end

    it 'offers search but not chat when only the embedding lane is configured' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai',
                                  embedding_provider: 'openai', embedding_access_token: 'sk-org-own-embed-1234567890')

      expect(org.ai_available_for?(:semantic_search)).to be_available
      chat = org.ai_available_for?(:chat)
      expect(chat).not_to be_available
      expect(chat.reason).to eq(:no_chat_access)
      expect(chat.lane).to eq(:chat)
    end

    it 'fails a two-lane feature on the lane that is actually missing' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai',
                                  preferred_chat_model: 'gpt-test', ai_access_token: 'sk-org-own-1234567890abcdef')

      availability = org.ai_available_for?(:repository_indexing)

      expect(availability).not_to be_available
      expect(availability.reason).to eq(:not_configured)
      expect(availability.lane).to eq(:embedding)
    end
  end

  # Five org states are five POINTS, and the predicate has more branches than that.
  # Each example here is a branch of the new embedding predicate that no other
  # example in this file executes.
  describe 'states the five-state matrix does not reach' do
    it 'treats a deactivated system credential as no configuration, on both lanes' do
      create(:ai_credential, :active_disabled)
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai')

      expect(org.ai_available_for?(:chat)).not_to be_available
      expect(org.ai_available_for?(:chat).reason).to eq(:no_chat_access)
      expect(org.ai_available_for?(:semantic_search)).not_to be_available
      expect(org.ai_available_for?(:semantic_search).reason).to eq(:not_configured)
    end

    # A curated package owns the embedding model. Test each half with
    # the other present, including a historical endpoint in uri_base.
    it 'refuses a chosen system credential missing its endpoint or a package missing its model' do
      access = create(:ai_credential, :openai_compatible, :eu_company, :embedding_only)
      package = create(:ai_package, embedding_credential: access, embedding_model: 'bge-m3')
      org = create(:organisation, ai_enabled: true, ai_package: package)
      package.update_columns(embedding_model: nil)
      expect(org.reload.has_valid_embedding_configuration?('openai_compatible')).to be(false)

      package.update!(embedding_model: 'bge-m3')
      access.update_columns(api_base: nil, additional_config: {})
      expect(org.reload.has_valid_embedding_configuration?('openai_compatible')).to be(false)

      access.update_columns(additional_config: { 'uri_base' => 'https://eu.example/v1' })
      expect(org.reload.has_valid_embedding_configuration?('openai_compatible')).to be(true)
    end

    # The BYOK twin of the same question, and the reason the branch is written at
    # all: new rows are covered by the presence validation on
    # embedding_api_base/embedding_model, so this can only ever fire for rows
    # written before it — which is precisely why nothing else executes it.
    it 'refuses a legacy openai_compatible BYOK row whose base URL or model went missing' do
      org = create(:organisation, ai_enabled: true, embedding_provider: 'openai_compatible',
                                  embedding_access_token: 'sk-own-compatible-1234567890',
                                  embedding_api_base: 'https://eu.example/v1', embedding_model: 'bge-m3')
      expect(org.has_valid_embedding_configuration?('openai_compatible')).to be(true)

      org.update_columns(embedding_model: nil)
      expect(org.has_valid_embedding_configuration?('openai_compatible')).to be(false)

      org.update_columns(embedding_model: 'bge-m3', embedding_api_base: nil)
      expect(org.has_valid_embedding_configuration?('openai_compatible')).to be(false)
    end

    # A legacy provider on ONE column only. The lanes read different columns, so
    # "unsupported" has to stay on the lane that carries it: an org that can still
    # chat must not lose its chat because its embedding column went stale.
    it 'keeps an unsupported provider on the lane that actually carries it' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai',
                                  preferred_chat_model: 'gpt-test', ai_access_token: 'sk-org-own-1234567890abcdef',
                                  embedding_provider: 'openai', embedding_access_token: 'sk-org-own-embed-1234567890')
      org.update_columns(embedding_provider: 'cohere')

      expect(org.ai_available_for?(:chat)).to be_available
      search = org.ai_available_for?(:semantic_search)
      expect(search.reason).to eq(:unsupported_provider)
      expect(search.lane).to eq(:embedding)
      expect(search.provider_name).to eq('cohere')
    end

    it 'keeps own chat independent of the operator default until a search is chosen' do
      create(:ai_credential, :active)
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai',
                                  preferred_chat_model: 'gpt-test', ai_access_token: 'sk-org-own-1234567890abcdef')

      expect(org.ai_available_for?(:chat)).to be_available
      expect(org.ai_available_for?(:semantic_search)).not_to be_available
      expect(org.ai_available_for?(:repository_indexing)).not_to be_available

      org.update!(embedding_provider: 'openai', embedding_access_token: 'sk-org-own-embed-1234567890')
      expect(org.reload.ai_available_for?(:chat)).to be_available
      expect(org.ai_available_for?(:semantic_search)).to be_available
      expect(org.ai_available_for?(:repository_indexing)).to be_available
    end
  end

  # The verified hard boundary (plan §2.5): AnthropicProvider inherits
  # supports_embeddings? = false and does not override it.
  describe 'the Anthropic case' do
    let(:org) do
      create(:organisation, ai_enabled: true, ai_provider: 'anthropic',
                            preferred_chat_model: 'claude-test', ai_access_token: "sk-ant-#{'a' * 95}")
    end

    it 'serves every chat feature' do
      chat_features.each do |key|
        expect(org.ai_available_for?(key)).to be_available, "#{key} unexpectedly unavailable"
      end
    end

    # Reachable ONLY as legacy data: the embedding_provider inclusion validation
    # rejects a chat-only provider today, so update_columns is how this row comes to
    # exist at all. Worth pinning anyway — the reason exists for exactly these rows,
    # and "unreachable" is a property of today's validation, not of the data.
    it 'reports incapability — not a missing credential — for every embedding feature' do
      org.update_columns(embedding_provider: 'anthropic')

      # One instance answers all three: the memo is per FEATURE key, and nothing was
      # resolved on this org before the column changed.
      (embedding_features + [:repository_indexing]).each do |key|
        availability = org.ai_available_for?(key)

        expect(availability).not_to be_available, "#{key} unexpectedly available"
        expect(availability.reason).to eq(:provider_incapable), "#{key} reason diverged"
        expect(availability.lane).to eq(:embedding)
      end
    end
  end

  # Plan §5.3 point 1 in test form: gate and route read the SAME row, so they cannot
  # disagree. Both directions of the same table.
  describe 'gate and route are paired' do
    it 'offers and routes customer descriptions through the organisation’s compatible endpoint' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai_compatible',
                                  ai_access_token: 'sk-mistral-own-token-1234567890',
                                  ai_api_base: 'https://api.mistral.ai/v1',
                                  preferred_chat_model: 'mistral-small-latest')
      create(:ai_credential, :active, provider: 'openai')
      expect(org.ai_available_for?(:customer_description)).to be_available
      provider = Lalabase::Llm::Factory.for_feature(:customer_description, org)
      expect(provider).to be_a(Lalabase::Llm::OpenAiCompatibleProvider)
      expect(provider.default_chat_model).to eq('mistral-small-latest')
      expect(provider.billing_credential).to be_nil
    end

    it 'routes a chat feature to the org\'s own provider' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'anthropic',
                                  preferred_chat_model: 'claude-test', ai_access_token: "sk-ant-#{'a' * 95}")

      expect(org.ai_available_for?(:chat)).to be_available
      expect(Lalabase::Llm::Factory.for_feature(:chat, org)).to be_a(Lalabase::Llm::AnthropicProvider)
    end

    it 'routes an embedding feature through the embedding lane' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'anthropic',
                                  preferred_chat_model: 'claude-test', ai_access_token: "sk-ant-#{'a' * 95}",
                                  embedding_provider: 'openai', embedding_access_token: 'sk-org-own-embed-1234567890')

      expect(Lalabase::Llm::Factory.for_feature(:semantic_search, org, space: :active))
        .to be_a(Lalabase::Llm::OpenAiProvider)
    end

    # The ArgumentError examples below prove that a lane MUST be named. This proves
    # the name is then USED: the two lanes of the one two-lane feature land on two
    # different providers out of the same registry row. Without it, effective_lane
    # could ignore its argument entirely and only the raises would notice.
    it 'routes each lane of the two-lane feature to that lane\'s own provider' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'anthropic',
                                  preferred_chat_model: 'claude-test', ai_access_token: "sk-ant-#{'a' * 95}",
                                  embedding_provider: 'openai', embedding_access_token: 'sk-org-own-embed-1234567890')

      expect(Lalabase::Llm::Factory.for_feature(:repository_indexing, org, lane: :chat))
        .to be_a(Lalabase::Llm::AnthropicProvider)
      expect(Lalabase::Llm::Factory.for_feature(:repository_indexing, org, lane: :embedding, space: :configured))
        .to be_a(Lalabase::Llm::OpenAiProvider)
    end

    # Both mandatory arguments exist for the same reason: every plausible default has
    # a SILENT failure mode (the wrong vector space, or a lane that routes to a
    # different provider than the caller assumed). An ArgumentError has none.
    it 'refuses to guess the vector space' do
      expect { Lalabase::Llm::Factory.for_feature(:semantic_search, state_byok) }
        .to raise_error(ArgumentError, /space/)
    end

    it 'refuses to guess the lane of a two-lane feature' do
      expect { Lalabase::Llm::Factory.for_feature(:repository_indexing, state_byok) }
        .to raise_error(ArgumentError, /lane/)
    end

    it 'refuses a lane the feature does not declare' do
      expect { Lalabase::Llm::Factory.for_feature(:chat, state_byok, lane: :embedding) }
        .to raise_error(ArgumentError, /embedding/)
    end

    # Adversarial review B4: a surplus space: on a chat route was swallowed
    # silently — the caller believed it addressed a vector space while routing
    # chat, the exact silent-failure class the kwarg exists to prevent.
    it 'refuses a surplus space: on a chat-lane route' do
      expect { Lalabase::Llm::Factory.for_feature(:chat, state_byok, space: :active) }
        .to raise_error(ArgumentError, /space/)
    end
  end

  # Plan §7.3: the availability service is ADVISORY. The fail-closed gates at the seam
  # do not care what it said a moment ago — which is also what makes per-instance
  # memoisation safe.
  describe 'fail-closed layering' do
    it 'still refuses at the seam when the opt-in is withdrawn after the gate said yes' do
      org = state_byok
      expect(org.ai_available_for?(:chat)).to be_available

      org.update!(ai_enabled: false)

      expect { Lalabase::Llm::Factory.for_feature(:chat, org) }
        .to raise_error(Lalabase::Llm::AiDisabledError)
      expect(org.ai_available_for?(:chat).reason).to eq(:ai_disabled)
    end

    it 'refuses customer descriptions without opt-in even with a system credential' do
      org = create(:organisation, ai_enabled: false, ai_provider: 'openai')
      create(:ai_credential, :active, provider: 'openai')

      expect { Lalabase::Llm::Factory.for_feature(:customer_description, org) }
        .to raise_error(Lalabase::Llm::AiDisabledError)
    end

    it 'refuses the EMBEDDING route when the opt-in is missing' do
      org = create(:organisation, ai_enabled: false,
                                  embedding_provider: 'openai', embedding_access_token: 'sk-org-own-embed-1234567890')

      expect { Lalabase::Llm::Factory.for_feature(:semantic_search, org, space: :active) }
        .to raise_error(Lalabase::Llm::AiDisabledError)
    end

    it 'keeps the button and raises at the seam when the quota is exhausted (E4)' do
      org = create(:organisation, ai_enabled: true, ai_provider: 'openai',
                                  ai_quota_credits_override: 10, ai_quota_buffer_override: 5)
      credential = create(:ai_credential, :active, provider: 'openai', included_in_quota: true)
      plan = create(:ai_package, :with_tiers)
      plan.tier_for('fast').update!(chat_credential: credential)
      org.update!(ai_package: plan, ai_package_tier_key: 'fast')
      AiUsage.create!(organisation: org, provider: 'openai', ai_credential: credential,
                      credits_used: 20, used_at: Time.current)

      # Quota is NOT an availability reason: it is dynamic, it has its own UI, and
      # hiding the button would replace "button + quota banner" with a mystery.
      expect(org.ai_available_for?(:chat)).to be_available
      expect { Lalabase::Llm::Factory.for_feature(:chat, org) }
        .to raise_error(Lalabase::Llm::QuotaExceededError)
    end
  end

  # Plan §7.6 / the #368 lesson: a gate this convenient ends up in row partials, and
  # each resolution can read the credentials and any held space. What is
  # cached is the ANSWER, not the resolver —
  # Pundit memoised the policy INSTANCE and the N+1 survived a green guard spec.
  describe 'memoisation' do
    it 'resolves a feature once per instance' do
      org = state_byok
      allow(Lalabase::Llm::FeatureRegistry).to receive(:resolve).and_call_original

      3.times { org.ai_available_for?(:chat) }

      expect(Lalabase::Llm::FeatureRegistry).to have_received(:resolve).with(:chat, org).once
    end

    it 'memoises per feature, not one answer for all' do
      org = state_byok

      expect(org.ai_available_for?(:chat)).to be_available
      expect(org.ai_available_for?(:customer_description)).to be_available
      expect(org.ai_available_for?(:chat).lane).to be_nil
    end

    it 'lives exactly as long as the object — a reloaded record answers freshly' do
      org = state_byok
      expect(org.ai_available_for?(:chat)).to be_available

      Organisation.where(id: org.id).update_all(ai_enabled: false)

      expect(org.ai_available_for?(:chat)).to be_available
      expect(org.reload.ai_available_for?(:chat).reason).to eq(:ai_disabled)
      expect(Organisation.find(org.id).ai_available_for?(:chat)).not_to be_available
    end
  end

  # The predicate the registry could not be built without (§2.3). Its chat twin is
  # untouched by R1; these examples pin what makes the embedding one DIFFERENT.
  describe '#has_valid_embedding_configuration?' do
    let(:org) { create(:organisation, ai_enabled: true) }

    it 'reads the embedding columns, not the chat ones' do
      org.update!(preferred_chat_model: 'gpt-test', ai_access_token: 'sk-org-own-1234567890abcdef')

      expect(org.has_valid_ai_configuration?('openai')).to be(true)
      expect(org.has_valid_embedding_configuration?('openai')).to be(false)
    end

    it 'treats BYOK as terminal — no silent fallback to a system credential' do
      create(:ai_credential, :active)
      org.update!(embedding_provider: 'openai', embedding_access_token: 'broken-token')

      expect(org.has_valid_embedding_configuration?('openai')).to be(false)
    end

    it 'requires an embedding purpose on the chosen credential' do
      access = create(:ai_credential, :embedding_only, region: 'eu')
      org.update!(ai_package: create(:ai_package, embedding_credential: access))
      access.update_columns(purpose: 'chat')
      expect(org.reload.has_valid_embedding_configuration?('openai')).to be(false)

      access.update_columns(purpose: 'embedding')
      expect(org.reload.has_valid_embedding_configuration?('openai')).to be(true)
    end

    it 'rejects a provider that cannot do embeddings at all' do
      create(:ai_credential, :active, :anthropic)
      org.update_columns(embedding_provider: 'anthropic')
      expect(org.has_valid_embedding_configuration?('anthropic')).to be(false)
    end

    it 'rejects own Vertex keys without the required project and location' do
      org.update_columns(embedding_provider: 'google', embedding_access_token: 'AIzaSyDummyKeyLongEnough12345')
      expect(org.has_valid_embedding_configuration?('google')).to be(false)

      # The organisation has no separate project and location settings.
      # A service account on its own cannot identify the destination.
      org.update!(embedding_access_token: { type: 'service_account', project_id: 'lala-eu',
                                            private_key: 'x', client_email: 'v@lala.iam' }.to_json)
      expect(org.has_valid_embedding_configuration?('google')).to be(false)
      expect { Lalabase::Llm::Factory.for_embeddings(org, space: :configured) }
        .to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    end

    it 'answers without looking up an operator default, even when its cache is unavailable' do
      allow(AiCredential).to receive(:active_for_provider).and_raise(StandardError, 'cache down')
      org.update!(embedding_provider: 'openai')

      expect(org.has_valid_embedding_configuration?('openai')).to be(false)
      expect(AiCredential).not_to have_received(:active_for_provider)
    end
  end
end

# The Definition of Done of E7 (doc/ki_pakete_plan.md): the packages slice was
# sequenced BEHIND the registry so that P2 would not have to teach the registry
# anything. This file is where that claim is measured — the registry has to answer
# for a curated org WITHOUT knowing packages exist.
#
# The mechanism is one sentence: the registry states its requirements against what
# the FACTORY resolves for an org (feature_registry.rb header, plan E7), and P2
# changed only the innards of that resolution.
RSpec.describe 'AI feature availability follows the package (KI-Pakete P2, E7)', :ci_guard do
  before { Rails.cache.clear }

  after { ActsAsTenant.current_tenant = nil }

  # The Vertex-standard org of the plan's example: everything about its own
  # columns says google, and nothing about them says openai_compatible.
  let(:organisation) do
    org = create(:organisation, ai_enabled: true, ai_provider: 'google', embedding_provider: 'google')
    ActsAsTenant.current_tenant = org
    org
  end

  let(:eu_chat) do
    create(:ai_credential, :openai_compatible, :eu_company, name: 'Mistral FR chat',
                                                            access_token: 'mistral-chat-token-123456')
  end

  let(:eu_embedding) do
    create(:ai_credential, :openai_compatible, :embedding_only, :eu_company,
           name: 'Mistral FR embed', access_token: 'mistral-embed-token-123')
  end

  def eu_package
    package = create(:ai_package, embedding_credential: eu_embedding, embedding_model: 'mistral-embed',
                                  embedding_dims: 1024)
    AiPackageTier::KEYS.each_with_index do |key, index|
      package.tiers.create!(key: key, label: AiPackageTier.default_label(key),
                            position: index, chat_credential: eu_chat)
    end
    package.update!(active: true)
    package
  end

  # THE DoD. No credential exists for the org's own provider, so an answer of
  # "available" can only have come through the package.
  it 'offers a chat feature through the package credential alone' do
    allow(AiCredential).to receive(:active_for_provider).and_return(nil)
    organisation.update!(ai_package: eu_package, ai_package_tier_key: 'fast')

    availability = organisation.ai_available_for?(:chat)

    expect(availability).to be_available
    expect(Lalabase::Llm::Factory.for_feature(:chat, organisation).provider_name).to eq('openai_compatible')
  end

  it 'offers an embedding feature through the package credential alone' do
    allow(AiCredential).to receive(:active_for_provider).and_return(nil)
    organisation.update!(ai_package: eu_package)

    expect(organisation.ai_available_for?(:semantic_search)).to be_available
  end

  # The other direction, so "available" is not simply this block's constant:
  # a package whose credential stops working turns the SAME feature off.
  it 'withdraws the feature when the package credential is disabled' do
    allow(AiCredential).to receive(:active_for_provider).and_return(nil)
    package = eu_package
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
    eu_chat.update_columns(enabled: false)

    expect(Organisation.find(organisation.id).ai_available_for?(:chat)).not_to be_available
  end

  # An openai_compatible credential without an endpoint is a hard runtime raise in
  # the provider, and the gate has to predict it — otherwise the surface offers a
  # search that 500s. The model half of that pair cannot go missing on a package
  # (embedding_model is presence-validated for curated), so the endpoint is the
  # only thing left to check.
  it 'withdraws the embedding feature when the package endpoint is missing' do
    allow(AiCredential).to receive(:active_for_provider).and_return(nil)
    package = eu_package
    organisation.update!(ai_package: package)
    eu_embedding.update_columns(api_base: nil, additional_config: nil)

    expect(Organisation.find(organisation.id).ai_available_for?(:semantic_search)).not_to be_available
  end

  it 'offers customer descriptions on the package despite different legacy columns' do
    allow(AiCredential).to receive(:active_for_provider).and_return(nil)
    organisation.update!(ai_package: eu_package, ai_package_tier_key: 'fast')

    expect(organisation.ai_available_for?(:customer_description)).to be_available
    expect(Lalabase::Llm::Factory.for_feature(:customer_description, organisation).billing_credential).to eq(eu_chat)
  end

  # The PURPOSE half of "gate and routing judge the same call the same way", on
  # the package path. Factory#curated_embedding_resolution raises on a chat-only
  # credential (pinned in factory_spec); without the twin here the surface would
  # offer a search that raises at the seam — the exact asymmetry P2 removed on the
  # custom path, re-introduced on the curated one.
  #
  # update_columns because the package's own validation refuses a chat-only
  # embedding slot: this state only arises the way it does in production, by the
  # purpose changing under a live package.
  it 'withdraws the embedding feature when the package credential stops allowing embeddings' do
    allow(AiCredential).to receive(:active_for_provider).and_return(nil)
    organisation.update!(ai_package: eu_package)
    eu_embedding.update_columns(purpose: 'chat', embedding_cost_per_1m_cents: nil)

    expect(Organisation.find(organisation.id).ai_available_for?(:semantic_search)).not_to be_available
  end

  # The neutrality claim of E1-C, measured rather than reasoned: `ai_package_id
  # IS NULL` must resolve exactly like `kind: custom`, which means the mere
  # EXISTENCE of published packages may not reach an org that picked none.
  #
  # Worth its own example because the plausible next feature — "a default package
  # every new org starts on" — is one `AiPackage.published.first` away from
  # turning every Bestands-Org's routing into someone else's decision, and
  # nothing else in the suite would notice.
  it 'leaves an organisation without a package untouched by the catalogue' do
    package = eu_package
    organisation.update!(ai_package: nil, ai_provider: 'google', embedding_provider: 'google')

    expect(package).to be_persisted
    expect(Lalabase::Llm::Factory.chat_provider_name(organisation)).to be_nil
    expect(Lalabase::Llm::Factory.embedding_provider_name(organisation)).to eq('google')
    expect(Lalabase::Llm::Factory.curated_chat_tier(organisation)).to be_nil
    expect(Lalabase::Llm::Factory.curated_embedding_credential(organisation)).to be_nil
  end

  # KI-Pakete P3: the rung is part of "which credential", so it has to travel
  # with the GATE question as well as with the routing one.
  #
  # Without this the flag would introduce a new instance of exactly the drift the
  # registry was built to end (plan §1.2, three incidents in one week), one
  # package version later: the gate would judge the rung the org picked while the
  # request ran on the cheapest one. Both halves are asserted in every example —
  # a gate that agrees with itself proves nothing.
  describe 'the utility rung is gated as it is routed (P3)' do
    let(:eu_chat_thorough) do
      create(:ai_credential, :openai_compatible, :eu_company, name: 'Mistral FR large',
                                                              default_model: 'mistral-large-latest',
                                                              access_token: 'mistral-large-token-1234')
    end

    # eu_package puts eu_chat on BOTH rungs; the thorough one moves to its own
    # credential so the two rungs can fail independently.
    let(:two_rung_package) do
      package = eu_package
      package.tiers.find_by(key: 'thorough').update!(chat_credential: eu_chat_thorough)
      package.tiers.reload
      package
    end

    before do
      allow(AiCredential).to receive(:active_for_provider).and_return(nil)
      organisation.update!(ai_package: two_rung_package, ai_package_tier_key: 'thorough')
    end

    it 'withdraws a utility feature when the FAST rung breaks, and keeps the org rung' do
      eu_chat.update_columns(enabled: false)
      org = Organisation.find(organisation.id)

      expect(org.ai_available_for?(:ticket_summary)).not_to be_available
      expect(org.ai_available_for?(:chat)).to be_available
      # …and the routing draws the same line.
      expect { Lalabase::Llm::Factory.for_feature(:ticket_summary, org) }
        .to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
      expect(Lalabase::Llm::Factory.for_feature(:chat, org).api_key).to eq('mistral-large-token-1234')
    end

    it 'keeps a utility feature when the ORG rung breaks — it does not run on it' do
      eu_chat_thorough.update_columns(enabled: false)
      org = Organisation.find(organisation.id)

      expect(org.ai_available_for?(:ticket_summary)).to be_available
      expect(org.ai_available_for?(:chat)).not_to be_available
      expect(Lalabase::Llm::Factory.for_feature(:ticket_summary, org).api_key)
        .to eq('mistral-chat-token-123456')
      expect { Lalabase::Llm::Factory.for_feature(:chat, org) }
        .to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    end
  end

  # The structural half of E7: the behaviour above must not have been bought with
  # a package branch inside the registry. A guard rather than a comment, because
  # "we did not have to touch it" is exactly the kind of claim that quietly stops
  # being true on the next slice.
  it 'needs no package knowledge in the registry itself' do
    source = File.read(Rails.root.join('app/services/lalabase/llm/feature_registry.rb'))

    expect(source).not_to match(/ai_package|AiPackage|curated/i)
  end
end
