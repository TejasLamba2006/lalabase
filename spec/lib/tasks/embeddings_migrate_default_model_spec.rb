# frozen_string_literal: true

require 'rails_helper'
require 'rake'

# The old entry point is still callable from operator scripts. Exercise the
# actual task with indexable content and a working alternative credential.
RSpec.describe 'embeddings:migrate_default_model', :ci_guard, :chat_wire, :real_transactions, :aggregate_failures do
  let(:organisation) { create(:organisation, ai_enabled: true, embedding_provider: nil, embedding_model: nil) }
  let(:legacy) { 'text-embedding-ada-002' }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?('embeddings:migrate_default_model')
    create(:ai_credential, :active, :embedding_only, access_token: wire.key('default'))
    ActsAsTenant.with_tenant(organisation) do
      create(:project_capability, organisation:, project: create(:project, organisation:))
    end
  end

  def expect_no_migration(count: 1, message: /skipped #{count}\b/i)
    task = Rake::Task['embeddings:migrate_default_model']
    task.reenable
    clear_enqueued_jobs
    ActsAsTenant.without_tenant do
      before = Organisation.order(:id).map(&:attributes)
      spaces = EmbeddingSpace.order(:id).map(&:attributes)
      expect { task.invoke }.to output(message).to_stdout
      # Keep credentials out of failure messages.
      expect(Organisation.order(:id).map(&:attributes) == before).to be(true)
      expect(EmbeddingSpace.order(:id).map(&:attributes) == spaces).to be(true)
      expect(ContentEmbedding.count).to be_zero
      expect(AiUsage.count).to be_zero
    end
    expect(enqueued_jobs).to be_empty
    expect(wire.calls).to be_empty
  end

  it 'skips an organisation with no chosen provider or model' do
    expect_no_migration
  end

  it 'leaves an own key untouched' do
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('own'))
    expect_no_migration
  end

  it 'skips a different provider' do
    organisation.update!(embedding_provider: 'openai_compatible')
    expect_no_migration
  end

  it 'preserves an explicitly chosen non-legacy model' do
    organisation.update!(embedding_provider: 'openai', embedding_model: 'text-embedding-3-large')
    expect_no_migration
  end

  it 'counts provider-only, own and compatible configurations separately in one run' do
    organisation.update!(embedding_provider: 'openai')
    create(:organisation, embedding_provider: 'openai', embedding_access_token: wire.key('own'))
    create(:organisation, embedding_provider: 'openai_compatible')
    expect_no_migration(count: 3)
  end

  it 'preserves a materialised legacy model without normalising it' do
    organisation.update!(embedding_provider: 'openai', embedding_model: legacy)
    expect_no_migration
    expect(organisation.reload.embedding_model).to eq(legacy)
  end

  it 'does not rewrite an unset model' do
    organisation.update!(embedding_provider: 'openai')
    expect_no_migration
    expect(organisation.reload.embedding_model).to be_nil
  end

  it 'leaves the same legacy setting intact on repeated invocations' do
    organisation.update!(embedding_provider: 'openai', embedding_model: legacy)
    expect_no_migration
    # Each invocation runs in its own process when called from the CLI.
    Prosopite.finish
    Prosopite.scan
    expect_no_migration
  end

  it 'reports the skipped operation even when the provider would refuse a request' do
    organisation.update!(embedding_provider: 'openai')
    wire.status = '401 Unauthorized'
    expect_no_migration(message: /No implicit embedding default.*Skipped 1 organisation/)
  end

  it 'does not reindex the old system model through an existing reader' do
    organisation.update!(embedding_provider: 'openai', embedding_model: legacy)
    space = ActsAsTenant.with_tenant(organisation) do
      create(:embedding_space, organisation:, embedding_provider: 'openai', embedding_model: legacy)
    end
    organisation.update!(active_embedding_space: space)
    expect_no_migration
  end

  it 'does not infer a default from empty own settings behind an explicitly selected package' do
    credential = create(:ai_credential, :openai_compatible, :eu_company, access_token: wire.key('chosen'),
                                                                         api_base: 'https://chosen.example.com/v1')
    package = create(:ai_package, :with_tiers, active: true, embedding_credential: credential,
                                               embedding_model: 'package-vector', embedding_dims: 1536)
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
    active = Embeddings::EnsureSpace.call(organisation:)
    organisation.update!(active_embedding_space: active)
    expect_no_migration
  end
end
