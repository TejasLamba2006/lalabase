# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Embeddings::DefaultModelMigrator do
  # Stub the reindexer so no example reaches the real Factory/OpenAI. It returns an
  # empty per-model hash; we assert on WHO gets reindexed, not on vector output.
  #
  # Stubbed on the CLASS-LEVEL .call — the entry point since the PR-6a service-convention
  # migration. Stubbing .new instead would keep passing if this caller fell back to
  # `.new(...).call`, so the convention could rot away here unnoticed (review A-5).
  let(:reindexer) { Embeddings::OrganisationReindexer }

  before { allow(Embeddings::OrganisationReindexer).to receive(:call).and_return({}) }

  def run(reindex: true)
    described_class.new(reindex: reindex, logger: Logger.new(nil)).call
  end

  describe '#call — selection' do
    it 'skips an organisation with no chosen provider or model' do
      create(:organisation, subdomain: 'sysdefault',
                            embedding_provider: nil, embedding_model: nil)

      summary = run

      expect(summary.results).to be_empty
      expect(summary.skipped).to eq(1)
      expect(reindexer).not_to have_received(:call)
    end

    it 'leaves a BYOK org (own embedding_access_token) untouched' do
      byok = create(:organisation, subdomain: 'byok', embedding_provider: 'openai',
                                   embedding_access_token: 'sk-byok-secret')

      summary = run

      expect(summary.results).to be_empty
      expect(summary.skipped).to eq(1)
      expect(reindexer).not_to have_received(:call)
      expect(byok.reload.embedding_access_token).to eq('sk-byok-secret')
    end

    it 'leaves an org on a different provider (openai_compatible) untouched' do
      create(:organisation, subdomain: 'compat', embedding_provider: 'openai_compatible')

      summary = run

      expect(summary.results).to be_empty
      expect(summary.skipped).to eq(1)
      expect(reindexer).not_to have_received(:call)
    end

    it 'leaves an org pinned to a non-legacy model untouched' do
      create(:organisation, subdomain: 'pinned',
                            embedding_provider: 'openai', embedding_model: 'text-embedding-3-large')

      summary = run

      expect(summary.results).to be_empty
      expect(summary.skipped).to eq(1)
      expect(reindexer).not_to have_received(:call)
    end

    it 'also skips a provider-only choice among other organisations' do
      create(:organisation, subdomain: 'mixed-sys', embedding_provider: 'openai')
      create(:organisation, subdomain: 'mixed-byok', embedding_provider: 'openai',
                            embedding_access_token: 'sk-x')
      create(:organisation, subdomain: 'mixed-compat', embedding_provider: 'openai_compatible')

      summary = run

      expect(summary.migrated).to be_zero
      expect(summary.skipped).to eq(3)
      expect(summary.results).to be_empty
    end
  end

  it 'preserves a materialised legacy model even when reindex is disabled' do
    org = create(:organisation, embedding_provider: 'openai', embedding_model: 'text-embedding-ada-002')
    before = org.attributes

    expect(run(reindex: false)).to have_attributes(migrated: 0, skipped: 1, results: [])
    expect(org.reload.attributes).to eq(before)
    expect(reindexer).not_to have_received(:call)
  end

  it 'remains idempotent on a second run with reindex enabled' do
    org = create(:organisation, embedding_provider: 'openai', embedding_model: 'text-embedding-ada-002')
    first = run
    before = org.reload.attributes

    expect(run).to eq(first)
    expect(org.reload.attributes).to eq(before)
    expect(reindexer).not_to have_received(:call)
  end

  it 'does not rewrite an unset model' do
    org = create(:organisation, embedding_provider: 'openai', embedding_model: nil)
    expect { run(reindex: false) }.not_to(change { org.reload.attributes })
  end

  it 'explains the skipped run to the operator without attempting a provider lookup' do
    create(:organisation, embedding_provider: 'openai')
    logger = instance_spy(Logger)
    summary = described_class.new(logger:).call

    expect(logger).to have_received(:warn).with(/No implicit embedding default/)
    expect(summary).to have_attributes(migrated: 0, skipped: 1, results: [])
    expect(reindexer).not_to have_received(:call)
  end
end
