# frozen_string_literal: true

require 'rails_helper'

# What this file protects
# -----------------------
# Embeddings::EnsureSpace had no spec (review finding T4, 2026-08-01), including its two
# load-bearing properties:
#
#   1. Token rotation to the SAME triple REFRESHES the row instead of creating a second
#      space. Without that, every credential change would fork a new vector space and
#      the corpus would scatter across spaces nobody built.
#   2. The triple comes from the RESOLVED configuration, not the raw org columns — only
#      the resolved form carries the normalisation the write paths stamp (provider
#      routing key, effective model, clamped dimension). A row keyed on raw columns
#      would name a space no sidecar row ever lands in.
RSpec.describe Embeddings::EnsureSpace do
  let(:organisation) { create(:organisation) }

  let!(:system_credential) do
    create(:ai_credential, :active, :embedding_only, :eu_company, region: 'eu', provider: 'openai', access_token: 'sk-system')
  end

  def choose_package
    package = create(:ai_package, :with_tiers, active: true, embedding_credential: system_credential,
                                               embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
  end

  before { ActsAsTenant.current_tenant = organisation }

  after { ActsAsTenant.current_tenant = nil }

  it 'creates the row for the org configured triple' do
    choose_package
    space = described_class.call(organisation: organisation)

    expect(space.triple).to eq(
      Lalabase::Llm::Factory.embedding_space_for(organisation, space: :configured)
    )
  end

  it 'is idempotent — a second call returns the same row' do
    choose_package
    first = described_class.call(organisation: organisation)

    expect { described_class.call(organisation: organisation) }
      .not_to(change { EmbeddingSpace.where(organisation_id: organisation.id).count })
    expect(described_class.call(organisation: organisation).id).to eq(first.id)
  end

  # A snapshot names a credential or holds a key: nothing is written while AI is
  # off, and the watcher's staged call writes only for a switch that is pending.
  it 'writes no snapshot while AI is off' do
    choose_package
    organisation.update!(ai_enabled: false)

    expect { described_class.call(organisation: organisation) }.to raise_error(Lalabase::Llm::AiDisabledError)
    expect(EmbeddingSpace.where(organisation_id: organisation.id)).to be_empty
  end

  it 'writes nothing for a staged call without a pending switch' do
    choose_package

    expect(described_class.call(organisation: organisation, staged: true)).to be_nil
    expect(EmbeddingSpace.where(organisation_id: organisation.id)).to be_empty
  end

  describe 'credential snapshot' do
    it 'stores the org BYOK credentials' do
      organisation.update!(embedding_provider: 'openai_compatible', embedding_model: 'bge-1536',
                           embedding_api_base: 'https://one.example.test/v1',
                           embedding_access_token: 'sk-one')

      space = described_class.call(organisation: organisation)

      expect(space).to have_attributes(api_base: 'https://one.example.test/v1', access_token: 'sk-one')
    end

    # A BYOK row carries its own secret, so there is no system credential to address —
    # pinning one here would attribute the org's own spend to our credential.
    it 'leaves the credential pin NULL on the BYOK path' do
      organisation.update!(embedding_provider: 'openai_compatible', embedding_model: 'bge-1536',
                           embedding_api_base: 'https://one.example.test/v1',
                           embedding_access_token: 'sk-one')

      space = described_class.call(organisation: organisation)

      expect(space.ai_credential_id).to be_nil
    end

    # Rotation, not a new space: the triple is unchanged, so the vectors stay valid.
    # A second row here would silently split the corpus.
    it 'REFRESHES the row on token rotation to the same triple' do
      organisation.update!(embedding_provider: 'openai_compatible', embedding_model: 'bge-1536',
                           embedding_api_base: 'https://one.example.test/v1',
                           embedding_access_token: 'sk-old')
      first = described_class.call(organisation: organisation)

      organisation.update!(embedding_access_token: 'sk-rotated')
      second = described_class.call(organisation: organisation)

      expect(second.id).to eq(first.id)
      expect(second.access_token).to eq('sk-rotated')
      expect(EmbeddingSpace.where(organisation_id: organisation.id).count).to eq(1)
    end

    # A DIFFERENT triple is a different space — that is the whole point of the key.
    it 'creates a SECOND row when the triple itself changes' do
      choose_package
      described_class.call(organisation: organisation)

      organisation.update!(ai_package: nil, ai_package_tier_key: nil, embedding_provider: 'openai_compatible', embedding_model: 'bge-1536',
                           embedding_api_base: 'https://two.example.test/v1',
                           embedding_access_token: 'sk-two')
      described_class.call(organisation: organisation)

      expect(EmbeddingSpace.where(organisation_id: organisation.id).count).to eq(2)
    end

    it 'keeps the snapshot unchanged when BYOK is removed, even with a provider default' do
      create(:ai_credential, :active, :embedding_only, :openai_compatible, default_model: 'bge-1536')
      organisation.update!(embedding_provider: 'openai_compatible', embedding_model: 'bge-1536',
                           embedding_api_base: 'https://one.example.test/v1',
                           embedding_access_token: 'sk-one')
      first = described_class.call(organisation: organisation)

      organisation.update!(embedding_access_token: nil)
      before = first.attributes
      expect { described_class.call(organisation:) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
      expect(first.reload.attributes).to eq(before)
    end

    it 'stores no copy of the system credential on the system path' do
      choose_package
      space = described_class.call(organisation: organisation)

      expect([space.access_token, space.api_base, space.organization_id]).to all(be_nil)
    end

    # The pin is the exception to "no copy": an id is not a secret and does not freeze
    # the rotating token — it freezes WHICH credential this space belongs to, so a
    # second system credential of the same provider cannot take the row over (P0).
    it 'pins the resolved system credential by id on the system path' do
      choose_package
      space = described_class.call(organisation: organisation)

      expect(space.ai_credential_id).to eq(system_credential.id)
    end

    it 'keeps an existing pin when another credential has become the provider default' do
      choose_package
      first = described_class.call(organisation: organisation)
      successor = create(:ai_credential, :embedding_only, provider: 'openai',
                                                          access_token: 'sk-successor',
                                                          default_model: system_credential.default_model)
      AiCredential.activate!(successor.id)

      space = described_class.call(organisation: organisation)

      expect(space.id).to eq(first.id)
      expect(space.ai_credential_id).to eq(system_credential.id)
      expect(AiCredential.active_for_provider('openai')).to eq(successor)
    end

    it 'does not look up the provider default when refreshing the package binding' do
      choose_package
      first = described_class.call(organisation:)
      expect(AiCredential).not_to receive(:active_for_provider)
      expect(described_class.call(organisation:)).to eq(first)
    end

    it 'does not hand a package space to an own credential with the same triple' do
      choose_package
      first = described_class.call(organisation:)
      organisation.update!(ai_package: nil, ai_package_tier_key: nil, embedding_provider: 'openai',
                           embedding_access_token: 'sk-test-embedding-key-1234567')
      expect { described_class.call(organisation:) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
      expect(first.reload.ai_credential_id).to eq(system_credential.id)
      expect(first.access_token).to be_nil
    end
  end

  it 'scopes the row to the organisation it was called for' do
    other = create(:organisation, name: 'Other', subdomain: 'other-ensure', embedding_provider: 'openai',
                                  embedding_access_token: 'sk-test-embedding-key-1234567')

    space = ActsAsTenant.with_tenant(other) { described_class.call(organisation: other) }

    expect(space.organisation_id).to eq(other.id)
  end
end
