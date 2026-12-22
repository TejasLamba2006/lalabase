# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Embeddings::Preflight::Sources, :ci_guard, :aggregate_failures do
  let(:organisation) { create(:organisation, code_indexing_enabled: true) }
  let(:project) { create(:project, organisation:) }
  let(:ticket) { create(:ticket, organisation:, project:, title: 'Title only', content: nil) }
  let(:repo) { create(:project_repository, project:) }
  let(:target) { Data.define(:dims, :profile).new(768, 'v1:dimensions') }
  let(:sources) { described_class.new(organisation:, target:) }
  let(:rows) { sources.each_batch.to_a.flatten }

  before { ActsAsTenant.current_tenant = organisation }

  def fragment(owner, text, token: SecureRandom.uuid)
    create(:fragment, organisation:, fragmentable: owner, plain_text_content: text, version_token: token)
  end

  def synced_page(documentation_set, markdown_body)
    create(:documentation_page, documentation_set:, markdown_body:, git_blob_sha: Documentation::GitBlob.sha(markdown_body))
  end

  it 'starts at every registered owner, even when processed and never fragmented' do
    create(:note, organisation:, project:, embeddings_creation_flag: true)
    title = fragment(ticket, 'Title only')

    expect(rows.size).to eq(1)
    expect(sources.owners.keys).to eq(Embeddings::ContentTypes.entries.map(&:model_name))
    expect(sources.owners['Note']).to eq(repair: { missing_fragments: 1 })
    expect(sources.owners['Ticket']).to eq(ready: { current: 1 })
    expect(rows.first).to have_attributes(organisation_id: organisation.id, type: 'Fragment', id: title.id,
                                          status: :ready, source_hash: ContentEmbedding.source_hash_for('Title only'),
                                          characters: 10, bytes: 10, dims: 768, profile: 'v1:dimensions')
  end

  def verdicts
    rows.to_h { |row| [row.id, [row.status, row.reason]] }
  end

  it 'matches all nine registered owners with their local inputs, keeping version and assignment' do
    note = create(:note, organisation:, project:, content: '<strong>Note</strong>')
    post = create(:post, organisation:, ticket:, content: 'Message')
    meeting = create(:meeting, organisation:, project:, create_embeddings: true, notes: 'Notes', transcript: 'Speaking')
    analysis = create(:meeting_analysis, :published, meeting:, include_in_search: true, content: 'Decisions')
    document = create(:document, organisation:, project:)
    version = create(:document_version, organisation:, document:, plain_text_version: 'dummy content')
    document.update!(current_version: version)
    page = synced_page(create(:documentation_set, project:), '# Heading')
    file = create(:ticket_document, organisation:, ticket:, plain_text_version: 'test file content')
    attachment = create(:post_document, organisation:, post:, plain_text_version: 'test file content')

    fragment(note, 'Note')
    fragment(post, 'Message')
    fragment(ticket, 'Title only')
    fragment(meeting, 'Notes Speaking')
    fragment(analysis, 'Decisions')
    fragment(version, 'dummy content')
    fragment(page, 'Heading')
    fragment(file, 'test file content')
    fragment(attachment, 'test file content')

    expect(rows.size).to eq(9)
    expect(sources.owners.values).to all(eq(ready: { current: 1 }))
    expect(rows.map(&:assignment)).to all(include(project_id: project.id))
    expect(rows.map(&:assignment)).to include(hash_including(owner_id: version.id, document_id: document.id))
    expect(rows.map(&:assignment)).to include(hash_including(owner_id: post.id, ticket_id: ticket.id))
    expect(sources.findings[:file_storage_unverified]).to eq(3)
  end

  describe 'named inputs' do
    def judged(**only)
      only = only.transform_keys(&:to_s)
      described_class.new(organisation:, target:, only:).each_batch.to_a.flatten.index_by(&:id)
    end

    it 'judges a fragment with its whole owner and answers only for what was asked' do
      note = create(:note, organisation:, project:, content: '<strong>Note</strong>')
      wanted = fragment(note, 'Note')
      other = fragment(ticket, 'Title only')
      expect(judged(Fragment: [wanted.id])).to eq(wanted.id => rows.find { |row| row.id == wanted.id })
      expect(judged(Fragment: [other.id]).keys).to eq([other.id])
      expect(judged).to be_empty

      extra = fragment(note, 'Note')
      expect(judged(Fragment: [wanted.id]).transform_values { |row| [row.status, row.reason] })
        .to eq(wanted.id => %i[repair mixed_versions])
      extra.delete
      expect(judged(Fragment: [wanted.id]).fetch(wanted.id).status).to eq(:ready)
    end

    it 'keeps an orphan and a foreign input out without naming them ready' do
      foreign = create(:organisation)
      theirs = ActsAsTenant.with_tenant(foreign) do
        create(:fragment, organisation: foreign, plain_text_content: 'theirs', version_token: SecureRandom.uuid,
                          fragmentable: create(:note, organisation: foreign, project: create(:project, organisation: foreign)))
      end
      orphan = fragment(ticket, 'Title only')
      orphan.update_column(:fragmentable_id, SecureRandom.uuid)
      expect(judged(Fragment: [theirs.id, orphan.id]).transform_values(&:reason)).to eq(orphan.id => :orphan_fragment)
    end

    it 'checks the revision of the repositories involved and leaves findings of the whole stock out' do
      symbol = create(:code_symbol, organisation:, project_repository: repo)
      other = create(:code_symbol, organisation:, project_repository: create(:project_repository, project:))
      capability = create(:project_capability, project:)
      full = rows.index_by(&:id)
      expect(judged(CodeSymbol: [symbol.id])).to eq(symbol.id => full.fetch(symbol.id))
      expect(full.fetch(symbol.id).reason).to eq(:revision_unverified)
      expect(judged(ProjectCapability: [capability.id])).to eq(capability.id => full.fetch(capability.id))
      expect(judged(CodeSymbol: [other.id], ProjectCapability: [capability.id]).keys).to contain_exactly(other.id, capability.id)
    end
  end

  it 'keeps private comment text searchable without inheriting permission for files' do
    post = create(:post, organisation:, ticket:, is_private: true, content: 'Message')
    file = create(:post_document, organisation:, post:, plain_text_version: 'test file content')
    text = fragment(post, 'Message')
    attachment = fragment(file, 'test file content')

    expect(verdicts).to eq(text.id => %i[ready current], attachment.id => %i[excluded private_post_file])
    expect(rows.find { |row| row.id == attachment.id }.source_hash).to be_nil
  end

  it 'respects each analysis release independently from the meeting and ignores processing flags' do
    meeting = create(:meeting, organisation:, project:, notes: 'Withdrawn')
    released = create(:meeting_analysis, :published, meeting:, include_in_search: true, content: 'Answer')
    private_result = create(:meeting_analysis, meeting:, include_in_search: true)
    hidden = create(:meeting_analysis, :published, meeting:)
    [meeting, released, private_result, hidden].each { |record| fragment(record, record.plain_text_version) }

    expect(rows.count { |row| row.status == :ready }).to eq(1)
    expect(sources.owners['MeetingAnalysis']).to eq(ready: { current: 1 }, excluded: { not_released: 2 })
    expect(sources.owners['Meeting']).to eq(excluded: { opted_out: 1 })
  end

  it 'rechecks the publication scope of stored analyses, including malformed provenance' do
    meeting = create(:meeting, organisation:, project:)
    sources_by_type = [{ 'type' => 'project', 'id' => project.id }, { 'type' => 'ticket', 'id' => ticket.id },
                       { 'type' => 'meeting', 'id' => meeting.id, 'project_id' => SecureRandom.uuid }, nil]
    sources_by_type.each do |source|
      analysis = create(:meeting_analysis, :published, meeting:, include_in_search: true, content: 'Answer')
      analysis.update_column(:source_context, { 'provenance' => [source] })
      fragment(analysis, 'Answer')
    end

    expect(rows.map(&:status).tally).to eq(ready: 1, excluded: 2, unknown: 1)
    expect(sources.owners['MeetingAnalysis']).to include(unknown: { analysis_sources_unverified: 1 })
  end

  it 'refuses a stale rich-text mirror, missing Markdown, removed pages and a stale transcript' do
    note = create(:note, organisation:, project:, content: 'Now')
    note.update_columns(plain_text_version: 'Before')
    meeting = create(:meeting, organisation:, project:, notes: 'Old', create_embeddings: true)
    meeting.update_columns(transcript: 'New')
    pages = create(:documentation_set, project:)
    removed = create(:documentation_page, documentation_set: pages, removed_at: Time.current)
    create(:documentation_page, documentation_set: pages, markdown_body: nil)
    synced_page(pages, '')
    old_note = fragment(note, 'Before')
    old_meeting = fragment(meeting, 'Old')
    fragment(removed, 'Removed')

    expect(verdicts).to include(old_note.id => %i[repair stale_plain_text], old_meeting.id => %i[repair stale_plain_text])
    expect(sources.owners['DocumentationPage']).to eq(excluded: { removed: 1 }, unknown: { missing_markdown: 1 }, empty: { no_text: 1 })
    expect(rows.size).to eq(3)
  end

  describe 'documentation mirrors' do
    let(:revision) { 'a' * 40 }
    let(:pages) { create(:documentation_set, project:, sync_status: 'ready', last_synced_commit: revision, last_synced_at: Time.current) }

    it 'checks active pages against the stored blob even when the fragments match the damaged Markdown' do
      cleared = synced_page(pages, '# Original')
      cleared.update_column(:markdown_body, '')
      edited = synced_page(pages, '# Original')
      edited.update_column(:markdown_body, '# Edited')
      stale = fragment(edited, 'Edited')
      verified = fragment(synced_page(pages, "# Café\n"), 'Café')
      synced_page(pages, '')

      expect(verdicts).to eq(stale.id => %i[unknown markdown_unverified], verified.id => %i[ready current])
      expect(rows.find { |row| row.id == stale.id }.source_hash).to be_nil
      expect(sources.owners['DocumentationPage']).to eq(unknown: { markdown_unverified: 2 }, ready: { current: 1 }, empty: { no_text: 1 })
    end

    it 'finds the loss of the last page even after a later sync attempt failed' do
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 1, created_at: 1.day.ago)
      synced_page(pages, '# Lost').delete
      pages.update!(sync_status: 'failed')
      create(:documentation_sync_run, documentation_set: pages, status: 'failed', error_class: 'repo_unreachable')

      expect(rows).to be_empty
      expect(sources.owners['DocumentationPage']).to be_empty
      expect(sources.findings[:page_count_mismatch]).to eq(1)
      expect(sources.findings[:page_count_unverified]).to eq(0)
    end

    it 'keeps a verified page when the latest successful count disagrees and that run lacks a commit' do
      organisation.update!(code_indexing_enabled: false)
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 1, created_at: 2.days.ago)
      create(:documentation_sync_run, documentation_set: pages, commit_sha: nil, pages_synced: 2, created_at: 1.day.ago)
      pages.update!(sync_status: 'failed')
      create(:documentation_sync_run, documentation_set: pages, status: 'failed', error_class: 'repo_unreachable')
      verified = fragment(synced_page(pages, '# Current'), 'Current')

      expect(verdicts).to eq(verified.id => %i[ready current])
      expect(sources.findings).to eq(page_count_unverified: 1)
    end

    it 'keeps opposite count discrepancies separate when the set or both sides lack a commit' do
      pages.update!(last_synced_commit: nil)
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 1)
      create(:documentation_page, documentation_set: pages, removed_at: Time.current)
      extra = create(:documentation_set, project:, sync_status: 'ready', last_synced_at: Time.current)
      create(:documentation_sync_run, documentation_set: extra, commit_sha: nil, pages_synced: 0)
      synced_page(extra, '')
      other = create(:organisation)
      ActsAsTenant.with_tenant(other) do
        foreign = create(:documentation_set, project: create(:project, organisation: other), sync_status: 'ready')
        create(:documentation_sync_run, documentation_set: foreign, commit_sha: nil, pages_synced: 1)
      end

      expect(rows).to be_empty
      expect(sources.findings[:page_count_unverified]).to eq(2)
      expect(sources.findings[:page_count_mismatch]).to eq(0)
    end

    it 'accepts never-synced sets and empty imports with or without a commit after an earlier discrepancy' do
      create(:documentation_set, project:)
      create(:documentation_sync_run, documentation_set: pages, commit_sha: nil, pages_synced: 1, created_at: 1.day.ago)
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 0)
      empty = create(:documentation_set, project:, sync_status: 'ready', last_synced_at: Time.current)
      create(:documentation_sync_run, documentation_set: empty, commit_sha: revision, pages_synced: 1, created_at: 1.day.ago)
      create(:documentation_sync_run, documentation_set: empty, commit_sha: nil, pages_synced: 0)

      expect(rows).to be_empty
      expect(sources.findings[:page_count_unverified]).to eq(0)
      expect(sources.findings[:page_count_mismatch]).to eq(0)
    end

    it 'compares sets separately and counts only active pages from the selected organisation' do
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 1)
      create(:documentation_page, documentation_set: pages, removed_at: Time.current)
      extra = create(:documentation_set, project:, sync_status: 'ready', last_synced_commit: revision)
      create(:documentation_sync_run, documentation_set: extra, commit_sha: revision, pages_synced: 0)
      synced_page(extra, '')
      other = create(:organisation)
      ActsAsTenant.with_tenant(other) do
        foreign = create(:documentation_set, project: create(:project, organisation: other), last_synced_commit: revision)
        create(:documentation_sync_run, documentation_set: foreign, commit_sha: revision, pages_synced: 1)
        synced_page(foreign, '').update_column(:documentation_set_id, pages.id)
      end

      expect(rows).to be_empty
      expect(sources.owners['DocumentationPage']).to eq(excluded: { removed: 1 }, empty: { no_text: 1 })
      expect(sources.findings[:page_count_mismatch]).to eq(2)
    end

    it 'does not carry an older revision’s page count past a successful empty sync' do
      create(:documentation_sync_run, documentation_set: pages, commit_sha: 'b' * 40, pages_synced: 1, created_at: 1.day.ago)
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 0)

      expect(rows).to be_empty
      expect(sources.findings[:page_count_unverified]).to eq(0)
      expect(sources.findings[:page_count_mismatch]).to eq(0)
    end

    it 'uses only the most recent successful sync for the recorded revision' do
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 2, created_at: 2.days.ago)
      create(:documentation_sync_run, documentation_set: pages, commit_sha: revision, pages_synced: 1, pages_removed: 1, created_at: 1.day.ago)
      synced_page(pages, '')
      create(:documentation_page, documentation_set: pages, removed_at: Time.current)
      other = create(:documentation_set, project:, sync_status: 'ready', last_synced_commit: revision)
      create(:documentation_sync_run, documentation_set: other, commit_sha: 'b' * 40, pages_synced: 1)

      expect(rows).to be_empty
      expect(sources.findings[:page_count_mismatch]).to eq(0)
    end
  end

  it 'does not resolve signed attachment references when checking a rich-text body' do
    note = create(:note, organisation:, project:)
    note.rich_text_content.update_columns(body: '<action-text-attachment sgid="unresolved"></action-text-attachment>')
    fragment(note, 'Old')
    expect(ActionText::Attachable).not_to receive(:from_node)
    expect(rows.map(&:status)).to eq([:unknown])
    expect(sources.owners['Note']).to eq(unknown: { embedded_reference: 1 })
  end

  it 'distinguishes stale, missing, mixed and blank tokens, duplicate chunks and splitter losses' do
    sentence = "#{'word ' * 200}end."
    text = "#{sentence} #{sentence}"
    duplicate = create(:meeting, organisation:, project:, notes: text, create_embeddings: true)
    mixed = create(:meeting, organisation:, project:, notes: text, create_embeddings: true)
    missing = create(:meeting, organisation:, project:, notes: text, create_embeddings: true)
    stale = create(:meeting, organisation:, project:, notes: 'New', create_embeddings: true)
    invalid = create(:meeting, organisation:, project:, notes: 'One', create_embeddings: true)
    tail = create(:meeting, organisation:, project:, notes: 'One. Two', create_embeddings: true)
    oversize = create(:meeting, organisation:, project:, notes: 'word ' * 400, create_embeddings: true)
    2.times { fragment(duplicate, sentence, token: 'same') }
    2.times { fragment(mixed, sentence) }
    fragment(missing, sentence)
    fragment(stale, 'Old')
    fragment(invalid, 'One').update_columns(version_token: ' ')
    fragment(tail, 'One.')
    fragment(oversize, '')

    expect(rows.map(&:status).tally).to eq(ready: 2, repair: 7)
    expect(sources.owners['Meeting']).to eq(ready: { current: 1 },
                                            repair: { mixed_versions: 1, missing_fragments: 1, stale_fragments: 1,
                                                      invalid_version: 1, splitter_loss: 1, empty_fragment: 1 })
  end

  it 'counts how often a part occurs' do
    first, second = %w[one two].map { |word| "#{"#{word} " * 200}end." }
    uneven = create(:meeting, organisation:, project:, notes: "#{first} #{first} #{second}", create_embeddings: true)
    [first, second, second].each { |part| fragment(uneven, part, token: 'same') }

    expect(rows.map(&:reason)).to eq(%i[stale_fragments] * 3)
  end

  it 'accepts current fragments when the splitter drops only punctuation, quotes or brackets' do
    text = '...Er sagte „Ja.“ Wir prüfen das... Ergebnis folgt?! (Siehe oben.)'
    meeting = create(:meeting, organisation:, project:, notes: text, create_embeddings: true)
    parts = TextProcessingService.new(meeting.reload.plain_text_version).split_text_into_fragments
    parts.each { |part| fragment(meeting, part, token: 'same') }

    expect(rows.map(&:status)).to eq([:ready])
    expect(sources.owners['Meeting']).to eq(ready: { current: 1 })
  end

  it 'distinguishes file status and document head before using any surviving text' do
    document = create(:document, organisation:, project:)
    previous = create(:document_version, organisation:, document:, plain_text_version: 'dummy content')
    current = create(:document_version, organisation:, document:, plain_text_version: 'stale')
    document.update!(current_version: current)
    fragment(previous, 'dummy content')
    fragment(current, 'stale')
    create(:document, organisation:, project:)
    create(:ticket_document, organisation:, ticket:, plain_text_version: nil)
    create(:ticket_document, :with_pdf, organisation:, ticket:, plain_text_version: '')
    create(:ticket_document, :with_png, organisation:, ticket:)
    create(:ticket_document, :with_pdf, organisation:, ticket:, plain_text_version: 'unverified')
    disconnected = create(:ticket_document, organisation:, ticket:, plain_text_version: 'test file content')
    disconnected.ticket_document_file_attachment.delete
    fragment(disconnected, 'test file content')

    expect(rows.map(&:status).tally).to eq(excluded: 1, unknown: 2)
    expect(sources.owners['DocumentVersion']).to eq(excluded: { old_version: 1 }, unknown: { file_text_unverified: 1 })
    expect(sources.owners['TicketDocument']).to eq(repair: { unavailable: 1 }, empty: { empty_file: 1, unsupported: 1 },
                                                   unknown: { file_text_unverified: 1, missing_file: 1 })
    expect(sources.findings[:document_head_missing]).to eq(1)
  end

  it 'checks blank plain text against the original checksum before declaring a file empty' do
    create(:ticket_document, organisation:, ticket:, plain_text_version: '')
    create(:ticket_document, organisation:, ticket:, plain_text_version: '  ')

    expect(rows).to be_empty
    expect(sources.owners['TicketDocument']).to eq(unknown: { file_text_unverified: 2 })
  end

  it 'flags stale fragments on empty and unsupported files while retaining both file statuses' do
    blank = create(:ticket_document, :with_pdf, organisation:, ticket:, plain_text_version: '')
    unsupported = create(:ticket_document, :with_png, organisation:, ticket:)
    fragment(blank, 'Old text')
    fragment(unsupported, 'Other old text')

    expect(rows.map(&:reason)).to eq(%i[stale_fragments stale_fragments])
    expect(sources.owners['TicketDocument']).to eq(repair: { stale_fragments: 2 })
    expect(sources.findings).to include(empty_file: 1, unsupported: 1)
  end

  it 'rejects broken tenant, project and parent links and counts only local orphans' do
    other = create(:organisation)
    foreign = ActsAsTenant.with_tenant(other) do
      elsewhere = create(:project, organisation: other)
      note = create(:note, organisation: other, project: elsewhere)
      create(:fragment, organisation: other, fragmentable: note)
      note
    end
    drifted = create(:note, organisation:, project:)
    drifted.update_columns(project_id: foreign.project_id)
    fragment(drifted, 'Test Content')
    fragment(ticket, 'Title only')
    ticket.update_columns(parent_id: create(:ticket, organisation:, project: create(:project, organisation:)).id)
    orphan = fragment(drifted, 'Old')
    orphan.update_columns(fragmentable_id: foreign.id)
    unknown = fragment(drifted, 'Unknown')
    unknown.update_columns(fragmentable_type: 'LegacySource')

    ActsAsTenant.with_tenant(other) do
      expect(rows.size).to eq(4)
      expect(rows.map(&:reason).tally).to eq(invalid_parent: 2, orphan_fragment: 1, unknown_owner: 1)
      expect(rows.map(&:status).uniq).to eq([:unknown])
      expect(ActsAsTenant.current_tenant).to eq(other)
    end
  end

  it 'reads local signatures and edited text exactly, marking missing inputs and an uncertain revision' do
    create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'a' * 40)
    signature = create(:code_symbol, project_repository: repo, signature: "def façade(x)\n ")
    create(:code_symbol, project_repository: repo, signature: nil)
    create(:code_symbol, project_repository: create(:project_repository, project:))
    edited = create(:project_capability, project:, description: 'Edited locally.', auto_generated: false)
    vision = create(:project_layer4_vision, project:, content: 'Description')
    create(:project_capability, project:).update_columns(description: '')
    create(:project_layer4_vision, project: create(:project, organisation:)).update_columns(content: ' ')

    expect(rows.map(&:reason).tally).to eq(current: 3, missing_signature: 1, revision_unverified: 1, missing_project_text: 2)
    expect(rows.select { |row| row.status == :ready }.to_h { |row| [row.id, row.source_hash] }).to eq(
      signature.id => ContentEmbedding.source_hash_for(signature.signature),
      edited.id => ContentEmbedding.source_hash_for(edited.description),
      vision.id => ContentEmbedding.source_hash_for(vision.content)
    )
    expect(sources.findings[:edited_project_text]).to eq(1)
  end

  it 'treats a successful delta as a lower bound and ignores totals for other revisions' do
    sha = 'a' * 40
    create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: sha)
    create(:project_index_run, project_repository: repo, commit_sha: sha, symbols_added: 5, created_at: 1.day.ago)
    create(:project_index_run, project_repository: repo, commit_sha: sha, symbols_added: 1, incremental: true)
    create(:code_symbol, project_repository: repo)
    create(:code_symbol, project_repository: repo)
    second = create(:project_repository, project:)
    create(:project_index, project_repository: second, status: 'ready', layer_1_status: 'ready', last_indexed_commit: sha)
    create(:project_index_run, project_repository: second, commit_sha: 'b' * 40, symbols_added: 3)

    expect(rows.size).to eq(2)
    expect(rows.map(&:status)).to eq(%i[ready ready])
    expect(sources.findings[:symbol_count_mismatch]).to eq(0)
    expect(sources.findings).to eq(symbol_count_unverified: 2)
  end

  it 'counts a missing vision once across repositories and accepts a local vision' do
    create(:project_index, project_repository: repo, layer_4_status: 'ready')
    create(:project_index, project_repository: create(:project_repository, project:), layer_4_status: 'ready')
    another = create(:project, organisation:)
    create(:project_index, project_repository: create(:project_repository, project: another), layer_4_status: 'ready')
    create(:project_layer4_vision, project: another)

    expect(rows.size).to eq(1)
    expect(sources.findings[:vision_missing]).to eq(1)
  end

  it 'excludes all code inputs once code indexing is withdrawn and still counts local content without a target' do
    organisation.update!(code_indexing_enabled: false)
    create(:code_symbol, project_repository: repo)
    create(:project_layer4_vision, project:)
    create(:project_capability, project:)
    fragment(ticket, 'Title only')
    records = described_class.new(organisation:, target: nil).each_batch.to_a.flatten

    expect(records.map(&:reason).tally).to eq(current: 1, code_disabled: 3)
    expect(records.map(&:dims).uniq).to eq([nil])
  end

  it 'counts opt-outs and absent inputs across all owner kinds without a single fragment' do
    create(:note, organisation:, project:, create_embeddings: nil)
    post = create(:post, organisation:, ticket:, create_embeddings: false)
    meeting = create(:meeting, organisation:, project:, create_embeddings: true)
    create(:meeting_analysis, :published, meeting:, include_in_search: true)
    document = create(:document, organisation:, project:)
    version = create(:document_version, organisation:, document:, create_embeddings: false)
    document.update!(current_version: version)
    create(:ticket_document, organisation:, ticket:, create_embeddings: false)
    create(:post_document, organisation:, post:, create_embeddings: false)
    synced_page(create(:documentation_set, project:), '# Test Page')

    expect(rows).to be_empty
    expect(sources.owners.values).to all(be_present)
    expect(sources.owners.values.tally).to eq({ { excluded: { opted_out: 1 } } => 5, { repair: { missing_fragments: 1 } } => 3,
                                                { empty: { no_text: 1 } } => 1 })
  end

  it 'will not reassign an old version when the document head points to a different document' do
    document = create(:document, organisation:, project:)
    another = create(:document, organisation:, project:)
    here = create(:document_version, organisation:, document:, plain_text_version: 'dummy content')
    elsewhere = create(:document_version, organisation:, document: another, plain_text_version: 'dummy content')
    another.update!(current_version: elsewhere)
    document.update_columns(current_version_id: elsewhere.id)
    old = fragment(here, 'dummy content')
    current = fragment(elsewhere, 'dummy content')

    expect(verdicts).to eq(old.id => %i[unknown invalid_parent], current.id => %i[ready current])
    expect(sources.findings[:document_head_missing]).to eq(1)
  end

  it 'treats a version with ambiguous file links as unknown without choosing one' do
    first = create(:ticket_document, organisation:, ticket:, plain_text_version: 'test file content')
    other = create(:ticket_document, organisation:, ticket:)
    ActiveStorage::Attachment.insert_all!([{ record_type: 'TicketDocument', record_id: first.id, name: 'ticket_document_file',
                                             blob_id: other.ticket_document_file_attachment.blob_id, created_at: Time.current }])
    part = fragment(first, 'test file content')

    expect(verdicts).to eq(part.id => %i[unknown missing_file])
  end

  it 'propagates a broken ticket lineage to comments and files and terminates on cycles' do
    parent = create(:ticket, organisation:, project:)
    child = create(:ticket, organisation:, project:, parent:)
    ticket.update_columns(parent_id: child.id)
    parent.update_columns(parent_id: ticket.id)
    post = create(:post, organisation:, ticket:)
    file = create(:post_document, organisation:, post:, plain_text_version: 'test file content')
    fragment(post, 'Post Inhalt')
    fragment(file, 'test file content')

    expect(rows.map(&:reason)).to eq(%i[invalid_parent invalid_parent])
    expect(sources.owners['Ticket']).to eq(unknown: { invalid_parent: 3 })
  end

  it 'rejects a document with no head, an attachment with no public parent and a missing project index' do
    document = create(:document, organisation:, project:)
    version = create(:document_version, organisation:, document:, plain_text_version: 'dummy content')
    fragment(version, 'dummy content')
    post = create(:post, organisation:, ticket:)
    file = create(:post_document, organisation:, post:, plain_text_version: 'test file content')
    file.update_columns(post_id: SecureRandom.uuid)
    fragment(file, 'test file content')
    create(:code_symbol, project_repository: repo)
    ProjectIndex.where(project_repository_id: repo.id).delete_all

    expect(rows.map(&:reason).tally).to eq(invalid_parent: 2, revision_unverified: 1)
    expect(sources.findings[:document_head_missing]).to eq(1)
  end

  it 'prevents a foreign parent at each project source and documentation set' do
    other = create(:organisation)
    foreign = ActsAsTenant.with_tenant(other) { create(:project_repository, project: create(:project, organisation: other)) }
    local = create(:documentation_set, project:)
    page = create(:documentation_page, documentation_set: local)
    local.update_columns(project_repository_id: foreign.id)
    fragment(page, 'Test Page')
    create(:code_symbol, project_repository: repo).update_columns(project_repository_id: foreign.id)
    create(:project_layer4_vision, project:).update_columns(project_id: foreign.project_id)
    create(:project_capability, project:).update_columns(project_id: foreign.project_id)

    expect(rows.map(&:reason).tally).to eq(invalid_parent: 4)
    expect(rows.map(&:assignment)).to all(include(project_id: nil).or(include(project_id: project.id)))
  end
end
