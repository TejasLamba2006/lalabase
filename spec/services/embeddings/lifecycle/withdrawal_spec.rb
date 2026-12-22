# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'

# Sources that are taken away through the actors at every point of the way to
# the next generation. They are gone from both generations at once, and from the
# standard index where their release ended. Nothing that was still under way
# brings one of them back.
RSpec.describe 'A source that is taken away on the way to the next generation', :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  let!(:activation) { activate }
  let(:approved) { approve(kind: 'selection', package_id: publish('second').id) }
  let(:ticket) { create(:ticket, organisation: org, project:, title: 'Harbour', content: nil) }
  let(:document) { create(:document, organisation: org, project:) }
  let(:owners) do
    meeting = create(:meeting, organisation: org, project:, creator: admin)
    {
      note: create(:note, organisation: org, project:, creator: admin, content: 'A note'),
      file: create(:post_document, organisation: org, post: words('With a file'), plain_text_version: 'test file content'),
      comment: words('A comment'),
      analysis: create(:meeting_analysis, :published, meeting:, include_in_search: true, content: 'An analysis'),
      version: create(:document_version, organisation: org, document:, plain_text_version: 'dummy content').tap { |row| document.update!(current_version: row) }
    }
  end
  let(:parts) { Fragment.where(fragmentable_id: owners.values).order(:id).to_a }

  # Every source has its vector in the active generation, by the ordinary way,
  # and its row in the standard index.
  before do
    allow(DocumentVersionProcessingJob).to receive(:perform_later).and_call_original
    scan_batches_apart
    endpoint
    taking_part { owners }
    work_off
    parts.each { |part| create(:content_embedding, organisation: org, embeddable: part) }
    expect(standing.size).to eq(owners.size)
  end

  def words(content) = create(:post, organisation: org, ticket:, user: admin, content:)

  # An opt-out, a comment that becomes private, a deletion, an analysis that is
  # no longer published and a newer version of a document.
  def take_away
    upload = Rack::Test::UploadedFile.new(StringIO.new('New'), 'text/plain', original_filename: 'new.txt')
    changes = [
      -> { saved(Actors::SaveNote, project:, params: { create_embeddings: false }, current_user: admin, id: owners[:note].id) },
      -> { saved(Actors::SavePost, ticket:, params: { is_private: true }, current_user: admin, id: owners[:file].post_id) },
      -> { saved(Actors::DestroyPost, id: owners[:comment].id) },
      -> { saved(Actors::SaveMeetingAnalysis, meeting: owners[:analysis].meeting, params: { is_private: true }, current_user: admin, id: owners[:analysis].id) },
      -> { saved(Actors::SaveDocumentVersion, document:, params: { 'title' => 'Next', 'document_version_file' => upload }, current_user: admin) }
    ]
    changes.each { |change| taking_part(&change) }
    expect(standing).to be_empty
  end

  # Which of them still have a vector, and where.
  def standing
    ids = parts.map { |part| db.quote(part.id) }.join(', ')
    db.select_rows("SELECT embeddable_id, generation_id FROM embedding_vectors WHERE embeddable_id IN (#{ids})").tap { next_operation }
  end

  # The standard index keeps the row of a version that is no longer in front:
  # its readers ask for the current one, as they always did.
  def expect_the_old_version_alone_in_the_standard_index
    kept = parts.select { |part| part.fragmentable_id == owners[:version].id }
    expect(ContentEmbedding.where(embeddable_id: parts).pluck(:embeddable_id)).to eq(kept.map(&:id))
  end

  def build(order)
    next_operation
    Embeddings::Lifecycle::Build.call(organisation_id: org.id, authority:, place: Embeddings::Lifecycle::Place.for(order))
  end

  # The rest of the way, with everything that is still in the queue.
  def arrive(order)
    work_off
    completed = complete(ready(build(order)))
    work_off
    expect(standing).to be_empty
    expect_the_old_version_alone_in_the_standard_index
    expect(filed(completed.target_generation_id)).to match_array(['Harbour', 'New', 'With a file'].map { |text| hash_of(text) })
  end

  it 'stays away when that was before the build' do
    approved
    take_away
    arrive(start(approved))
  end

  it 'stays away when that was during the request that carries its text' do
    order = start(approved)
    answered = wire.on_request
    waiting = [true]
    wire.on_request = ->(call) { answered.call(call).tap { take_away if waiting.pop } }
    build(order)
    expect(waiting).to be_empty
    expect(standing).to be_empty
    arrive(lifecycle.resolve.order)
  end

  it 'stays away when that was after the build, and in a pause' do
    paused = step(:pause, build(start(approved)), reason: 'operator')
    expect(standing.size).to eq(parts.size * 2)
    take_away
    arrive(step(:resume, paused))
  end

  it 'stays away when nobody knows yet how the request ended' do
    start(approved)
    wire.status = '500 Internal Server Error'
    expect_refusal(:transport_error) { build(lifecycle.resolve.order) }
    wire.status = '200 OK'
    take_away
    unsettled = lifecycle.resolve.order
    expect(unsettled.inflight_batch).to be_present
    arrive(step(:settle, unsettled, batch_id: unsettled.inflight_batch['id']))
  end

  it 'stays away when everything was ready to be handed over' do
    prepared = ready(build(start(approved)))
    take_away
    expect_refusal(:unverified) { complete(prepared) }
    work_off
    expect_refusal(:incomplete) { complete(prepared) }
    arrive(step(:resume, prepared))
  end

  it 'stays away after the handover, in the generation that serves and in the one before' do
    complete(ready(build(start(approved))))
    expect(standing.size).to eq(parts.size * 2)
    take_away
    work_off
    expect(standing).to be_empty
    expect_the_old_version_alone_in_the_standard_index
  end
end
