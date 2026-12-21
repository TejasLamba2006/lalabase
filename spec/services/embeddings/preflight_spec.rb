# frozen_string_literal: true

require 'rails_helper'
require 'rake'
require 'open3'
require_relative '../../migrations/embedding_schema_helpers'

RSpec.describe Embeddings::Preflight, :ci_guard, :chat_wire, :real_transactions do
  include EmbeddingSchemaHelpers

  let(:org) { create(:organisation, :ai_disabled) }
  let(:other) { create(:organisation, :ai_disabled) }
  let(:project) { create(:project, organisation: org) }
  let(:task) { Rake::Task['embeddings:preflight'] }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?('embeddings:preflight')
    ActsAsTenant.current_tenant = org
  end

  def fragment(text = 'Local source.')
    ticket = create(:ticket, organisation: org, project:, title: text, content: nil, embeddings_creation_flag: true)
    create(:fragment, organisation: org, fragmentable: ticket, plain_text_content: text)
  end

  def run_task(*args)
    task.reenable
    previous = $stdout
    $stdout = StringIO.new
    task.invoke(*args)
    JSON.parse($stdout.string)
  ensure
    $stdout = previous
  end

  it 'counts processed sources even before the first generation, while AI is off' do
    fragment
    ActsAsTenant.with_tenant(other) do
      result = run_task(org.id)
      expect(result['organisation_id']).to eq(org.id)
      expect(result['status']).to eq('prohibited')
      expect(result.dig('estimate', 'total', 'records')).to eq(1)
      expect(result.dig('inventory', 'generations')).to be_empty
      expect(ActsAsTenant.current_tenant).to eq(other)
    end
  end

  it 'detects one missing and one orphan despite equal counts for the active space' do
    input = fragment
    space = create(:embedding_space, organisation: org)
    org.update!(active_embedding_space: space)
    create(:content_embedding, organisation: org, embeddable: input, **space.triple,
                               source_hash: ContentEmbedding.source_hash_for(input.plain_text_content)).update_column(:embeddable_id, SecureRandom.uuid)
    result = run_task(org.id)
    expect(result.dig('inventory', 'legacy', 0, 'coverage', 'Fragment')).to include(
      'physical' => 1, 'matching' => 0, 'missing' => 1, 'orphan' => 1
    )
  end

  def store(input, id, hash: ContentEmbedding.source_hash_for(input.plain_text_content))
    insert_row(:embedding_vectors, organisation_id: org.id, generation_id: id, embeddable_id: input.id,
                                   embeddable_type: 'Fragment', embedding_dims: 768, source_hash: hash,
                                   embedded_at: Time.current, embedding: "[#{Array.new(768, 0.1).join(',')}]")
  end

  def transition(id, from: nil, restore: nil, state: 'completed')
    kind = if restore
             'rollback'
           else
             (from ? 'selection' : 'cutover')
           end
    approval = { package_id: nil, scope: 'full', unit: 'credits', estimated_units: 1, price_basis: SecureRandom.uuid, keep_source: true }
    event = insert_row(:embedding_transitions, organisation_id: org.id, target_generation_id: id, from_activation_id: from,
                                               restore_activation_id: restore, kind:, approval:, approver_kind: 'operator',
                                               approved_by_id: SecureRandom.uuid, approved_at: Time.current, limit_units: 3)
    where = "WHERE id = #{db.quote(event)}"
    return event if state == 'approved'

    if state == 'aborted'
      db.execute("UPDATE embedding_transitions SET state='aborted', reason='operator', finished_at=now() #{where}")
      return event
    end

    db.execute("UPDATE embedding_transitions SET state='building', attempt=1 #{where}")
    return event if state == 'building'

    if state == 'paused'
      db.execute("UPDATE embedding_transitions SET state='paused', reason='operator' #{where}")
      return event
    end

    db.execute("UPDATE embedding_transitions SET state='ready' #{where}")
    return event if state == 'ready'

    db.transaction do
      db.execute("UPDATE embedding_transitions SET superseded_by_id=#{db.quote(event)} WHERE id=#{db.quote(from)}") if from
      db.execute("UPDATE embedding_transitions SET state='completed', finished_at=now() #{where}")
    end
    event
  end

  it 'separates retained generations, stale hashes, orphan rows and a return to the same stamp on another account' do
    input = fragment
    gone = fragment('Gone.')
    first = generation(org)
    second = generation(org)
    store(input, first)
    store(input, second, hash: 'e' * 64)
    store(gone, second)
    gone.delete
    a = transition(first)
    b = transition(second, from: a)
    latest = transition(first, from: b, restore: a)
    transition(generation(org), from: latest, state: 'aborted')
    foreign = generation(other)

    result = run_task(org.id)
    inventory = result.fetch('inventory')
    rows = inventory.fetch('generations').index_by { |row| row.fetch('id') }
    expect(rows.size).to eq(3)
    expect(rows).not_to have_key(foreign)
    expect(rows[first]['transitions']).to eq('active' => 1, 'superseded' => 1)
    expect(rows[second]['transitions']).to eq('superseded' => 1)
    expect(rows.values.pluck('transitions')).to include({ 'aborted' => 1 })
    expect(rows[first].dig('coverage', 'Fragment')).to include('matching' => 1, 'missing' => 0, 'orphan' => 0)
    expect(rows[second].dig('coverage', 'Fragment')).to include('matching' => 0, 'stale' => 1, 'orphan' => 1)
    expect(inventory['same_stamp_recipients']).to eq('different' => 3)
    expect(inventory['held_raw_bytes']).to eq('legacy' => 0, 'generations' => 9216)
    expect(result['uncertainties']).to include('source_loss')
    expect(result['uncertainties']).not_to include('open_transition')
    expect(result.dig('estimate', 'total', 'records')).to eq(1)
  end

  %w[approved building paused ready].each do |state|
    it "reports #{state} as open even without a single vector" do
      transition(generation(org), state:)
      result = run_task(org.id)
      expect(result['uncertainties']).to include('open_transition')
      expect(result.dig('inventory', 'generations', 0, 'transitions')).to eq(state => 1)
    end
  end

  it 'does not count the same source twice across generations or reuse an earlier matching vector' do
    input = fragment('Last.')
    another = fragment('First.')
    a = generation(org)
    b = generation(org)
    store(input, a)
    store(another, b)
    result = run_task(org.id)
    expect(result.dig('estimate', 'total', 'records')).to eq(2)
    result.dig('inventory', 'generations').each do |row|
      expect(row.dig('coverage', 'Fragment')).to include('missing' => 1, 'matching' => 1)
    end
  end

  it 'separates unindexed, excluded, stale and unregistered legacy rows without leaking arbitrary types' do
    space = create(:embedding_space, organisation: org, retired_at: 1.day.ago)
    note = create(:note, organisation: org, project:, create_embeddings: false)
    part = create(:fragment, organisation: org, fragmentable: note)
    input = fragment
    create(:content_embedding, organisation: org, embeddable: part)
    create(:content_embedding, organisation: org, embeddable: input, indexed: false,
                               source_hash: ContentEmbedding.source_hash_for(input.plain_text_content))
    create(:content_embedding, organisation: org, embeddable: fragment('Changed.'))
    create(:content_embedding, organisation: org, embeddable: input, embedding_model: 'other')
      .update_column(:embeddable_type, 'PRIVATE-MARKER')

    result = run_task(org.id)
    expect(result.to_json).not_to include('PRIVATE-MARKER')
    expect(result['uncertainties']).to include('missing_pointer')
    old, unknown = result.dig('inventory', 'legacy')
    expect(old).to include('id' => space.id, 'retired' => true, 'active' => false)
    expect(old.dig('coverage', 'Fragment')).to include('indexed' => 2, 'unindexed' => 1, 'excluded' => 1, 'stale' => 1, 'matching' => 0)
    expect(unknown).to include('unregistered' => true)
    expect(unknown.dig('coverage', 'unknown_type')).to include('orphan' => 1)
  end

  it 'retains provider evidence even when a legacy vector has no registered space' do
    select_target
    %w[google openai].each { |provider| create(:content_embedding, organisation: org, embeddable: fragment, embedding_provider: provider) }

    spaces = run_task(org.id).dig('inventory', 'legacy')
    expect(spaces.to_h { |row| [row.dig('stamp', 'provider'), row['recipient_comparison']] })
      .to eq('google' => 'different', 'openai' => 'unknown')
  end

  it 'keeps a foreign pointer and another tenant’s vector for a local ID out of the report' do
    input = fragment
    foreign = ActsAsTenant.with_tenant(other) do
      create(:content_embedding, organisation: other, embeddable: input, source_hash: ContentEmbedding.source_hash_for(input.plain_text_content))
      create(:embedding_space, organisation: other, embedding_model: 'FOREIGN-MODEL')
    end
    org.update_column(:active_embedding_space_id, foreign.id)
    create(:embedding_space, organisation: org)
    result = run_task(org.id)
    expect(result['uncertainties']).to include('invalid_pointer')
    expect(result.dig('inventory', 'legacy', 0, 'coverage', 'Fragment')).to include('physical' => 0, 'missing' => 1)
    expect(result.to_json).not_to include(other.id, foreign.id, 'FOREIGN-MODEL')
  end

  it 'rejects omitted, malformed, unknown and multiple IDs without switching to a tenant sweep' do
    [[], [''], ['all'], ['BAD-ARGUMENT'], [SecureRandom.uuid], [org.id, other.id]].each do |arguments|
      expect do
        expect { run_task(*arguments) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(64) }
      end.to output(/\A[^\n]*embeddings:preflight\[ORGANISATION_ID\][^\n]*\n\z/).to_stderr
    end
  end

  def select_target
    credential = create(:ai_credential, :embedding_only, region: 'eu', embedding_cost_per_1m_cents: 3)
    package = create(:ai_package, jurisdiction: 'self_hosted', embedding_credential: credential,
                                  embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    org.update!(ai_enabled: true, ai_package: package, ai_quota_credits_override: 10, ai_quota_buffer_override: 0)
  end

  # Capture *all* SQL, including schema, transaction control and failed writes.
  # Observe Active Job and cache attempts even when their adapters are inert.
  def observe(&block)
    statements = []
    effects = []
    events = /\A(?:sql\.active_record|enqueue.*\.active_job|cache_.*\.active_support|.*\.active_storage)\z/
    handler = lambda do |name, *, payload|
      name == 'sql.active_record' ? statements << payload.fetch(:sql) : effects << name
    end
    expect(Lalabase::PublicAddress).not_to receive(:resolve!)
    expect(Socket).not_to receive(:tcp)
    expect(TCPSocket).not_to receive(:open)
    expect(TCPSocket).not_to receive(:new)
    expect(OpenAI::Client).not_to receive(:new)
    result = ActiveSupport::Notifications.subscribed(handler, events, &block)
    expect(statements).to include('SET TRANSACTION READ ONLY')
    expect(statements).to all(match(/\A\s*(?:SELECT|SHOW|BEGIN|SET TRANSACTION|COMMIT|ROLLBACK)\b/i))
    expect(statements.grep(/SELECT.*(?:content_embeddings|embedding_vectors)/i).join).not_to match(/\."embedding"|\.\*/)
    expect(effects).to be_empty
    expect(wire.calls).to be_empty
    result
  end

  it 'returns identical reports and estimates the entire pass even when one space already matches' do
    select_target
    input = fragment('0123456789ABCDEF')
    space = create(:embedding_space, organisation: org)
    org.update!(active_embedding_space: space)
    create(:content_embedding, organisation: org, embeddable: input,
                               source_hash: ContentEmbedding.source_hash_for(input.plain_text_content))
    first = observe { run_task(org.id) }
    stdout, stderr, status = Open3.capture3({ 'RAILS_ENV' => 'test', 'LOCALE' => I18n.locale.to_s },
                                            'bin/rails', "embeddings:preflight[#{org.id}]", chdir: Rails.root.to_s)
    expect(status.exitstatus).to eq(0), stderr
    expect(first.to_json).to eq(JSON.parse(stdout).to_json)
    expect(first['status']).to eq('clarify')
    expect(first['uncertainties']).to include('account_unbound')
    expect(first.dig('inventory', 'legacy', 0, 'coverage', 'Fragment')).to include('matching' => 1)
    expect(first.dig('estimate', 'total')).to include('records' => 1, 'tokens' => 4, 'requests' => 1, 'raw_vector_bytes' => 6144)
    expect(first.dig('estimate', 'pricing')).to include('credits' => 1, 'micro_eur' => '0.12')
  end

  context 'with a matching compatible space and malformed settings' do
    let(:selected) { create(:ai_credential, :embedding_only, region: 'eu') }
    let(:held) { selected }

    before do
      package = create(:ai_package, jurisdiction: 'self_hosted', embedding_credential: selected,
                                    embedding_model: 'next-vector', embedding_dims: 768)
      org.update!(ai_enabled: true, ai_package: package, ai_quota_credits_override: 10, ai_quota_buffer_override: 0)
      endpoint = { provider: 'openai_compatible', api_base: 'https://private.example.com/v1' }
      selected.update_columns(**endpoint, additional_config: {})
      held.update_columns(**endpoint, additional_config: 'invalid-json-object')
      create(:embedding_space, organisation: org, ai_credential_id: held.id, embedding_provider: endpoint[:provider],
                               embedding_model: package.embedding_model, embedding_dims: package.embedding_dims)
      fragment
    end

    def local_report
      observe { run_task(org.id) }
    rescue SystemExit => e
      raise "Expected a report, but the task exited with status #{e.status}"
    end

    it 'keeps the local count and blocks the malformed selected access' do
      result = local_report
      expect(result.dig('estimate', 'total', 'records')).to eq(1)
      expect(result.dig('destination', 'access')).to eq('invalid')
      expect(result['blockers']).to include('invalid_embedding_access')
      expect(result['status']).to eq('prohibited')
    end

    context 'when only the historical credential is malformed' do
      let(:held) { create(:ai_credential, :embedding_only, region: 'eu') }

      it 'keeps the local count and reports a conflict without prohibiting the current access' do
        result = local_report
        expect(result.dig('estimate', 'total', 'records')).to eq(1)
        expect(result['blockers']).to be_empty
        expect(result['uncertainties']).to include('legacy_conflict')
        expect(result['status']).to eq('clarify')
      end
    end
  end

  it 'shows no work and no minimum charge when disabled with no data' do
    report = observe { run_task(org.id) }
    expect(report['status']).to eq('prohibited')
    expect(report['blockers']).to include('ai_disabled')
    expect(report['uncertainties']).to include('empty_scope')
    expect(report.dig('estimate', 'pricing')).to include('credits' => 0, 'micro_eur' => '0.0')
    expect(report['owners'].keys).to eq(Embeddings::ContentTypes.entries.map(&:model_name))
  end

  it 'never exports file, endpoint, customer, account, key or input markers, including in logs' do
    input = fragment('MARKER-content')
    file = create(:ticket_document, ticket: input.fragmentable, organisation: org, plain_text_version: 'test file content')
    file.ticket_document_file.blob.update!(filename: 'MARKER-private.txt')
    org.update_columns(name: 'MARKER-customer', ai_enabled: true, embedding_provider: 'openai_compatible',
                       embedding_api_base: 'https://example.com/MARKER-address', embedding_access_token: 'MARKER-key',
                       embedding_organization_id: 'MARKER-header', embedding_model: 'local-vector', embedding_dims: 1536)
    generation(org, recipient: recipient.merge(provider_organization_id: 'MARKER-account'))
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log)
    Rails.logger.broadcast_to(logger)
    expect do
      report = observe { run_task(org.id) }
      expect(report.to_json).not_to match(/MARKER|#{ContentEmbedding.source_hash_for(input.plain_text_content)}/)
      expect(report.dig('owners', 'TicketDocument')).to eq('repair' => { 'missing_fragments' => 1 })
    end.not_to output.to_stderr
    expect(log.string).not_to include('MARKER')
  ensure
    Rails.logger.stop_broadcasting_to(logger) if logger
  end

  it 'sanitises exceptions after real reads and restores the tenant on rollback' do
    fragment
    allow(described_class::Inventory).to receive(:new).and_wrap_original do |method, **args|
      method.call(**args)
      expect(db.select_value('SHOW transaction_read_only')).to eq('on')
      raise 'PRIVATE-FAILURE'
    end
    ActsAsTenant.with_tenant(other) do
      observe do
        expect do
          expect { run_task(org.id) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
        end.to output("#{I18n.t('embedding_preflight.error')}\n").to_stderr
      end
      expect(ActsAsTenant.current_tenant).to eq(other)
    end
  end

  it 'scans 251 inputs in three database batches, without querying for each row' do
    select_target
    org.update!(code_indexing_enabled: true)
    project_id = project.id
    ProjectCapability.insert_all!(Array.new(251) do |index|
      { name: "Synthetic #{index}", description: '12345678', project_id:, organisation_id: org.id }
    end)
    generation(org)
    # Measure a cold start in its own process. Repeated pages are expected,
    # one vector query for every source record would exceed both budgets.
    script = <<~'RUBY'
      Rails.application.load_tasks
      reads = batches = 0
      ActiveSupport::Notifications.subscribe('sql.active_record') do |*, event|
        next if event[:name] == 'SCHEMA'
        reads += 1
        batches += 1 if event[:sql].match?(/FROM "embedding_vectors".*"embeddable_id" IN/)
      end
      Rake::Task['embeddings:preflight'].invoke(ENV.fetch('PREFLIGHT_ORG'))
      puts JSON.generate([reads, batches])
    RUBY
    stdout, stderr, status = Open3.capture3({ 'RAILS_ENV' => 'test', 'PREFLIGHT_ORG' => org.id },
                                            'bin/rails', 'runner', script, chdir: Rails.root.to_s)
    expect(status.exitstatus).to eq(0), stderr
    lines = stdout.lines
    reads, batches = JSON.parse(lines.pop)
    expect(batches).to eq(3)
    expect(reads).to be < 65
    report = JSON.parse(lines.join)
    expect(report.dig('estimate', 'total')).to include('records' => 251, 'tokens' => 502, 'requests' => 3)
    expect(report.dig('inventory', 'generations', 0, 'coverage', 'ProjectCapability', 'missing')).to eq(251)
  end

  it 'does not quote a zero ceiling for incomplete data even when the ready subset is empty' do
    select_target
    create(:ticket, organisation: org, project:, content: nil, title: 'Missing fragment')
    result = I18n.with_locale(:en) { run_task(org.id) }
    expect(result['summary']).to include('Clarification needed')
    expect(result.dig('estimate', 'total', 'records')).to eq(0)
    expect(result.dig('estimate', 'pricing', 'basis')).to eq('no_ready_inputs')
    expect(result.dig('estimate', 'overall_upper')).to eq('credits' => nil, 'micro_eur' => nil, 'quota_credits' => nil)
    expect(result.dig('explanations', 'missing_fragments')).to include('fragment')
  end

  context 'with an empty PDF extraction' do
    def report_for_pdf(word_count:)
      select_target
      document = create(:document, organisation: org, project:)
      file = { io: StringIO.new('%PDF-1.4 synthetic'), filename: 'example.pdf', content_type: 'application/pdf', identify: false }
      version = create(:document_version, organisation: org, document:, document_version_file: file,
                                          plain_text_version: '', plain_text_word_count: word_count)
      document.update!(current_version: version)

      observe { run_task(org.id) }
    end

    it 'keeps the zero ceiling when the extractor counted no words' do
      result = report_for_pdf(word_count: 0)
      expect(result.dig('owners', 'DocumentVersion')).to eq('empty' => { 'empty_file' => 1 })
      expect(result['uncertainties']).not_to include('incomplete_sources')
      expect(result.dig('estimate', 'pricing', 'basis')).to eq('empty')
      expect(result.dig('estimate', 'overall_upper')).to eq('credits' => 0, 'micro_eur' => 0, 'quota_credits' => 0)
    end

    it 'leaves the ceiling open when the extractor recorded words but the text is gone' do
      result = report_for_pdf(word_count: 4)
      expect(result.dig('owners', 'DocumentVersion')).to eq('unknown' => { 'file_text_unverified' => 1 })
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result.dig('estimate', 'pricing', 'basis')).to eq('no_ready_inputs')
      expect(result.dig('estimate', 'overall_upper')).to eq('credits' => nil, 'micro_eur' => nil, 'quota_credits' => nil)
    end

    it 'still estimates other verified inputs when the word count contradicts the text' do
      fragment
      result = report_for_pdf(word_count: 4)
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result.dig('estimate', 'total', 'records')).to eq(1)
      expect(result.dig('estimate', 'pricing', 'basis')).to eq('credential')
    end
  end

  context 'with a successful documentation sync' do
    let(:revision) { 'a' * 40 }
    let(:docs) { create(:documentation_set, project:, last_synced_at: Time.current, last_synced_commit: revision, sync_status: 'ready') }

    before do
      select_target
      create(:documentation_sync_run, documentation_set: docs, commit_sha: revision, pages_synced: 1)
    end

    it 'keeps the ceiling open when the last page and all traces of its contents have disappeared' do
      result = observe { run_task(org.id) }
      expect(result.dig('findings', 'page_count_mismatch')).to eq(1)
      expect(result['explanations']).to have_key('page_count_mismatch')
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result.dig('estimate', 'pricing', 'basis')).to eq('no_ready_inputs')
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    context 'when the sync could not capture a commit' do
      let(:revision) { nil }

      it 'keeps the ceiling open after losing the last page without claiming matching revisions' do
        org.update!(code_indexing_enabled: false)
        create(:documentation_page, documentation_set: docs, markdown_body: '# Original', git_blob_sha: Documentation::GitBlob.sha('# Original')).delete

        result = observe { run_task(org.id) }
        expect(result['uncertainties']).to include('incomplete_sources')
        expect(result['findings']).to include('page_count_unverified' => 1)
        expect(result['findings']).not_to have_key('page_count_mismatch')
        expect(result['explanations']).to have_key('page_count_unverified')
        expect(result.dig('estimate', 'pricing', 'basis')).to eq('no_ready_inputs')
        expect(result.dig('estimate', 'overall_upper')).to eq('credits' => nil, 'micro_eur' => nil, 'quota_credits' => nil)
      end
    end

    it 'does not price fragments that match corrupted Markdown' do
      page = create(:documentation_page, documentation_set: docs, markdown_body: '# Changed', git_blob_sha: Documentation::GitBlob.sha('# Original'))
      create(:fragment, organisation: org, fragmentable: page, plain_text_content: 'Changed', version_token: SecureRandom.uuid)

      result = observe { run_task(org.id) }
      expect(result.dig('inputs', 'Fragment', 'unknown', 'markdown_unverified')).to eq(1)
      expect(result['explanations']).to have_key('markdown_unverified')
      expect(result.dig('estimate', 'total', 'records')).to eq(0)
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end
  end

  [false, true].each do |incremental|
    it "detects lost symbols with no surviving vectors after a #{incremental ? 'partial' : 'full'} index" do
      select_target
      org.update!(code_indexing_enabled: true)
      sha = 'a' * 40
      repo = create(:project_repository, project:)
      create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: sha)
      create(:project_index_run, project_repository: repo, commit_sha: sha, symbols_added: 2, incremental:)

      result = run_task(org.id)
      expect(result.dig('findings', 'symbol_count_mismatch')).to eq(1)
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result.dig('estimate', 'pricing', 'basis')).to eq('no_ready_inputs')
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end
  end

  context 'with a recorded code index' do
    let(:repo) { create(:project_repository, project:) }
    let(:revision) { 'a' * 40 }
    let(:index) do
      create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready',
                             last_indexed_commit: revision, layer_1_files_total: 1, layer_1_files_done: 1)
    end

    before do
      select_target
      org.update!(code_indexing_enabled: true)
    end

    def manual_noop(commit)
      index.update!(last_indexed_commit: commit)
      create(:project_index_run, project_repository: repo, commit_sha: commit, trigger: 'manual', incremental: true,
                                 files_count: 0, symbols_added: 0, symbols_removed: 0)
    end

    def index_with_skipped_file
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, 'sample.rb'), "class Example\nend\n")
        File.write(File.join(dir, 'large.js'), 'x' * (Lalabase::Indexer::Symbols::Walker::MAX_FILE_BYTES + 1))
        File.write(File.join(dir, 'README.md'), 'Updated documentation')
        walker = Lalabase::Indexer::Symbols::Walker.new(dir)
        expect(walker.symbols_for('README.md')).to eq([])
        files = walker.each_file_symbols.to_a
        expect([walker.file_count, files.size]).to eq([2, 1])
        signature = files.flat_map(&:first).sole.fetch(:signature)
        create(:code_symbol, project_repository: repo, file_path: 'sample.rb', signature:)
        index.update!(layer_1_files_total: walker.file_count, layer_1_files_done: files.size)
        create(:project_index_run, project_repository: repo, commit_sha: revision, files_count: walker.file_count, symbols_added: 1,
                                   created_at: 1.day.ago)
      end
    end

    def delta(commit, added: 0, removed: 0, files: 1)
      index.update!(last_indexed_commit: commit, last_indexed_at: Time.current)
      create(:project_index_run, project_repository: repo, commit_sha: commit, trigger: 'push', incremental: true,
                                 files_count: files, symbols_added: added, symbols_removed: removed)
    end

    it 'preserves uncertainty when a silent push advances an index with lost symbols' do
      index.update!(last_indexed_at: 1.day.ago)
      create(:project_index_run, project_repository: repo, commit_sha: revision, files_count: 1, symbols_added: 2, created_at: 1.day.ago)
      expect(run_task(org.id).dig('findings', 'symbol_count_mismatch')).to eq(1)
      index.update!(last_indexed_commit: 'b' * 40)

      result = observe { run_task(org.id) }
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result['findings']).to include('symbol_count_unverified' => 1)
      expect(result['findings']).not_to have_key('symbol_count_mismatch')
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    limit = RepoReindexJob::MAX_INCREMENTAL_FILES
    { { files: 1 } => true, { files: 0 } => false, { files: limit - 1 } => true, { files: limit } => false,
      { files: 2, removed: 1, added: 1 } => true, { files: 2, removed: 2, added: 1 } => false,
      { files: 2, removed: 2, added: 0 } => true, { files: 2, removed: 3, added: 0 } => false }.each do |counts, usable|
      it "#{usable ? 'keeps' : 'withholds'} a verified signature after a delta recording #{counts}" do
        create(:code_symbol, project_repository: repo, signature: 'def example')
        index
        create(:project_index_run, project_repository: repo, commit_sha: revision, files_count: 1, symbols_added: 1,
                                   created_at: 1.day.ago)
        delta('b' * 40, **counts)

        result = run_task(org.id)
        expect(result.dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(usable ? 1 : 0)
        expect(result.dig('inputs', 'CodeSymbol', 'unknown', 'revision_unverified')).to eq(usable ? nil : 1)
      end
    end

    it 'keeps the verified signature after a README-only delta while leaving the total open' do
      index_with_skipped_file
      expect(run_task(org.id).dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(1)
      delta('b' * 40)

      result = observe { run_task(org.id) }
      expect(result.dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(1)
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result.dig('findings', 'symbol_count_unverified')).to eq(1)
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    it 'does not diagnose loss from a different revision alone' do
      index
      create(:code_symbol, project_repository: repo)
      create(:project_index_run, project_repository: repo, commit_sha: 'b' * 40, files_count: 1, symbols_added: 1)

      result = run_task(org.id)
      expect(result['uncertainties']).not_to include('incomplete_sources')
      expect(result.dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(1)
    end

    it 'cannot tell an unlogged replacement from a silent push with missing symbols' do
      index.update!(last_indexed_commit: 'b' * 40, last_indexed_at: Time.current)
      create(:project_index_run, project_repository: repo, commit_sha: revision, files_count: 1, symbols_added: 2, created_at: 1.day.ago)

      result = run_task(org.id)
      expect(result['findings']).to include('symbol_count_unverified' => 1)
      expect(result['findings']).not_to have_key('symbol_count_mismatch')
      expect(result.dig('estimate', 'pricing', 'basis')).to eq('no_ready_inputs')
    end

    it 'keeps remaining signatures in the estimate when changing one file removes all its old symbols' do
      index.update!(layer_1_files_total: 3, layer_1_files_done: 2)
      create(:project_index_run, project_repository: repo, commit_sha: revision, files_count: 3, symbols_added: 2, created_at: 1.day.ago)
      create(:code_symbol, project_repository: repo, file_path: 'unchanged.rb')
      create(:code_symbol, project_repository: repo, file_path: 'changed.rb').delete
      # The same recorded delta as a README edit. No file was deleted.
      delta('b' * 40)

      result = run_task(org.id)
      expect(result.dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(1)
      expect(result['findings']).to include('symbol_count_unverified' => 1)
      expect(result['findings']).not_to have_key('symbol_count_mismatch')
    end

    it 'counts current signatures across additions, file deletion and a manual no-op without reconstructing totals' do
      index_with_skipped_file
      first = create(:code_symbol, project_repository: repo, file_path: 'new.rb')
      second = create(:code_symbol, project_repository: repo, file_path: 'new.rb')
      create(:code_symbol, project_repository: repo, file_path: 'kept.rb')
      delta('b' * 40, files: 2, added: 3)
      first.delete
      second.delete
      delta('c' * 40, removed: 1)
      manual_noop('d' * 40)

      result = observe { run_task(org.id) }
      expect(result.dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(2)
      expect(result['findings']).to include('symbol_count_unverified' => 1)
      expect(result['findings']).not_to have_key('symbol_count_mismatch')
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    it 'does not certify an empty inventory from a delta that wrote no symbols' do
      index
      delta('b' * 40)

      result = run_task(org.id)
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    it 'lets a subsequent full scan supersede both the old discrepancy and the delta' do
      index_with_skipped_file
      repo.code_symbols.delete_all
      delta('b' * 40)
      index.update!(last_indexed_commit: 'c' * 40, layer_1_files_total: 1, layer_1_files_done: 1)
      create(:project_index_run, project_repository: repo, trigger: 'push', commit_sha: 'c' * 40, files_count: 1, symbols_added: 0)

      result = run_task(org.id)
      expect(result['uncertainties']).not_to include('incomplete_sources')
      expect(result.dig('estimate', 'overall_upper').values).to all(eq(0))
    end

    it 'retains the lower bound of the latest delta even after earlier skipped files' do
      index_with_skipped_file
      delta('b' * 40, added: 2)

      result = run_task(org.id)
      expect(result['findings']).to include('symbol_count_mismatch' => 1)
      expect(result['findings']).not_to have_key('symbol_count_unverified')
      expect(result['uncertainties']).to include('incomplete_sources')
    end

    it 'never prices a missing signature after a delta' do
      index_with_skipped_file
      repo.code_symbols.sole.update!(signature: nil)
      delta('b' * 40)

      result = run_task(org.id)
      expect(result.dig('inputs', 'CodeSymbol', 'repair', 'missing_signature')).to eq(1)
      expect(result.dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(0)
    end

    it 'does not use an older successful scan across a failed full scan that may have reset progress' do
      index_with_skipped_file
      create(:project_index_run, project_repository: repo, status: 'failed', created_at: 1.hour.ago)
      delta('b' * 40)

      expect(run_task(org.id).dig('inputs', 'CodeSymbol', 'unknown', 'revision_unverified')).to eq(1)
    end

    it 'rejects impossible file counters even with a successful delta' do
      index_with_skipped_file
      index.update!(layer_1_files_done: 3)
      delta('b' * 40)

      expect(run_task(org.id).dig('inputs', 'CodeSymbol', 'unknown', 'revision_unverified')).to eq(1)
    end

    it 'rejects a delta with more deleted files than changed paths' do
      index_with_skipped_file
      delta('b' * 40, removed: 2)

      expect(run_task(org.id).dig('inputs', 'CodeSymbol', 'unknown', 'revision_unverified')).to eq(1)
    end

    it 'counts verified signatures when the walker deliberately skips an oversized file' do
      index_with_skipped_file
      result = observe { run_task(org.id) }
      expect(result.dig('estimate', 'by_type', 'CodeSymbol', 'records')).to eq(1)
      expect(result['uncertainties']).not_to include('incomplete_sources')
    end

    { 'a failed run' => { status: 'failed' }, 'a different revision' => { commit_sha: 'b' * 40 },
      'a different file count' => { files_count: 3 }, 'a different symbol count' => { symbols_added: 2 },
      'an incremental run' => { incremental: true } }.each do |reason, change|
      it "does not accept #{reason} as evidence for skipped files" do
        index.update!(layer_1_files_total: 2)
        create(:code_symbol, project_repository: repo)
        create(:project_index_run, project_repository: repo, commit_sha: revision, files_count: 2, symbols_added: 1, **change)

        result = run_task(org.id)
        expect(result.dig('inputs', 'CodeSymbol', 'unknown', 'revision_unverified')).to eq(1)
        expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
      end
    end

    it 'does not use a foreign full scan as evidence for local progress' do
      index.update!(layer_1_files_total: 2)
      create(:code_symbol, project_repository: repo)
      local_id = repo.id
      ActsAsTenant.with_tenant(other) do
        foreign = create(:project_repository, project: create(:project, organisation: other))
        create(:project_index_run, project_repository: foreign, commit_sha: revision, files_count: 2,
                                   symbols_added: 1, created_at: 1.day.ago).update_column(:project_repository_id, local_id)
      end
      delta('b' * 40)

      expect(run_task(org.id).dig('inputs', 'CodeSymbol', 'unknown', 'revision_unverified')).to eq(1)
    end

    it 'rejects corrupted negative counters when validating a delta' do
      index_with_skipped_file
      delta('b' * 40).update_column(:symbols_added, -1)

      expect(run_task(org.id).dig('inputs', 'CodeSymbol', 'unknown', 'revision_unverified')).to eq(1)
    end

    it 'does not use an impossible delta to assert a precise count discrepancy' do
      index_with_skipped_file
      delta('b' * 40, added: 2, removed: 1)

      result = run_task(org.id)
      expect(result['findings']).not_to have_key('symbol_count_mismatch')
      expect(result['uncertainties']).to include('incomplete_sources')
    end

    it 'retains a count discrepancy across manual runs that only advanced the revision' do
      index
      create(:project_index_run, project_repository: repo, commit_sha: revision, files_count: 1, symbols_added: 2, created_at: 1.day.ago)
      manual_noop('b' * 40)
      manual_noop('c' * 40)

      result = observe { run_task(org.id) }
      expect(result.dig('findings', 'symbol_count_mismatch')).to eq(1)
      expect(result['uncertainties']).to include('incomplete_sources')
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    it 'does not infer an empty index from a manual run without a previous inventory' do
      manual_noop('b' * 40)

      result = run_task(org.id)
      expect(result.dig('findings', 'revision_unverified')).to eq(1)
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    it 'keeps completeness open when the last manual no-op cannot be tied to the indexed revision' do
      create(:project_index_run, project_repository: repo, commit_sha: revision, symbols_added: 2, created_at: 1.day.ago)
      manual_noop('b' * 40)
      index.update!(last_indexed_commit: 'c' * 40)

      result = run_task(org.id)
      expect(result.dig('findings', 'revision_unverified')).to eq(1)
      expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
    end

    it 'stops at a subsequent full run even if it indexed zero files' do
      create(:project_index_run, project_repository: repo, commit_sha: revision, symbols_added: 2, created_at: 1.day.ago)
      index.update!(layer_1_files_total: 0, layer_1_files_done: 0)
      create(:project_index_run, project_repository: repo, commit_sha: 'b' * 40, files_count: 0, symbols_added: 0, created_at: 1.hour.ago)
      manual_noop('c' * 40)

      result = run_task(org.id)
      expect(result['uncertainties']).not_to include('incomplete_sources')
      expect(result.dig('estimate', 'overall_upper').values).to all(eq(0))
    end
  end

  it 'does not assume an empty repository when both its baseline and its symbols are absent' do
    select_target
    org.update!(code_indexing_enabled: true)
    repo = create(:project_repository, project:)
    ProjectIndex.where(project_repository_id: repo.id).delete_all

    result = run_task(org.id)
    expect(result.dig('findings', 'revision_unverified')).to eq(1)
    expect(result['uncertainties']).to include('incomplete_sources')
    expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
  end

  it 'keeps the overall cost open if a previously indexed vision has disappeared' do
    select_target
    org.update!(code_indexing_enabled: true)
    repo = create(:project_repository, project:)
    create(:project_index, project_repository: repo, status: 'ready', layer_4_status: 'ready')

    result = run_task(org.id)
    expect(result.dig('findings', 'vision_missing')).to eq(1)
    expect(result['uncertainties']).to include('incomplete_sources')
    expect(result.dig('estimate', 'overall_upper').values).to all(be_nil)
  end

  it 'distinguishes a superseded activation from the currently active return' do
    first = generation(org)
    a = transition(first)
    b = transition(generation(org), from: a)
    transition(first, from: b, restore: a)
    rows = run_task(org.id).dig('inventory', 'generations')
    expect(rows.find { |row| row['id'] == first }).to include('active_kind' => 'rollback')
  end

  it 'checks a Vertex selection locally, including quota, without constructing a transport or exchanging a token' do
    credential = create(:ai_credential, :google)
    package = create(:ai_package, jurisdiction: 'self_hosted', embedding_credential: credential,
                                  embedding_model: Lalabase::Llm::GoogleVertexProvider::DEFAULT_EMBEDDING_MODEL, embedding_dims: 768)
    org.update!(ai_enabled: true, ai_package: package, ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    fragment('One.')
    fragment('Two.')
    expect(Lalabase::Llm::GoogleVertexProvider).not_to receive(:build_service_account_credentials)
    expect(Faraday).not_to receive(:new)
    result = observe { run_task(org.id) }
    expect(result.dig('estimate', 'total', 'requests')).to eq(2)
    expect(result['blockers']).to include('quota_exhausted')
    expect(result.to_json).not_to include('lala-eu')
  end
end
