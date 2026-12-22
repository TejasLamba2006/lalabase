# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# Every way the application takes a source away or changes it, through the code
# that really does it, with somebody taking part for two generations at once.
RSpec.describe Embeddings::SourceChanges, :chat_wire, :ci_guard do
  include_context 'generation data'

  around { |example| with_test_queue_adapter { example.run } }

  let(:generations) { [generation(org), generation(org, embedding_model: 'second')] }
  let(:looked_at) { [] }
  let(:unchanged) { [] }
  let(:participant) do
    seen = looked_at
    same = unchanged
    Class.new(Embeddings::Lifecycle::Participant) do
      define_method(:deliver) do |organisation_id, sources, again:|
        sources.each { |type, ids| seen << [organisation_id, type, ids.sort] }
        again.each { |type, ids| same << [organisation_id, type, ids.sort] }
      end
    end.new(authority:)
  end

  let(:ticket) { create(:ticket, organisation: org, project:, content: nil) }
  let(:post) { create(:post, organisation: org, ticket:, user: admin, content: 'Words') }
  let(:post_file) { create(:post_document, organisation: org, post:, plain_text_version: 'File') }
  let(:ticket_file) { create(:ticket_document, organisation: org, ticket:, plain_text_version: 'File') }
  let(:note) { create(:note, organisation: org, project:, create_embeddings: true) }
  let(:meeting) { create(:meeting, organisation: org, project:, creator: admin, create_embeddings: true) }
  let(:analysis) { create(:meeting_analysis, :published, meeting:, include_in_search: true) }
  let(:document) { create(:document, organisation: org, project:) }
  let(:version) { create(:document_version, organisation: org, document:, plain_text_version: 'File').tap { |row| document.update!(current_version: row) } }
  let(:repo) { create(:project_repository, project:) }
  let(:set) { create(:documentation_set, project:, project_repository: repo) }
  let(:page) { create(:documentation_page, documentation_set: set) }
  let(:elsewhere) { create(:project, organisation: org) }

  def described = Embeddings::SourceChanges

  # The input of a record in both generations and in the standard index.
  def indexed(record)
    input = Embeddings::OrganisationReindexer::TARGETS.pluck(:model).include?(record.class.name) ? record : fragment_of(record)
    generations.each { |id| store_vector(input, direction(0, dims: 768), generation_id: id) }
    create(:content_embedding, organisation: org, embeddable: input)
    input
  end

  # Vectors in the generations and rows in the standard index, per input.
  def left(*inputs)
    ids = inputs.map(&:id)
    vectors = db.select_rows("SELECT embeddable_id, COUNT(*) FROM embedding_vectors WHERE embeddable_id IN (#{ids.map { |id| db.quote(id) }.join(', ')}) GROUP BY 1").to_h
    standard = ContentEmbedding.where(embeddable_id: ids).group(:embeddable_id).count
    next_operation
    ids.map { |id| [vectors.fetch(id, 0), standard.fetch(id, 0)] }
  end

  def taking_part(&)
    next_operation
    described.with(participant, &)
  end

  def looked_at_types = looked_at.map(&:second).uniq

  # What is taken away is gone everywhere, and what stands beside it stays.
  def expect_gone(*inputs, standard: 0, &)
    beside = indexed(create(:note, organisation: org, project: elsewhere, create_embeddings: true))
    expect(left(*inputs)).to all(eq([2, 1]))
    taking_part(&)
    expect(left(*inputs)).to all(eq([0, standard]))
    expect(left(beside)).to eq([[2, 1]])
  end

  def run(actor, **)
    result = actor.call(**)
    raise "refused: #{result.errors.inspect}" unless result.success?
  end

  describe 'without anybody taking part' do
    it 'writes what was always written, not one statement more' do
      statements = lambda do
        capture_sql do
          note.update!(title: 'Other')
          Note.where(id: note.id).update_all(create_embeddings: false)
          create(:fragment, organisation: org, fragmentable: note)
          note.reload.destroy!
        end
      end
      expect(statements.call.grep(/embedding_vectors|pg_advisory/)).to be_empty
      expect(described.current).to be_nil
    end

    # As Rails leaves it: the loaded rows are read again after the write. The
    # same rows are loaded once per write on purpose.
    it 'leaves an association that was loaded to be read again after update_all, touch_all and update_counters' do
      notes = project.notes
      writes = [->(rows) { rows.update_all(title: 'Other') }, ->(rows) { rows.touch_all }, ->(rows) { rows.update_counters(lock_version: 1) }]
      note
      Prosopite.pause do
        writes.each do |write|
          notes.load
          write.call(notes)
          expect(notes).not_to be_loaded
        end
        expect(notes.map(&:title)).to eq(['Other'])
      end
    end
  end

  describe 'through the actors' do
    before { membership }

    it 'withdraws the files of a comment that becomes private, and keeps the comment itself' do
      file = indexed(post_file)
      words = indexed(post)
      expect_gone(file) { run(Actors::SavePost, ticket:, params: { is_private: true }, current_user: admin, id: post.id) }
      expect(left(words)).to eq([[2, 1]])
    end

    it 'withdraws the old text of a comment and has it looked at again' do
      words = indexed(post)
      expect_gone(words, standard: 1) { run(Actors::SavePost, ticket:, params: { content: 'Other words' }, current_user: admin, id: post.id) }
      expect(looked_at).to include([org.id, 'Post', [post.id]])
    end

    it 'withdraws a deleted comment with its files' do
      expect_gone(indexed(post), indexed(post_file)) { run(Actors::DestroyPost, id: post.id) }
    end

    it 'withdraws a note that is taken out of the index' do
      expect_gone(indexed(note)) { run(Actors::SaveNote, project:, params: { create_embeddings: false }, current_user: admin, id: note.id) }
    end

    it 'withdraws a meeting that is taken out of the index, and leaves its analysis' do
      told = indexed(analysis)
      expect_gone(indexed(meeting)) do
        run(Actors::SaveMeeting, project:, params: { create_embeddings: false }, current_user: admin, id: meeting.id)
      end
      expect(left(told)).to eq([[2, 1]])
    end

    it 'withdraws an analysis that is no longer published' do
      expect_gone(indexed(analysis)) { run(Actors::SaveMeetingAnalysis, meeting:, params: { is_private: true }, current_user: admin, id: analysis.id) }
    end

    it 'has a moved meeting and its analysis looked at again' do
      inputs = [indexed(meeting), indexed(analysis)]
      expect_gone(*inputs, standard: 1) { run(Actors::MoveMeeting, meeting:, target_project: elsewhere, current_user: admin) }
      expect(looked_at).to include([org.id, 'Meeting', [meeting.id]], [org.id, 'MeetingAnalysis', [analysis.id]])
    end

    it 'has a moved ticket looked at again with its comments and all files' do
      inputs = [ticket, post, post_file, ticket_file].map { |owner| indexed(owner) }
      expect_gone(*inputs, standard: 1) { Tickets::Mover.call(ticket:, target_project: elsewhere, current_user: admin) }
      expect(looked_at_types).to contain_exactly('Ticket', 'Post', 'PostDocument', 'TicketDocument')
    end

    it 'withdraws the version of a document that a new one takes over from' do
      upload = Rack::Test::UploadedFile.new(StringIO.new('New'), 'text/plain', original_filename: 'new.txt')
      old = indexed(version)
      expect_gone(old, standard: 1) do
        run(Actors::SaveDocumentVersion, document:, params: { 'title' => 'Next', 'document_version_file' => upload }, current_user: admin)
      end
    end
  end

  # No actor opens these transactions: the row of the source is locked in them
  # before anything is written.
  describe 'a row that is locked before it is written' do
    # What the block locks, in order: the organisation first, then the row.
    def first_locks(&)
      locks = capture_sql { taking_part(&) }.filter_map do |statement|
        next :organisation if statement.include?('pg_advisory_xact_lock_shared')

        statement[/FROM "(\w+)".*FOR UPDATE/m, 1]&.to_sym
      end
      locks.first(2)
    end

    it 'waits for the organisation first, at a meeting' do
      meeting
      expect(first_locks { Meeting.transaction { meeting.lock_in_project!(project.id) } }).to eq(%i[organisation meetings])
    end

    # What a job stores about the suggested tickets of a meeting.
    { 'its suggestions' => ->(meeting) { Meetings::TicketSuggestionService.new(meeting:).send(:persist_run, []) },
      'no suggestion' => ->(meeting) { Meetings::TicketSuggestionService.new(meeting:).send(:persist_no_source) },
      'an error' => ->(meeting) { Meetings::TicketSuggestionService.new(meeting:).send(:record_error, 'words') },
      'that it was given up' => ->(meeting) { Meetings::TicketSuggestionJob.new.send(:clear_abandoned_flag, meeting) },
      'a run that failed' => lambda do |meeting|
        MeetingTicketSuggestionRun.create!(meeting:, organisation: meeting.organisation, project_id: meeting.project_id, meeting_title: 'T',
                                           project_title: 'P', job_id: SecureRandom.uuid, status: :running).mark_failed!
      end }.each do |name, step|
      it "waits for the organisation first, at a meeting that is told #{name}" do
        meeting.update!(suggestions_creation_flag: true)
        expect(first_locks { step.call(meeting) }).to eq(%i[organisation meetings])
      end
    end

    it 'waits for the organisation first, at every kind of source and what it hangs on' do
      [ticket, post, post_file, ticket_file, note, meeting, analysis, version, document, page, set, repo, project].each do |row|
        table = row.class.table_name.to_sym
        expect([table, first_locks { row.with_lock { nil } }]).to eq([table, [:organisation, table]])
      end
    end

    it 'waits for the organisation first, at the title of a ticket' do
      change = Tickets::Change.parse({ title: 'By the rule' }, actor: admin)
      ticket
      expect(first_locks { expect(change.write(ticket:, project:)).to be_written }).to eq(%i[organisation tickets])
    end

    describe 'over a token', type: :request do
      let(:token) { create(:personal_access_token, user: admin, organisations: [org], read_only: false) }

      it 'waits for the organisation first, at a ticket' do
        headers = { 'Authorization' => "Bearer #{token.token}" }
        ticket
        locks = first_locks { patch "/api/v1/tickets/#{ticket.id}", params: { ticket: { assignee_ids: [] } }, headers:, as: :json }
        expect(response).to have_http_status(:ok)
        expect(locks).to eq(%i[organisation tickets])
      end
    end
  end

  describe 'through the documentation' do
    it 'withdraws the pages a sync no longer finds' do
      kept = indexed(create(:documentation_page, documentation_set: set))
      gone = indexed(page)
      expect_gone(gone) { DocumentationSyncJob.new.send(:mark_missing_removed, set, [kept.fragmentable.path]) }
      expect(page.reload.removed_at).to be_present
      expect(left(kept)).to eq([[2, 1]])
    end

    it 'withdraws a page whose text changed' do
      expect_gone(indexed(page), standard: 1) { page.update!(markdown_body: '# Other', git_blob_sha: Documentation::GitBlob.sha('# Other')) }
      expect(looked_at).to eq([[org.id, 'DocumentationPage', [page.id]]])
    end

    it 'withdraws a deleted set with all its pages' do
      pages = [page, create(:documentation_page, documentation_set: set)].map { |row| indexed(row) }
      expect_gone(*pages) { set.destroy! }
    end
  end

  describe 'through the repository and the project' do
    let(:symbol) { create(:code_symbol, project_repository: repo, signature: 'def one') }
    let(:capability) { create(:project_capability, project:, description: 'Can do') }
    let(:vision) { create(:project_layer4_vision, project:) }

    it 'withdraws the symbols of a repository that goes, and leaves the texts of the project' do
      kept = indexed(capability)
      expect_gone(indexed(symbol), indexed(page)) { repo.destroy! }
      expect(left(kept)).to eq([[2, 1]])
    end

    [%i[note capability vision symbol], %i[ticket], %i[page], %i[meeting analysis]].each do |kinds|
      it "withdraws #{kinds.to_sentence} with the project" do
        expect_gone(*kinds.map { |kind| indexed(public_send(kind)) }) { project.destroy! }
      end
    end

    it 'reaches every kind of source from the project down' do
      below = described::Tree.below('Project', Project.where(id: project.id), org.id)
      expect(below.map(&:first).uniq).to match_array(described::Tree::NODES.keys - %w[Project Fragment])
    end

    # A project that holds a document cannot be deleted today.
    it 'keeps everything of a project the database does not let go' do
      inputs = [note, version].map { |row| indexed(row) }
      taking_part { expect { project.destroy! }.to raise_error(ActiveRecord::InvalidForeignKey) }
      expect(left(*inputs)).to all(eq([2, 1]))
    end

    it 'has a new text of a capability looked at again' do
      expect_gone(indexed(capability), standard: 1) { capability.update!(description: 'Can do more') }
      expect(looked_at).to eq([[org.id, 'ProjectCapability', [capability.id]]])
    end
  end

  describe 'through writes that run no callback' do
    it 'answers delete_all, delete and delete_by' do
      parts = [note, ticket, post].map { |owner| indexed(owner) }
      expect_gone(*parts) do
        Fragment.where(id: parts.first.id).delete_all
        parts.second.delete
        Fragment.delete_by(id: parts.third.id)
      end
    end

    it 'answers update_all with a hash, with SQL and on a single record' do
      parts = [meeting, note, page].map { |owner| indexed(owner) }
      expect_gone(*parts) do
        Meeting.where(id: meeting.id).update_all(create_embeddings: false)
        Note.where(id: note.id).update_all('create_embeddings = NOT create_embeddings')
        page.update_columns(removed_at: Time.current)
      end
    end

    it 'answers update_all called on an association itself' do
      part = indexed(note)
      expect_gone(part) { project.notes.update_all(create_embeddings: false) }
      expect(note.reload.create_embeddings).to be(false)
    end

    # As the maintenance of the references inside a text writes it.
    it 'answers a formatted text that is written straight into its column' do
      part = indexed(note)
      expect_gone(part, standard: 1) { note.content.update_column(:body, '<div>Other words</div>') }
      expect(looked_at).to eq([[org.id, 'Note', [note.id]]])
    end

    it 'leaves everything alone when a column says nothing about the input' do
      part = indexed(note)
      taking_part do
        note.content.update_columns(updated_at: 1.day.ago)
        Note.where(id: note.id).update_all(updated_at: 1.day.ago)
        note.reload.update_columns(embeddings_creation_flag: true)
        note.touch
        note.update!(title: 'Other')
      end
      expect(left(part)).to eq([[2, 1]])
      expect(looked_at).to be_empty
    end

    it 'answers an upsert of a row that was there' do
      symbol = create(:code_symbol, project_repository: repo, signature: 'def one')
      row = symbol.attributes.except('embedding').merge('signature' => 'def two')
      expect_gone(indexed(symbol), standard: 1) { CodeSymbol.upsert_all([row], unique_by: :id) }
      expect(looked_at).to eq([[org.id, 'CodeSymbol', [symbol.id]]])
    end

    it 'tells of inserted symbols, and the answer of the insert still names what was asked for' do
      rows = %w[one two].map { |name| build(:code_symbol, project_repository: repo, name:, signature: "def #{name}").attributes.except('id', 'embedding', 'created_at', 'updated_at') }
      answer = taking_part { CodeSymbol.insert_all(rows, returning: %w[name]) }
      expect(answer.pluck('name')).to match_array(%w[one two])
      expect(looked_at).to eq([[org.id, 'CodeSymbol', CodeSymbol.ids.sort]])
    end

    it 'answers IndexEverything without starting a search for the old rows' do
      opted_out = create(:note, organisation: org, project:, create_embeddings: false)
      part = indexed(opted_out)
      taking_part { Indexing::IndexEverything.call(organisation: org) }
      expect(opted_out.reload.create_embeddings).to be(true)
      expect(left(part)).to eq([[2, 1]])
      expect(looked_at).to eq([[org.id, 'Note', [opted_out.id]]])
    end
  end

  describe 'what is let into the index' do
    it 'tells of a new record, and leaves its fragments to the work on it' do
      taking_part { fragment_of(note) }
      expect(looked_at).to eq([[org.id, 'Note', [note.id]]])
    end

    it 'tells of a record that is opened, and withdraws nothing for it' do
      analysis.update!(is_private: true)
      part = indexed(analysis)
      taking_part { analysis.update!(is_private: false) }
      expect(left(part)).to eq([[2, 1]])
      expect(looked_at).to eq([[org.id, 'MeetingAnalysis', [analysis.id]]])
    end

    it 'tells of the files below a comment that is opened' do
      post.update!(is_private: true, visible_to_user_id: admin.id)
      post_file
      taking_part { post.update!(is_private: false, visible_to_user_id: nil) }
      expect(looked_at).to eq([[org.id, 'PostDocument', [post_file.id]]])
    end

    it 'says nothing about a change that lets nobody in' do
      page
      analysis
      taking_part { analysis.update!(include_in_search: false) }
      taking_part { page.update!(removed_at: Time.current) }
      expect(looked_at).to eq([])
      taking_part { page.update!(removed_at: nil) }
      expect(looked_at).to eq([[org.id, 'DocumentationPage', [page.id]]])
    end
  end

  describe 'through the tables of a text and a file' do
    it 'withdraws the text of a ticket when its description changes' do
      expect_gone(indexed(ticket), standard: 1) { ticket.update!(content: '<p>Other</p>') }
      expect(looked_at).to include([org.id, 'Ticket', [ticket.id]])
    end

    it 'withdraws the text of a file that is replaced' do
      expect_gone(indexed(ticket_file), standard: 1) do
        ticket_file.ticket_document_file.attach(io: StringIO.new('Other'), filename: 'other.txt', content_type: 'text/plain')
      end
    end

    it 'withdraws the files of a comment that becomes private in any other way as well' do
      [->(row) { row.update!(is_private: true) }, ->(row) { Post.where(id: row.id).update_all(is_private: true) }, ->(row) { row.update_columns(is_private: true) }]
        .each do |change|
          words = create(:post, organisation: org, ticket:, user: admin, content: 'Words', visible_to_user: admin)
          file = indexed(create(:post_document, organisation: org, post: words, plain_text_version: 'File'))
          indexed(words)
          taking_part { change.call(words) }
          expect([left(file), left(words.fragments.sole)]).to eq([[[0, 0]], [[2, 1]]])
        end
    end

    it 'withdraws the text of a file that is taken off' do
      expect_gone(indexed(ticket_file), standard: 1) { ticket_file.ticket_document_file.purge }
    end
  end

  describe 'subtasks' do
    let(:child) { create(:ticket, organisation: org, project:, parent: ticket, content: nil) }

    it 'takes the subtasks along when the project of their parent alone changes' do
      [->(to) { Ticket.where(id: ticket.id).update_all(project_id: to.id) }, ->(to) { ticket.update_columns(project_id: to.id) }].each do |move|
        input = indexed(create(:ticket, organisation: org, project:, parent: ticket, content: nil))
        taking_part { move.call(create(:project, organisation: org)) }
        expect(left(input)).to eq([[0, 1]])
        expect(looked_at.flat_map(&:last)).to include(input.fragmentable_id)
      end
    end

    it 'looks at the subtasks again when their parent goes' do
      inputs = [indexed(child)]
      expect_gone(*inputs, standard: 1) { ticket.reload.delete }
      expect(child.reload.parent_id).to be_nil
      expect(looked_at).to include([org.id, 'Ticket', [child.id]])
    end
  end

  describe 'one transaction' do
    it 'tells of everything once and together, after its last statement' do
      rows = [note, analysis]
      taking_part do
        Note.transaction do
          rows.first.update!(content: 'One')
          next_operation
          Note.transaction(requires_new: true) { rows.first.update!(content: 'Two') }
          rows.last.update!(content: 'Other')
          expect(looked_at).to eq([])
        end
      end
      expect(looked_at).to contain_exactly([org.id, 'Note', [note.id]], [org.id, 'MeetingAnalysis', [analysis.id]])
    end

    it 'tells what changed apart from what only is to be looked at again' do
      symbols = Array.new(2) { |n| indexed_symbol("def call_#{n}", repo:) }
      taking_part do
        CodeSymbol.transaction do
          described.look_again(CodeSymbol.where(project_repository_id: repo.id), org.id)
          symbols.first.update!(signature: 'def other')
        end
        described.look_again(CodeSymbol.where(id: symbols.last.id), org.id)
      end
      expect(looked_at).to eq([[org.id, 'CodeSymbol', [symbols.first.id]]])
      expect(unchanged).to eq([[org.id, 'CodeSymbol', symbols.map(&:id).sort], [org.id, 'CodeSymbol', [symbols.last.id]]])
    end

    it 'still tells of the next one when the work after a commit was broken off' do
      analysis
      note
      taking_part do
        allow(note).to receive(:committed!).and_raise('broken')
        expect { note.update!(content: 'One') }.to raise_error('broken')
        next_operation
        analysis.update!(content: 'Other')
      end
      expect(looked_at).to eq([[org.id, 'MeetingAnalysis', [analysis.id]]])
    end

    it 'brings the rows back with the source when a later step fails' do
      part = indexed(note)
      taking_part do
        expect do
          Note.transaction(requires_new: true) do
            note.destroy!
            expect(left(part)).to eq([[0, 0]])
            raise 'later'
          end
        end.to raise_error('later')
      end
      expect(left(part)).to eq([[2, 1]])
      expect(looked_at).to be_empty
      taking_part { Note.find(note.id).destroy! }
      expect(left(part)).to eq([[0, 0]])
    end

    it 'withdraws with the AI switched off, without an access and without a package' do
      part = indexed(note)
      org.update!(ai_enabled: false, ai_package: nil)
      taking_part { note.destroy! }
      expect(left(part)).to eq([[0, 0]])
      expect(wire.calls).to be_empty
    end

    it 'touches no other organisation, whichever tenant is set' do
      foreign = create(:organisation)
      theirs = ActsAsTenant.with_tenant(foreign) { create(:note, organisation: foreign, project: create(:project, organisation: foreign), create_embeddings: true) }
      other = ActsAsTenant.with_tenant(foreign) { fragment_of(theirs) }
      store_vector(other, direction(0, dims: 768), generation_id: generation(foreign))
      mine = indexed(note)
      taking_part { ActsAsTenant.without_tenant { Note.where(id: [note.id]).update_all(create_embeddings: false) } }
      expect(left(mine)).to eq([[0, 0]])
      expect(left(other)).to eq([[1, 0]])
      taking_part { ActsAsTenant.without_tenant { Fragment.where(fragmentable_id: theirs.id).delete_all } }
      expect(left(other)).to eq([[0, 0]])
    end
  end
end
