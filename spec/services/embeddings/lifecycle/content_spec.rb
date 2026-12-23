# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# The processing of one record, the way its job runs it, for a generation.
RSpec.describe EmbeddingProcessingService, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation data'

  around { |example| with_test_queue_adapter { example.run } }

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }
  let(:note) { create(:note, organisation: org, project:, creator: admin, content: 'First text.') }

  def process(record = note, by: meant_for)
    next_operation
    Embeddings::SourceChanges.with(by) { EmbeddingProcessingJob.new.perform(record_class: record.class, record_id: record.id) }
    next_operation
  end

  def rewrite(text, record = note)
    next_operation
    record.class.find(record.id).update!(content: text)
  end

  def texts(record = note) = Fragment.where(fragmentable_id: record.id).order(:created_at, :id).pluck(:plain_text_content)
  def verdict(record = note) = record.class.where(id: record.id).pick(:embeddings_creation_flag, :embedding_creation_error)

  # Alone of its kind: what the standard index would have written.
  def expect_untouched_standard
    expect([ContentEmbedding.count, EmbeddingSpace.count, AiUsage.count]).to eq([0, 0, 0])
  end

  it 'splits the text and files the vectors under the generation alone' do
    sent = endpoint { 30 }
    process
    expect(sent).to eq([['First text.']])
    expect(stored(current)).to eq(Fragment.sole.id => [hash_of('First text.'), 30])
    expect(verdict).to eq([true, nil])
    expect_untouched_standard
  end

  it 'sends nothing for a text that did not move' do
    sent = endpoint
    process
    part = Fragment.sole
    process
    expect(sent.size).to eq(1)
    expect(Fragment.sole).to eq(part)
  end

  it 'replaces the fragments of a new text together with their vectors' do
    sent = endpoint
    process
    rewrite('Second text.')
    process
    expect(texts).to eq(['Second text.'])
    expect(stored(current)).to eq(Fragment.sole.id => [hash_of('Second text.'), 0])
    expect(sent).to eq([['First text.'], ['Second text.']])
    expect_untouched_standard
  end

  it 'keeps the old text with its vector when the replacement fails half way' do
    endpoint
    process
    before = stored(current)
    rewrite((['Word'] * 400).join(' ').concat('. ') * 2)
    made = 0
    allow_any_instance_of(EmbeddingProcessingService).to receive(:create_fragment).and_wrap_original do |method, *args|
      raise 'broken' if (made += 1) == 2

      method.call(*args)
    end
    process
    expect(made).to eq(2)
    expect(texts).to eq(['First text.'])
    expect(stored(current)).to eq(before)
    expect(verdict.first).to be(false)
  end

  it 'does not bring an older text back' do
    endpoint
    late = Note.find(note.id)
    late.plain_text_version
    rewrite('Second text.')
    process
    sent = endpoint
    by = meant_for
    Embeddings::SourceChanges.with(by) { EmbeddingProcessingService.new(late).process }
    expect(texts).to eq(['Second text.'])
    expect(sent).to eq([])
  end

  it 'does the local half without an address, and sends nothing' do
    sent = endpoint
    process(by: meant_for(nil))
    expect(texts).to eq(['First text.'])
    expect(sent).to eq([])
    expect(verdict).to eq([nil, nil])
    expect_untouched_standard
  end

  it 'does the local half for work that was meant for another place' do
    sent = endpoint
    process(by: meant_for(Embeddings::Lifecycle::Place.of(lifecycle.resolve.writer).with(activation_id: SecureRandom.uuid)))
    expect(texts).to eq(['First text.'])
    expect([sent, stored(current)]).to eq([[], {}])
    expect(verdict).to eq([nil, nil])
  end

  it 'does the local half with the AI switched off' do
    sent = endpoint
    by = meant_for
    org.update!(ai_enabled: false)
    process(by:)
    expect(texts).to eq(['First text.'])
    expect([sent, stored(current)]).to eq([[], {}])
    expect_untouched_standard
  end

  it 'keeps the words searchable when the endpoint fails, says so and does not ask again' do
    calls = 0
    wire.on_request = lambda do |_call|
      calls += 1
      raise Errno::ECONNRESET
    end
    process
    expect(calls).to eq(1)
    expect(Fragment.search_full_text_german('text').ids).to eq([Fragment.sole.id])
    expect(verdict).to eq([false, Lalabase::Llm::Provider.error_for_readers(Lalabase::Llm::Provider::Error.new('any'))])
    expect(verdict.last).not_to include('ECONNRESET', 'vectors.example.com')
    expect(stored(current)).to eq({})
  end

  it 'removes everything when the note is taken out of the index during the request' do
    endpoint do
      Embeddings::SourceChanges.with(meant_for(nil)) { Note.find(note.id).update!(create_embeddings: false) }
      0
    end
    process
    expect([texts, stored(current)]).to eq([[], {}])
  end

  it 'settles an empty text and removes what was made of the old one' do
    meeting = create(:meeting, organisation: org, project:, creator: admin, create_embeddings: true, transcript: 'Words.', plain_text_version: 'Words.')
    endpoint
    process(meeting)
    expect(stored(current).size).to eq(1)
    Meeting.find(meeting.id).update!(transcript: nil, plain_text_version: nil)
    process(meeting)
    expect([texts(meeting), stored(current)]).to eq([[], {}])
    expect(verdict(meeting)).to eq([true, nil])
  end

  it 'does not let an old empty meeting purge a transcript that was indexed in the meantime' do
    empty = create(:meeting, organisation: org, project:, creator: admin, create_embeddings: true, transcript: nil, notes: nil)
    expect(empty.plain_text_version).to be_blank
    Meeting.find(empty.id).update!(transcript: 'New transcript.')
    sent = endpoint
    process(empty)
    before = stored(current)
    expect(before.size).to eq(1)

    Embeddings::SourceChanges.with(meant_for) do
      EmbeddingProcessingService.new(empty).process(expected_hash: hash_of(nil))
    end
    expect(texts(empty)).to eq(['New transcript.'])
    expect(stored(current)).to eq(before)
    expect(verdict(empty)).to eq([true, nil])
    expect(sent).to eq([['New transcript.']])
  end

  %i[answer failure].each do |outcome|
    it "keeps the result of an undo when the original request ends with a late #{outcome}" do
      original_id = nil
      sent = endpoint do |text|
        if text == 'First text.' && !original_id
          original_id = Fragment.sole.id
          ['Edit.', 'First text.'].each do |revision|
            rewrite(revision)
            process
          end
          raise Errno::ECONNRESET if outcome == :failure
        end
        0
      end

      process
      expect(sent).to eq([['First text.'], ['Edit.'], ['First text.']])
      expect(Fragment.sole.id).not_to eq(original_id)
      expect(stored(current)).to eq(Fragment.sole.id => [hash_of('First text.'), 0])
      expect(verdict).to eq([true, nil])
    end

    it "keeps the newer transcript's success when the older request ends with a late #{outcome}" do
      meeting = create(:meeting, organisation: org, project:, creator: admin, create_embeddings: true, transcript: 'Original.', notes: nil)
      sent = endpoint do |text|
        if text == 'Original.'
          Meeting.find(meeting.id).update!(transcript: 'Revision.')
          process(meeting)
          raise Errno::ECONNRESET if outcome == :failure
        end
        0
      end

      process(meeting)
      expect(sent).to eq([['Original.'], ['Revision.']])
      expect(texts(meeting)).to eq(['Revision.'])
      expect(stored(current)).to eq(Fragment.sole.id => [hash_of('Revision.'), 0])
      expect(verdict(meeting)).to eq([true, nil])
    end
  end

  it 'leaves a version that is no longer in front alone' do
    document = create(:document, organisation: org, project:)
    old, new = Array.new(2) { create(:document_version, organisation: org, document:, plain_text_version: 'Words.').tap { next_operation } }
    document.update!(current_version: new)
    sent = endpoint
    process(old)
    expect(texts(old)).to eq([])
    expect(sent).to eq([])
  end

  it 'covers each kind of owner that has a text of its own' do
    ticket = create(:ticket, organisation: org, project:, title: 'Ticket', content: nil)
    owners = [ticket, create(:post, organisation: org, ticket:, user: admin, content: 'Post.'),
              create(:meeting, organisation: org, project:, creator: admin, create_embeddings: true, transcript: 'Meeting.', plain_text_version: 'Meeting.'), note]
    sent = endpoint
    owners.each { |owner| process(owner) }
    expect(sent).to eq([['Ticket'], ['Post.'], ['Meeting.'], ['First text.']])
    expect(stored(current).size).to eq(4)
    expect_untouched_standard
  end

  # Two processes with the same work at the same time.
  it 'makes one set of fragments and one request out of two runs at once' do
    sent = endpoint
    ready = Queue.new
    release = Queue.new
    id = note.id
    hold(TextProcessingService, :new, :first, ready, release)
    runs = %i[first second].map do |name|
      by = meant_for
      in_thread(name) { Embeddings::SourceChanges.with(by) { EmbeddingProcessingJob.new.perform(record_class: Note, record_id: id) } }.tap do
        Timeout.timeout(20) { ready.pop } if name == :first
      end
    end
    expect(waiting_statement(runs.last.last)).to include('FOR UPDATE')
    release << true
    values_of(*runs.map(&:first))
    expect(texts).to eq(['First text.'])
    expect(sent).to eq([['First text.']])
  ensure
    stop(runs.to_a.map(&:first), runs.to_a.map(&:last), release)
  end
end
