# frozen_string_literal: true

require 'rails_helper'

# What this file protects (embedding v2 PR 6a)
# --------------------------------------------
# The `space:` seam in Lalabase::Llm::Factory, i.e. the separation of CONFIGURATION
# (where new embeddings go) from SERVING (which space answers queries):
#
#   * :configured / :active resolve DIFFERENT spaces during a staged switch,
#   * `space:` is mandatory — the loud failure that replaces two silent ones,
#   * a BYOK snapshot needs current consent to serve queries. An explicitly
#     authorised rollback may use its own old credentials,
#   * the pointer read does not depend on the ambient tenant (require_tenant = true
#     would otherwise turn a foreign tenant into a silent fallback to the config).
RSpec.describe Lalabase::Llm::Factory do
  let(:organisation) { create(:organisation) }

  before { ActsAsTenant.current_tenant = organisation }
  after  { ActsAsTenant.current_tenant = nil }

  def package_for(credential, model: 'text-embedding-3-small', dims: 1536)
    create(:ai_package, jurisdiction: 'self_hosted', embedding_credential: credential,
                        embedding_model: model, embedding_dims: dims)
  end

  def stage(target)
    parameters = described_class.embedding_transition_parameters(organisation, package: target)
    organisation.update!(ai_package: target)
    Activity.create!(organisation: organisation, trackable: organisation, actor: create(:user),
                     action: AiProtocolActions::PACKAGE_SELECTED, skip_notifications: true,
                     parameters: parameters.merge('embedding_lane_moved' => true, 'to_package_id' => target.id))
  end

  describe 'space: is mandatory' do
    it 'raises without the kwarg rather than guessing a space' do
      expect { described_class.for_embeddings(organisation) }.to raise_error(ArgumentError)
      expect { described_class.embedding_space_for(organisation) }.to raise_error(ArgumentError)
    end

    it 'raises on an unknown space name' do
      expect { described_class.embedding_space_for(organisation, space: :whatever) }
        .to raise_error(ArgumentError, /Unknown embedding space/)
    end
  end

  describe 'configured vs. active during a staged switch' do
    let!(:credential) do
      create(:ai_credential, :active, :embedding_only, provider: 'openai', access_token: 'sk-system')
    end
    let!(:old_space) do
      create(:embedding_space, organisation: organisation, embedding_provider: 'openai',
                               embedding_model: 'text-embedding-3-small', embedding_dims: 1536, ai_credential_id: credential.id)
    end

    before do
      organisation.update!(active_embedding_space_id: old_space.id, ai_package: package_for(credential))
      stage(package_for(create(:ai_credential, :openai_compatible, :embedding_only), model: 'new-model', dims: 1024))
    end

    it 'serves the OLD space while the configuration already names the new one' do
      expect(described_class.embedding_space_for(organisation, space: :active))
        .to eq(embedding_provider: 'openai', embedding_model: 'text-embedding-3-small',
               embedding_dims: 1536)
      expect(described_class.embedding_space_for(organisation, space: :configured))
        .to include(embedding_dims: 1024)
    end

    it 'builds an :active provider whose expected dimension is the SPACE dimension' do
      provider = described_class.for_embeddings(organisation, space: :active)

      expect(provider.expected_embedding_dims).to eq(1536)
    end

    it 'builds a :configured provider whose expected dimension is the CONFIGURED one' do
      provider = described_class.for_embeddings(organisation, space: :configured)

      expect(provider.expected_embedding_dims).to eq(1024)
    end

    # Without a pointer there is nothing to follow: :active falls back to the effective
    # configuration (series plan §5.3) — the fresh-org case.
    it 'falls back to the configured space when no pointer is set' do
      organisation.update!(active_embedding_space_id: nil)

      expect(described_class.embedding_space_for(organisation, space: :active))
        .to eq(described_class.embedding_space_for(organisation, space: :configured))
    end

    # The gate-freedom pinned since PR 4b must survive the repoint: this read feeds a
    # LOCAL sidecar query, so it must keep working while the quota is exhausted.
    it 'still resolves the active space when the quota gate would raise' do
      allow(Lalabase::Llm::Gate).to receive(:ensure_within_quota!)
        .and_raise(Lalabase::Llm::QuotaExceededError, 'exhausted')

      expect(described_class.embedding_space_for(organisation, space: :active))
        .to include(embedding_model: 'text-embedding-3-small')
    end

    it 'still resolves the active space for an org with AI switched off' do
      organisation.update!(ai_enabled: false)

      expect { described_class.embedding_space_for(organisation, space: :active) }.not_to raise_error
    end
  end

  # [B2] The headline case: a BYOK org switches endpoints. Its embedding_* columns are
  # single-valued, so after the switch they no longer describe the space that is still
  # serving — and a roll-back would need credentials nobody has any more. The snapshot
  # is what keeps both possible.
  describe 'BYOK credential snapshot (B2)' do
    let!(:old_space) do
      create(:embedding_space, :byok, organisation: organisation, embedding_model: 'bge-1536',
                                      api_base: 'https://old.example.test/v1',
                                      access_token: 'sk-OLD-endpoint')
    end

    before do
      organisation.update!(active_embedding_space_id: old_space.id,
                           # The columns now describe the NEW endpoint — the old values are GONE.
                           embedding_provider: 'openai_compatible',
                           embedding_model: 'new-model',
                           embedding_api_base: 'https://new.example.test/v1',
                           embedding_access_token: 'sk-NEW-endpoint')
    end

    it 'refuses a superseded snapshot for search, while an explicit rollback uses the old access' do
      expect { described_class.for_embeddings(organisation, space: :active) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
      provider = described_class.for_embedding_space(old_space, organisation, rollback: true)
      expect(provider.api_key).to eq('sk-OLD-endpoint')
      expect(provider.api_base).to eq('https://old.example.test/v1')
    end

    # A rotated key on the same endpoint reaches the same vectors. The snapshot
    # takes the new key only when EnsureSpace runs next; the reader must not wait.
    it 'serves the active space with a rotated own key on the same endpoint' do
      organisation.update!(embedding_api_base: old_space.api_base, embedding_model: old_space.embedding_model,
                           embedding_access_token: 'sk-ROTATED-endpoint')

      provider = described_class.for_embeddings(organisation, space: :active)

      expect(provider.api_key).to eq('sk-ROTATED-endpoint')
      expect(provider.api_base).to eq('https://old.example.test/v1')
      expect(described_class.embedding_switch_pending?(organisation)).to be(false)
    end

    it 'builds the configured space with the NEW credentials (the two do not bleed)' do
      provider = described_class.for_embeddings(organisation, space: :configured)

      expect(provider.api_key).to eq('sk-NEW-endpoint')
      expect(provider.api_base).to eq('https://new.example.test/v1')
    end

    # The roll-back path: a space that is NEITHER active nor configured must still be
    # reachable through its own snapshot — this is what a delta reindex of an old space
    # runs on.
    # [R4, review 2026-08-01] Cross-tenant guard. Unreachable through today's only
    # caller (the rollback task filters by organisation_id), but this method becomes
    # reachable from the 6b admin UI, and a BYOK credential crossing a tenant boundary
    # must fail loudly rather than rely on a caller's diligence.
    it 'refuses a space belonging to another organisation' do
      other = create(:organisation, name: 'Foreign', subdomain: 'foreign-space')
      foreign = ActsAsTenant.with_tenant(other) do
        create(:embedding_space, :byok, organisation: other, access_token: 'sk-FOREIGN')
      end

      expect { described_class.for_embedding_space(foreign, organisation) }
        .to raise_error(Lalabase::Llm::Provider::Error, /does not belong to organisation/)
    end

    it 'requires an explicit rollback to use another held snapshot' do
      other = create(:embedding_space, :byok, organisation: organisation, embedding_model: 'third',
                                              api_base: 'https://third.example.test/v1',
                                              access_token: 'sk-THIRD')

      expect { described_class.for_embedding_space(other, organisation) }
        .to raise_error(described_class::MissingCredentialError)
      provider = described_class.for_embedding_space(other, organisation, rollback: true)

      expect(provider.api_key).to eq('sk-THIRD')
      expect(provider.api_base).to eq('https://third.example.test/v1')
    end

    # NULL credentials mean "resolve the system credential", NOT "no credentials" —
    # copying the system token into the row would freeze a rotating secret.
    it 'refuses an unbound snapshot even for rollback with a system default present' do
      create(:ai_credential, :active, :embedding_only, provider: 'openai', access_token: 'sk-system')
      system_space = create(:embedding_space, organisation: organisation)
      expect { described_class.for_embedding_space(system_space, organisation, rollback: true) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
      expect(system_space.reload.ai_credential_id).to be_nil
    end

    it 'only attributes a system snapshot with its exact credential (P0 attribution)' do
      credential = create(:ai_credential, :active, :embedding_only, provider: 'openai', access_token: 'sk-system')
      system_space = create(:embedding_space, organisation: organisation)
      expect { described_class.for_embedding_space(system_space, organisation, rollback: true) }
        .to raise_error(described_class::MissingCredentialError)
      system_space.update!(ai_credential_id: credential.id)
      provider = described_class.for_embedding_space(system_space, organisation, rollback: true)
      expect(provider.billing_credential).to eq(credential)
    end

    it 'gates by the served space credential, not the configured columns' do
      exhausted_org = organisation
      exhausted_org.update!(ai_quota_credits_override: 10, ai_quota_buffer_override: 5,
                            embedding_access_token: old_space.access_token, embedding_api_base: old_space.api_base,
                            embedding_model: old_space.embedding_model)
      system_credential = create(:ai_credential, :active, provider: 'openai_compatible',
                                                          api_base: 'https://new.example.test/v1',
                                                          default_model: 'new-model', included_in_quota: true)
      stage(package_for(system_credential, model: 'new-model'))
      AiUsage.create!(organisation: exhausted_org, provider: 'openai_compatible',
                      ai_credential: system_credential, credits_used: 50, used_at: Time.current)

      active_provider = described_class.for_embeddings(exhausted_org, space: :active)
      expect(active_provider.billing_credential).to be_nil # BYOK snapshot row

      expect { described_class.for_embeddings(exhausted_org, space: :configured) }
        .to raise_error(Lalabase::Llm::QuotaExceededError)
    end
  end

  # [P0, doc/ki_pakete_plan.md §7b.2] A space on the SYSTEM path stores no token, so it
  # has to say which system credential serves it. By provider NAME that answer is
  # ambiguous the moment two openai_compatible credentials stand side by side — the
  # normal case for the EU packages (Mistral FR next to IONOS DE): the space built for
  # one of them would be served the OTHER one's key, sent to the right snapshot endpoint
  # with the wrong token, and billed to the wrong credential on top. embedding_spaces.
  # ai_credential_id addresses ONE credential; NULL keeps the legacy name resolution.
  describe 'credential-pinned space resolution (P0)' do
    # Only ONE credential per provider may be active (unique partial index), and the
    # active one is what name resolution finds. So the PIN target is the inactive one:
    # that is precisely the constellation where the two answers differ, and where the
    # name-based lookup used to hand out the wrong key.
    let!(:pinned_credential) do
      create(:ai_credential, :embedding_only, provider: 'openai_compatible', name: 'Pinned (IONOS DE)',
                                              access_token: 'sk-PINNED', default_model: 'bge-1536',
                                              additional_config: { 'uri_base' => 'https://pinned.example.test/v1' })
    end
    let!(:provider_default) do
      create(:ai_credential, :active, :embedding_only, provider: 'openai_compatible',
                                                       name: 'Provider default (Mistral FR)',
                                                       access_token: 'sk-DEFAULT', default_model: 'bge-1536',
                                                       additional_config: { 'uri_base' => 'https://default.example.test/v1' })
    end
    let!(:space) do
      create(:embedding_space, organisation: organisation, embedding_provider: 'openai_compatible',
                               embedding_model: 'bge-1536', embedding_dims: 1536,
                               ai_credential_id: pinned_credential.id)
    end

    before do
      organisation.update!(active_embedding_space: space, ai_package: package_for(pinned_credential, model: 'bge-1536'))
    end

    it 'serves the PINNED credential, not the provider default' do
      provider = described_class.for_embedding_space(space, organisation)

      expect(provider.api_key).to eq('sk-PINNED')
    end

    # The gate and the usage attribution judge whatever rides on billing_credential —
    # a pin that only reached the api_key would still bill the wrong credential.
    it 'attributes the call to the pinned credential' do
      provider = described_class.for_embedding_space(space, organisation)

      expect(provider.billing_credential).to eq(pinned_credential)
    end

    # Loud, not silent: falling back to the provider default here would restore exactly
    # the swap this column exists to prevent, only now against an operator's explicit
    # assignment.
    it 'raises rather than falling back when the pinned credential is disabled' do
      pinned_credential.update_column(:enabled, false) # simulate withdrawal below the package guard
      expect { described_class.for_embedding_space(space, organisation) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:no_credential) }
    end

    def delete_pin
      # Keep a valid, independent writer. The pin must be the only broken link.
      organisation.update!(ai_package: package_for(provider_default, model: 'other'))
      AiPackage.find_by!(embedding_credential: pinned_credential).destroy!
      pinned_credential.destroy!
    end

    it 'raises for a stale row whose credential was deleted underneath it' do
      delete_pin
      expect(space.ai_credential_id).to eq(pinned_credential.id)
      expect { described_class.for_embedding_space(space, organisation) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
    end

    it 'raises when the pin names a credential of a different provider' do
      foreign = create(:ai_credential, :embedding_only, provider: 'openai', name: 'Foreign (OpenAI)',
                                                        access_token: 'sk-FOREIGN')
      space.update_column(:ai_credential_id, foreign.id)
      expect { described_class.for_embedding_space(space, organisation) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:invalid_embedding_access) }
    end

    it 'never substitutes the provider default after ON DELETE SET NULL' do
      delete_pin
      expect(space.reload.ai_credential_id).to be_nil
      expect { described_class.for_embedding_space(space, organisation) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
      expect(space.reload.ai_credential_id).to be_nil
    end

    it 'refuses a historically unpinned row even with a matching package' do
      space.update_column(:ai_credential_id, nil)
      expect { described_class.for_embedding_space(space, organisation) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
      expect(space.reload.ai_credential_id).to be_nil
    end

    it 'follows the pin when the space is the org active one' do
      organisation.update!(active_embedding_space_id: space.id)

      expect(described_class.for_embeddings(organisation, space: :active).api_key).to eq('sk-PINNED')
    end

    describe '.embedding_credentials_for (what EnsureSpace snapshots)' do
      it 'pins the resolved system credential without copying its secret' do
        credentials = described_class.embedding_credentials_for(organisation)
        expect(credentials).to eq(api_base: nil, access_token: nil, organization_id: nil,
                                  ai_credential_id: pinned_credential.id)
      end

      it 'refuses to create an unbound snapshot when the selected credential is disabled' do
        pinned_credential.update_column(:enabled, false) # simulate withdrawal below the package guard
        expect { described_class.embedding_credentials_for(organisation.reload) }
          .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:no_credential) }
        expect(space.reload.ai_credential_id).to eq(pinned_credential.id)
      end
    end
  end

  describe 'pointer resolution is independent of the ambient tenant' do
    let!(:old_space) do
      create(:embedding_space, organisation: organisation, embedding_model: 'ada', embedding_dims: 1536)
    end
    let(:other_org) { create(:organisation, name: 'Other', subdomain: 'other-tenant') }

    before do
      create(:ai_credential, :active, :embedding_only, provider: 'openai', access_token: 'sk-system')
      organisation.update!(active_embedding_space_id: old_space.id, embedding_dims: 1024,
                           embedding_provider: 'openai', embedding_access_token: 'sk-embedding-1234567890')
    end

    it 'resolves the active space under a FOREIGN ambient tenant' do
      resolved = ActsAsTenant.with_tenant(other_org) do
        described_class.embedding_space_for(organisation, space: :active)
      end

      expect(resolved).to include(embedding_model: 'ada', embedding_dims: 1536)
    end

    it 'resolves the active space with NO ambient tenant at all' do
      resolved = ActsAsTenant.without_tenant do
        described_class.embedding_space_for(organisation, space: :active)
      end

      expect(resolved).to include(embedding_model: 'ada', embedding_dims: 1536)
    end

    # Cross-org safety of the explicit read: a pointer that names another org's row
    # must not resolve (UUID collision is impossible in practice, but the predicate is
    # what makes that a guarantee rather than an accident).
    it 'refuses a pointer naming another organisation space despite a usable writer' do
      foreign = ActsAsTenant.with_tenant(other_org) { create(:embedding_space, organisation: other_org) }
      organisation.update_column(:active_embedding_space_id, foreign.id)
      expect(described_class.embedding_space_for(organisation, space: :configured)).to include(embedding_dims: 1024)
      expect { described_class.embedding_space_for(organisation, space: :active) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
    end
  end

  # The conditions of an authorised switch, one example each: the org stands on the
  # target package, the pointer on the old system space, and the package choice
  # names both. A choice that names anything else authorises no reader.
  describe 'what an authorised switch has to name' do
    let!(:credential) do
      create(:ai_credential, :active, :embedding_only, provider: 'openai', access_token: 'sk-system')
    end
    let!(:old_space) do
      create(:embedding_space, organisation: organisation, embedding_provider: 'openai',
                               embedding_model: 'text-embedding-3-small', embedding_dims: 1536, ai_credential_id: credential.id)
    end

    before do
      organisation.update!(active_embedding_space_id: old_space.id, ai_package: package_for(credential))
      stage(package_for(create(:ai_credential, :openai_compatible, :embedding_only), model: 'new-model', dims: 1024))
    end

    def tamper_selection(changes)
      selection = Activity.where(organisation: organisation, action: AiProtocolActions::PACKAGE_SELECTED)
                          .reorder(created_at: :desc, id: :desc).first
      selection.update_column(:parameters, selection.parameters.merge(changes))
    end

    def expect_reason(reason, &)
      expect(&).to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(reason) }
    end

    it 'serves the recorded source while the switch is pending' do
      expect(described_class.for_embeddings(organisation, space: :active).expected_embedding_dims).to eq(1536)
      expect(described_class.embedding_switch_pending?(organisation)).to be(true)
    end

    it 'accepts a continued switch in place of a moved lane' do
      tamper_selection('embedding_lane_moved' => false, 'embedding_switch_continued' => true)

      expect(described_class.for_embeddings(organisation, space: :active).expected_embedding_dims).to eq(1536)
    end

    it 'refuses a choice recorded for another package' do
      tamper_selection('to_package_id' => SecureRandom.uuid)

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
      expect(described_class.embedding_switch_pending?(organisation)).to be(false)
    end

    it 'refuses a choice that moved no lane' do
      tamper_selection('embedding_lane_moved' => false)

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
      expect(described_class.embedding_switch_pending?(organisation)).to be(false)
    end

    it 'refuses a choice whose source is another space' do
      tamper_selection('embedding_source_space_id' => SecureRandom.uuid)

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
      expect(described_class.embedding_switch_pending?(organisation)).to be(false)
    end

    it 'refuses a choice whose source is another access' do
      tamper_selection('embedding_source_key' => Digest::SHA256.hexdigest('another access'))

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
    end

    it 'refuses an active space that was retired' do
      old_space.update_column(:retired_at, Time.current)

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
    end

    it 'refuses a system snapshot whose OpenAI organisation is not the credential one' do
      old_space.update_column(:organization_id, 'org-frozen-elsewhere')

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
    end

    it 'refuses another held space without an explicit rollback while the active read works' do
      other = create(:embedding_space, organisation: organisation, embedding_provider: 'openai',
                                       embedding_model: 'text-embedding-3-large', embedding_dims: 3072,
                                       ai_credential_id: credential.id)

      expect(described_class.for_embedding_space(old_space, organisation).expected_embedding_dims).to eq(1536)
      expect_reason(:conflict) { described_class.for_embedding_space(other, organisation) }
    end

    it 'refuses a rollback for an organisation without a search selection' do
      expect(described_class.for_embedding_space(old_space, organisation, rollback: true).expected_embedding_dims).to eq(1536)
      organisation.update!(ai_package: nil)

      expect { described_class.for_embedding_space(old_space, organisation, rollback: true) }
        .to raise_error(described_class::MissingCredentialError)
    end

    # The recorded keys name the destination as it was chosen, region and Vertex
    # target included: a credential moved elsewhere afterwards was not chosen.
    it 'refuses the switch once the target credential moved to another region' do
      organisation.ai_package.embedding_credential.update_columns(region: 'us')

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
      expect(described_class.embedding_switch_pending?(organisation)).to be(false)
    end

    it 'refuses the switch once the source credential moved to another region' do
      credential.update_columns(region: 'us')

      expect_reason(:conflict) { described_class.for_embeddings(organisation, space: :active) }
    end

    it 'stops a writer once the billing of its credential changed' do
      provider = described_class.for_embeddings(organisation, space: :configured)
      expect { provider.verify_embedding_access! }.not_to raise_error

      organisation.ai_package.embedding_credential.update_columns(included_in_quota: false)

      expect_reason(:access_changed) { provider.verify_embedding_access! }
    end

    it 'stops a writer once the organisation stands on another package with the same destination' do
      provider = described_class.for_embeddings(organisation, space: :configured)
      expect { provider.verify_embedding_access! }.not_to raise_error

      organisation.update!(ai_package: package_for(organisation.ai_package.embedding_credential, model: 'new-model', dims: 1024))

      expect_reason(:access_changed) { provider.verify_embedding_access! }
    end
  end

  # An own access keeps its snapshot readable through a switch to a package only
  # while the same own access stands; changing or removing it revokes the reader.
  describe 'an own access superseded by a package' do
    let!(:old_space) do
      create(:embedding_space, :byok, organisation: organisation, api_base: 'https://old.example.test/v1',
                                      access_token: 'sk-OLD-endpoint')
    end

    before do
      organisation.update!(active_embedding_space_id: old_space.id, embedding_provider: 'openai_compatible',
                           embedding_model: old_space.embedding_model, embedding_dims: old_space.embedding_dims,
                           embedding_api_base: old_space.api_base, embedding_access_token: 'sk-OLD-endpoint')
      stage(package_for(create(:ai_credential, :openai_compatible, :embedding_only), model: 'new-model', dims: 1024))
    end

    it 'keeps serving the own snapshot while the own access stands' do
      expect(described_class.for_embeddings(organisation, space: :active).api_key).to eq('sk-OLD-endpoint')
    end

    it 'revokes the old reader once the own key changes' do
      organisation.update!(embedding_access_token: 'sk-ROTATED-endpoint')

      expect { described_class.for_embeddings(organisation, space: :active) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:access_changed) }
    end

    it 'revokes the old reader once the own access is removed' do
      organisation.update!(embedding_access_token: nil)

      expect { described_class.for_embeddings(organisation, space: :active) }
        .to raise_error(described_class::MissingCredentialError)
    end

    it 'refuses a rollback onto a snapshot that also names a credential' do
      old_space.update_column(:ai_credential_id, create(:ai_credential, :openai_compatible, :embedding_only).id)

      expect { described_class.for_embedding_space(old_space, organisation, rollback: true) }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
    end
  end

  # The guard before every request compares the effective access, not only the
  # assignment: a rotated own key stops a writer built with the old one.
  describe 'the guard of an own-access writer' do
    before do
      organisation.update!(embedding_provider: 'openai_compatible', embedding_model: 'bge-1536', embedding_dims: 1536,
                           embedding_api_base: 'https://vectors.example.test/v1', embedding_access_token: 'sk-FIRST-key')
    end

    it 'stops once the own key rotated' do
      provider = described_class.for_embeddings(organisation, space: :configured)
      expect { provider.verify_embedding_access! }.not_to raise_error

      organisation.update!(embedding_access_token: 'sk-SECOND-key')

      expect { provider.verify_embedding_access! }
        .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:access_changed) }
    end
  end

  # The shape of an access, decided before any transport: a refused shape is
  # :invalid_embedding_access for the configured and every other read.
  describe 'the shape of an embedding access' do
    def own(provider: 'openai_compatible', api_base: 'https://vectors.example.com/v1', token: 'sk-own-endpoint-key-0001')
      organisation.update_columns(embedding_provider: provider, embedding_model: 'bge-1536', embedding_dims: 1536,
                                  embedding_api_base: api_base, embedding_access_token: token)
      described_class.embedding_failure(organisation)
    end

    def through_package(credential, model: 'text-embedding-3-small')
      organisation.update!(ai_package: package_for(credential, model: model))
      described_class.embedding_failure(organisation)
    end

    it 'accepts an own public https endpoint' do
      expect(own).to be_nil
    end

    { 'plain http' => 'http://vectors.example.com/v1',
      'credentials in the address' => 'https://user:secret@vectors.example.com/v1',
      'a query' => 'https://vectors.example.com/v1?api-version=1',
      'a fragment' => 'https://vectors.example.com/v1#embeddings',
      'a loopback literal' => 'https://127.0.0.1/v1' }.each do |label, api_base|
      it "refuses an own endpoint with #{label}" do
        expect(own(api_base: api_base)).to eq(:invalid_embedding_access)
      end
    end

    it 'accepts an operator endpoint over http inside the network, which only an operator can name' do
      credential = create(:ai_credential, :openai_compatible, :embedding_only)
      credential.update_columns(api_base: 'http://10.0.0.5:8080/v1')

      expect(through_package(credential)).to be_nil
    end

    it 'refuses query parameters on an operator endpoint as well' do
      credential = create(:ai_credential, :openai_compatible, :embedding_only)
      credential.update_columns(api_base: 'https://vectors.example.com/v1?key=1')

      expect(through_package(credential)).to eq(:invalid_embedding_access)
    end

    it 'refuses an own access with a dimension no index holds' do
      own
      organisation.update_columns(embedding_dims: 1000)

      expect(described_class.embedding_failure(organisation)).to eq(:invalid_embedding_access)
    end

    it 'refuses an own compatible access without a model' do
      own
      organisation.update_columns(embedding_model: nil)

      expect(described_class.embedding_failure(organisation)).to eq(:missing_embedding_model)
    end

    it 'refuses a package without a dimension' do
      credential = create(:ai_credential, :embedding_only, provider: 'openai')
      expect(through_package(credential)).to be_nil

      organisation.ai_package.update_columns(embedding_dims: nil)

      expect(described_class.embedding_failure(organisation.reload)).to eq(:invalid_embedding_access)
    end

    it 'refuses a package whose embedding credential was disabled' do
      credential = create(:ai_credential, :embedding_only, provider: 'openai')
      expect(through_package(credential)).to be_nil

      credential.update_columns(enabled: false)

      expect(described_class.embedding_failure(organisation.reload)).to eq(:no_credential)
    end

    describe 'an own OpenAI key' do
      def own_openai(token, api_base: nil)
        own(provider: 'openai', api_base: api_base, token: token)
      end

      it 'accepts a key of 21 characters and refuses one of 20' do
        expect(own_openai("sk-#{'a' * 18}")).to be_nil
        expect(own_openai("sk-#{'a' * 17}")).to eq(:invalid_embedding_access)
      end

      it 'accepts an organisation key and refuses an unknown prefix' do
        expect(own_openai("org-#{'a' * 20}")).to be_nil
        expect(own_openai("pk-#{'a' * 20}")).to eq(:invalid_embedding_access)
      end

      it 'refuses an own OpenAI key with an endpoint of its own' do
        expect(own_openai("sk-#{'a' * 20}", api_base: 'https://vectors.example.com/v1')).to eq(:invalid_embedding_access)
      end
    end

    describe 'a Vertex package' do
      let(:credential) { create(:ai_credential, :google, :embedding_only) }

      it 'accepts a regional location' do
        expect(through_package(credential, model: 'gemini-embedding-001')).to be_nil
      end

      %w[global europe-west3/models EUROPE-WEST3].each do |location|
        it "refuses the location #{location.inspect}" do
          credential.update_columns(additional_config: { 'project_id' => 'lala-eu', 'location' => location })

          expect(through_package(credential, model: 'gemini-embedding-001')).to eq(:invalid_embedding_access)
        end
      end

      it 'refuses a switch once the Vertex target of the chosen credential moved' do
        old = create(:ai_credential, :active, :embedding_only, provider: 'openai')
        old_space = create(:embedding_space, organisation: organisation, embedding_provider: 'openai',
                                             embedding_model: 'text-embedding-3-small', embedding_dims: 1536,
                                             ai_credential_id: old.id)
        organisation.update!(active_embedding_space_id: old_space.id, ai_package: package_for(old))
        stage(package_for(credential, model: 'gemini-embedding-001'))
        expect(described_class.embedding_switch_pending?(organisation)).to be(true)

        credential.update_columns(additional_config: { 'project_id' => 'another-project', 'location' => 'europe-west3' })

        expect(described_class.embedding_switch_pending?(organisation)).to be(false)
        expect { described_class.for_embeddings(organisation, space: :active) }
          .to raise_error(described_class::MissingCredentialError) { |error| expect(error.reason).to eq(:conflict) }
      end

      it 'refuses a service account without its private key' do
        credential.update_columns(access_token: { type: 'service_account', client_email: 'vertex@lala-eu.iam.gserviceaccount.com' }.to_json)

        expect(through_package(credential, model: 'gemini-embedding-001')).to eq(:invalid_embedding_access)
      end
    end
  end
end
