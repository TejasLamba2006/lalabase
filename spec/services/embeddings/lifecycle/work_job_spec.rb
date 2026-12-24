# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'

RSpec.describe Embeddings::Lifecycle::WorkJob, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }

  def second(**) = approve(kind: 'selection', package_id: publish('second').id, **)
  def text_hash(note) = hash_of(Note.find(note.id).plain_text_version)

  describe 'the queue' do
    it 'gets one message for a new record: its name, the checksum of its text and the place' do
      note = save_note('Words of a note.')
      expect(messages).to eq([{ 'v' => 1, 'organisation_id' => org.id, 'role' => 'writer', 'activation_id' => activation.id, 'generation_id' => current,
                                'order_id' => nil, 'attempt' => nil, 'work' => 'content', 'type' => 'Note', 'inputs' => [[note.id, text_hash(note)]],
                                'options' => {} }])
    end

    it 'never gets a text, a key or an address' do
      save_note('Words of a note.')
      symbol = indexed_symbol('def secret_words')
      taking_part { CodeSymbol.find(symbol.id).update!(signature: 'def other_secret_words') }
      expect(messages.pluck('type')).to eq(%w[Note CodeSymbol])
      expect(queued(GenerationWork).to_json).not_to match(/Words|secret|#{Regexp.escape(credential.access_token)}|example\.com/)
      expect(GenerationWork.log_arguments).to be(false)
    end

    it 'gets nothing before the outermost commit, and nothing of what was rolled back' do
      kept = nil
      taking_part do
        Note.transaction do
          kept = create(:note, organisation: org, project:, creator: admin, content: 'Kept.')
          next_operation
          Note.transaction(requires_new: true) do
            create(:note, organisation: org, project:, creator: admin, content: 'Dropped.')
            raise ActiveRecord::Rollback
          end
          expect(messages).to eq([])
        end
        next_operation
        Note.transaction do
          create(:note, organisation: org, project:, creator: admin, content: 'Dropped as well.')
          raise ActiveRecord::Rollback
        end
      end
      expect(messages.pluck('inputs')).to eq([[[kept.id, text_hash(kept)]]])
    end

    it 'gets one message for all changes of a record in one transaction' do
      note = create(:note, organisation: org, project:, creator: admin, content: 'First.')
      taking_part do
        Note.transaction do
          %w[Second. Third.].each do |text|
            next_operation
            note.update!(content: text)
          end
        end
      end
      expect(messages.pluck('inputs')).to eq([[[note.id, text_hash(note)]]])
    end

    it 'gets the inputs of a repository a hundred at a time' do
      repo = create(:project_repository, project:)
      rows = Array.new(205) do |n|
        { organisation_id: org.id, project_repository_id: repo.id, symbol_type: 'method', name: "m#{n}", qualified_name: "m#{n}", file_path: 'a.rb', start_line: n, end_line: n,
          signature: "def m#{n}", language: 'ruby' }
      end
      # Each message is made up by itself.
      allow(CodeSymbol).to receive(:where).and_wrap_original do |method, *args|
        next_operation
        method.call(*args)
      end
      taking_part { CodeSymbol.insert_all(rows) }
      expect(messages.map { |message| message['inputs'].size }).to eq([100, 100, 5])
      expect(messages.pluck('inputs').flatten(1)).to match_array(CodeSymbol.pluck(:id, :signature).map { |id, text| [id, hash_of(text)] })
    end

    it 'gets no message for an input nobody may write, and one without a place for a record' do
      ActsAsTenant.current_tenant = org
      lifecycle.execute(:abort, actor: admin, order: second, reason: 'operator')
      empty = create(:organisation)
      own = GenerationGrants.new(empty)
      next_operation
      ActsAsTenant.with_tenant(empty) do
        Embeddings::SourceChanges.with(Embeddings::Lifecycle::Participant.new(authority: own, jobs: GenerationWork)) do
          elsewhere = create(:project, organisation: empty)
          next_operation
          create(:note, organisation: empty, project: elsewhere, content: 'Words.')
          next_operation
          create(:project_capability, project: elsewhere, description: 'Words')
        end
      end
      expect(messages.map { |message| message.values_at('role', 'generation_id', 'type') }).to eq([['local', nil, 'Note']])
    end

    it 'may fail: the change stands, and the report names no detail' do
      allow(ActiveJob).to receive(:perform_all_later).and_raise(ActiveRecord::ConnectionNotEstablished, 'queue.example.com')
      reported = []
      allow(Rails.error).to receive(:report) { |error, **options| reported << [error.message, options[:context]] }
      note = save_note('Words.')
      expect(Note.find(note.id).plain_text_version).to eq('Words.')
      expect(reported).to eq([['undelivered', { error: 'ActiveRecord::ConnectionNotEstablished', types: ['Note'] }]])
    end
  end

  describe 'a message' do
    it 'files the vectors of the record under the place it names' do
      sent = endpoint { 20 }
      note = save_note('Words.')
      work_off
      expect(sent).to eq([['Words.']])
      expect(stored(current)).to eq(Fragment.sole.id => [hash_of('Words.'), 20])
      expect(note.reload).to have_attributes(embeddings_creation_flag: true, embedding_creation_error: nil)
      expect([ContentEmbedding.count, AiUsage.count]).to eq([0, 0])
    end

    it 'is sent once, however often it arrives, also when its confirmation was lost' do
      sent = endpoint
      save_note('Words.')
      entry = take(GenerationWork).sole
      3.times { work(entry) }
      expect(sent.size).to eq(1)
      expect(filed(current)).to eq([hash_of('Words.')])
    end

    it 'sends nothing for a text that is no longer the one it was meant for, whose own message does' do
      sent = endpoint
      note = save_note('Old words.')
      old = take(GenerationWork).sole
      save_note('New words.', id: note.id)
      work(old)
      expect(sent).to eq([])
      expect(Fragment.sole.plain_text_content).to eq('New words.')
      work_off
      expect(sent).to eq([['New words.']])
      expect(filed(current)).to eq([hash_of('New words.')])
    end

    it 'leaves a change between reading the message and locking the record to its own job' do
      sent = endpoint
      note = save_note('Old words.')
      old = take(GenerationWork).sole
      change = true
      allow(EmbeddingProcessingService).to receive(:new).and_wrap_original do |original, source|
        if change
          change = false
          save_note('New words.', id: note.id)
        end
        original.call(source)
      end
      work(old)
      expect(sent).to eq([])
      expect(Fragment.sole.plain_text_content).to eq('New words.')
      expect(note.reload.embeddings_creation_flag).to be_nil
      work_off
      expect(sent).to eq([['New words.']])
      expect(filed(current)).to eq([hash_of('New words.')])
      expect(note.reload.embeddings_creation_flag).to be(true)
    end

    it 'sends nothing for an input that changed, and the others of the same message' do
      symbol = indexed_symbol('def one')
      ProjectIndex.update_all(status: 'ready')
      other = create(:code_symbol, project_repository: symbol.project_repository, signature: 'def two')
      taking_part { CodeSymbol.where(id: [symbol.id, other.id]).update_all("name = 'same', signature = signature") }
      entry = take(GenerationWork).sole
      CodeSymbol.where(id: other.id).update_all(signature: 'def three')
      sent = endpoint
      work(entry)
      expect(sent).to eq([['def one']])
      expect(stored(current, type: 'CodeSymbol').keys).to eq([symbol.id])
    end

    it 'keeps an unsent symbol in the queue when its repository finishes while another symbol is away' do
      first = indexed_symbol('def one')
      second = indexed_symbol('def two')
      taking_part { CodeSymbol.where(id: [first.id, second.id]).update_all('signature = signature') }
      waiting = ProjectIndex.where(project_repository_id: second.project_repository_id)
      waiting.update_all(status: 'indexing')
      sent = endpoint do
        waiting.update_all(status: 'ready')
        0
      end

      work(take(GenerationWork).sole)
      expect(sent).to eq([['def one']])
      expect(messages.pluck('inputs')).to eq([[[second.id, hash_of('def two')]]])
      work_off
      expect(sent).to eq([['def one'], ['def two']])
      expect(stored(current, type: 'CodeSymbol').keys).to contain_exactly(first.id, second.id)
    end

    it 'does not retry a symbol that became unverifiable after its text left' do
      symbol = indexed_symbol('def one')
      taking_part { CodeSymbol.find(symbol.id).update!(signature: 'def two') }
      sent = endpoint do
        ProjectIndex.update_all(status: 'indexing')
        0
      end

      work(take(GenerationWork).sole)
      expect(messages).to be_empty
      ProjectIndex.update_all(status: 'ready')
      work_off
      expect(sent).to eq([['def two']])
      expect(stored(current, type: 'CodeSymbol')).to be_empty
    end

    it 'retries only the unsent part when another repository starts indexing during the request' do
      first = indexed_symbol('def one')
      second = indexed_symbol('def two')
      taking_part { CodeSymbol.where(id: [first.id, second.id]).update_all('signature = signature') }
      ProjectIndex.where(project_repository_id: second.project_repository_id).update_all(status: 'indexing')
      sent = endpoint do |text|
        ProjectIndex.where(project_repository_id: first.project_repository_id).update_all(status: 'indexing') if text == 'def one'
        0
      end

      work(take(GenerationWork).sole)
      expect(messages.pluck('inputs')).to eq([[[second.id, hash_of('def two')]]])
      ProjectIndex.update_all(status: 'ready')
      work_off
      expect(sent).to eq([['def one'], ['def two']])
      expect(stored(current, type: 'CodeSymbol').keys).to eq([second.id])
    end

    it 'does nothing for a record that is gone or was taken out of the index' do
      sent = endpoint
      gone, closed = %w[Gone. Closed.].map { |text| save_note(text) }
      entries = take
      taking_part { gone.destroy! }
      taking_part { closed.update!(create_embeddings: false) }
      entries.each { |entry| work(entry) }
      expect([sent, Fragment.count, stored(current)]).to eq([[], 0, {}])
    end

    it 'comes back while another batch is outstanding, and is done then' do
      order = start(second)
      reserved = step(:reserve, order, units: 0)
      sent = endpoint
      note = save_note('Words.')
      take(GenerationWork).each { |entry| work(entry) }
      expect(sent).to eq([])
      expect(queued(GenerationWork).pluck('executions')).to eq([1])
      expect(note.reload.embeddings_creation_flag).to be_nil
      step(:settle, reserved, batch_id: reserved.inflight_batch.fetch('id'))
      work_off
      expect(sent.size).to eq(1)
      expect(filed(order.target_generation_id)).to eq([hash_of('Words.')])
      expect(note.reload.embeddings_creation_flag).to be(true)
    end

    it 'gives up after a few times and leaves the gap to be seen' do
      step(:reserve, start(second), units: 0)
      sent = endpoint
      save_note('Words.')
      work_off
      expect([sent, queued]).to eq([[], []])
    end

    it 'is not sent again after a request without an answer' do
      calls = 0
      wire.on_request = lambda do |_call|
        calls += 1
        raise Errno::ECONNRESET
      end
      save_note('Words.')
      symbol = indexed_symbol('def one')
      taking_part { CodeSymbol.find(symbol.id).update!(signature: 'def two') }
      work_off
      expect(calls).to eq(2)
      expect(queued).to eq([])
    end

    it 'leaves the words searchable with nobody to trust: the class itself permits nothing' do
      sent = endpoint
      taking_part(jobs: Embeddings::Lifecycle::WorkJob) { create(:note, organisation: org, project:, creator: admin, content: 'Words.') }
      expect(queued.pluck('job_class')).to eq(%w[Embeddings::Lifecycle::WorkJob])
      work_off
      expect(Fragment.search_full_text_german('Words').count).to eq(1)
      expect([sent, stored(current)]).to eq([[], {}])
    end
  end

  # A message says what it was meant for. It is done there or not at all.
  describe 'a message that waited' do
    let(:symbol) { indexed_symbol('def one') }
    let(:target) { publish('second') }
    let(:approved) { approve(kind: 'selection', package_id: target.id) }

    # A record and an input, both changed for whatever is written now.
    def change
      symbol
      save_note('Words.')
      taking_part { CodeSymbol.find(symbol.id).update!(signature: 'def two') }
      take.select { |entry| entry['job_class'] == 'GenerationWork' }
    end

    def late(entries)
      sent = endpoint
      entries.each { |entry| work(entry) }
      expect(queued).to eq([])
      sent
    end

    it 'is done for the current index while another one is merely approved' do
      entries = change
      approved
      expect(late(entries).flatten).to eq(['Words.', 'def two'])
      expect(filed(current)).to eq([hash_of('Words.')])
      expect(wire.calls.map { |call| call[3] }.uniq).to eq(%w[first])
    end

    it 'is not done for the old index, and not turned to the new one, once that is built' do
      entries = change
      order = start(approved)
      expect(late(entries)).to eq([])
      expect([stored(current), stored(order.target_generation_id)]).to eq([{}, {}])
      expect(Fragment.sole.plain_text_content).to eq('Words.')
    end

    it 'keeps a completed revision when a message for the same words on the previous generation arrives late' do
      note = save_note('Words.')
      old = take(GenerationWork).sole
      order = start(approved)
      save_note('Different words.', id: note.id)
      save_note('Words.', id: note.id)
      sent = endpoint
      work_off
      expect(note.reload.embeddings_creation_flag).to be(true)

      work(old)
      expect(note.reload.embeddings_creation_flag).to be(true)
      expect(sent).to eq([['Words.']])
      expect(filed(order.target_generation_id)).to eq([hash_of('Words.')])
      expect(stored(current)).to be_empty
    end

    it 'is not done in a pause, and not in the next attempt' do
      order = start(approved)
      entries = change
      paused = step(:pause, order, reason: 'operator')
      expect(late(entries)).to eq([])
      again = step(:resume, paused)
      expect(again.attempt).to eq(2)
      expect(late(entries)).to eq([])
      expect(stored(order.target_generation_id)).to eq({})
    end

    it 'is not done after the order was given up' do
      order = start(approved)
      entries = change
      step(:abort, order, reason: 'operator')
      expect(late(entries)).to eq([])
    end

    it 'is not done after a return, not even for the same vectors' do
      entries = change
      fragment_of(Note.sole, 'Words.')
      first = lifecycle.resolve
      switched = complete(ready(start(approved).tap { |order| fill(order) }))
      complete(ready(start(approve(**returning(activation))).tap { |order| fill(order) }))
      expect(lifecycle.resolve.reader.generation_id).to eq(first.reader.generation_id)
      expect(switched.target_generation_id).not_to eq(current)
      expect(late(entries)).to eq([])
    end

    # Every input by hand, with a vector of the example.
    def fill(order)
      next_operation
      [*CodeSymbol.all, *Fragment.all].each { |row| store_vector(row, direction(5), generation_id: order.target_generation_id) }
    end

    it 'is not done without the permission it had, and does not wait for it' do
      entries = change
      authority.allow_delivery = false
      expect(late(entries)).to eq([])
      authority.allow_delivery = true
      Organisation.where(id: org.id).update_all(ai_enabled: false)
      expect(late(entries)).to eq([])
    end

    it 'does nothing for another organisation, whatever it names' do
      foreign = create(:organisation)
      entries = change
      theirs = entries.map { |entry| JSON.parse(entry.to_json.gsub(org.id, foreign.id)) }
      GenerationWork.grants = { org.id => authority, foreign.id => GenerationGrants.new(foreign) }
      expect(late(theirs)).to eq([])
      expect(Fragment.count).to eq(0)
    end
  end

  describe 'a message nobody wrote' do
    let(:good) do
      save_note('Words.')
      take(GenerationWork).sole
    end

    def altered(**changes)
      good.deep_dup.tap { |entry| entry['arguments'].sole.merge!(changes.deep_stringify_keys) }
    end

    {
      'another version' => { v: 2 }, 'no version' => { v: nil }, 'another role' => { role: 'reader' }, 'the role of a build' => { role: 'build' },
      'no organisation' => { organisation_id: nil }, 'half a place' => { generation_id: nil }, 'an attempt without an order' => { attempt: 1 },
      'other work' => { work: 'delete' }, 'another type' => { type: 'User' }, 'no input' => { inputs: [] }, 'an input without a checksum' => { inputs: [[SecureRandom.uuid, nil]] },
      'a text instead of a checksum' => { inputs: [[SecureRandom.uuid, 'Words.']] }, 'more than is known' => { text: 'Words.' },
      'options of other work' => { options: { trigger: 'push' } }
    }.each do |name, changes|
      it "is dropped for #{name}" do
        entry = altered(**changes)
        sent = endpoint
        work(entry)
        expect([sent, Fragment.count, queued(GenerationWork)]).to eq([[], 0, []])
      end
    end

    it 'is dropped when it is no message at all' do
      sent = endpoint
      [nil, 'Words.', [], {}].each { |argument| work(good.merge('arguments' => [argument.is_a?(Hash) ? { '_aj_symbol_keys' => [] } : argument])) }
      expect([sent, Fragment.count]).to eq([[], 0])
    end
  end

  describe 'a build' do
    it 'is begun by nobody but the one who hands the order over' do
      fragment_of(create(:note, organisation: org, project:, creator: admin, content: 'Words.'), 'Words.')
      order = start(second)
      expect(queued).to eq([])
      sent = endpoint
      next_operation
      GenerationWork.build(order)
      expect(messages.sole).to include('role' => 'build', 'work' => 'build', 'order_id' => order.id, 'attempt' => 1, 'generation_id' => order.target_generation_id)
      entry = take(GenerationWork).sole
      work(entry)
      expect(sent).to eq([['Words.']])
      expect(filed(order.target_generation_id)).to eq([hash_of('Words.')])
      expect(lifecycle.resolve.order).to have_attributes(state: 'building', inflight_batch: nil)
      work(entry)
      expect(sent.size).to eq(1)
    end

    it 'does not run for an attempt that is over' do
      note_text('Words.')
      order = start(second)
      GenerationWork.build(order)
      step(:resume, step(:pause, order, reason: 'operator'))
      sent = endpoint
      work_off
      expect(sent).to eq([])
    end
  end
end
