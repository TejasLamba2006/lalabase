# frozen_string_literal: true

require_relative 'support'

# Synthetic sources with vectors whose direction the example chooses, so an
# expected order of hits can be written down.
RSpec.shared_context 'generation data' do
  include_context 'generation lifecycle'

  let(:described_class) { Embeddings::Lifecycle }
  let(:project) { create(:project, organisation: org) }
  let(:index) { search_index }

  before do
    authority.allow_delivery = true
    # No example reaches a repository host. One that reads files brings them along.
    [Lalabase::Indexer::GitCloner, Lalabase::Github::Client].each do |outside|
      allow(outside).to receive(:new).and_raise("#{outside} is closed in these examples")
    end
  end

  # Work that was meant for the place that is written now, or for another one.
  def meant_for(place = Embeddings::Lifecycle::Place.of(lifecycle.resolve.writer))
    next_operation
    Embeddings::Lifecycle::Participant.new(authority:, place:)
  end

  def search_index(trust = authority)
    Embeddings::Lifecycle::SearchIndex.new(organisation_id: org.id, authority: trust)
  end

  # A direction turned away from the first axis by a few degrees.
  def direction(degrees, dims: 1536)
    angle = degrees * Math::PI / 180
    [Math.cos(angle), Math.sin(angle), *Array.new(dims - 2, 0.0)]
  end

  # The answers of the endpoint, one per request, the last one for good.
  def answer_with(*vectors)
    wire.on_request = lambda do |_call|
      vector = vectors.size > 1 ? vectors.shift : vectors.first
      { data: [{ index: 0, embedding: vector }], usage: { prompt_tokens: 3, total_tokens: 3 } }
    end
  end

  # The endpoint answers each text with the direction the block names for it.
  # Returns the texts it was asked for, one list per request. Each request ends
  # one operation and starts the next.
  def endpoint(&degrees)
    sent = []
    allow(wire).to receive(:handle).and_wrap_original do |original, host, request|
      sent << Array(JSON.parse(request.body).fetch('input'))
      original.call(host, request)
    end
    wire.on_request = lambda do |_call|
      next_operation
      { data: sent.last.each_with_index.map { |text, index| { index:, embedding: direction(degrees ? degrees.call(text) : 0, dims: wire.dimensions) } },
        usage: { prompt_tokens: 3, total_tokens: 3 } }
    end
    sent
  end

  # A pass over a larger stock repeats its statements once per batch. Each
  # batch is an operation of its own then: inside of one nothing may repeat.
  def scan_batches_apart
    allow_any_instance_of(Embeddings::Preflight::Sources).to receive(:each_batch).and_wrap_original do |method, &block|
      next method.call unless block

      method.call do |batch|
        next_operation
        block.call(batch)
      end
    end
  end

  # What stands in a generation: input id => [hash of its text, degrees].
  def stored(generation_id, type: 'Fragment')
    rows = db.select_rows(<<~SQL.squish)
      SELECT embeddable_id, source_hash, embedding::text FROM embedding_vectors
       WHERE organisation_id = #{db.quote(org.id)} AND generation_id = #{db.quote(generation_id)} AND embeddable_type = #{db.quote(type)}
    SQL
    next_operation
    rows.to_h do |id, hash, vector|
      first, second = JSON.parse(vector).first(2)
      [id, [hash, (Math.atan2(second, first) * 180 / Math::PI).round]]
    end
  end

  def hash_of(text) = ContentEmbedding.source_hash_for(text)

  def text_of(record)
    record.public_send(Embeddings::OrganisationReindexer::TARGETS.find { |target| target[:model] == record.class.name }.fetch(:text))
  end

  def store_vector(record, vector, generation_id:, text: text_of(record))
    insert_row(:embedding_vectors, organisation_id: record.organisation_id, generation_id:, embeddable_type: record.class.name,
                                   embeddable_id: record.id, embedding_dims: vector.size, embedding: vector.to_json,
                                   source_hash: ContentEmbedding.source_hash_for(text), embedded_at: Time.current)
  end

  # These examples ask about the vectors, not about the independent count: the
  # evidence is taken from the stock as it stands.
  def attest_inventory(order, action, _sources = nil)
    digest = Digest::SHA256.new
    stock = Embeddings::Preflight::Sources.new(organisation: org.reload, target: lifecycle.resolve.approved)
    stock.each_batch do |batch|
      batch.group_by(&:type).each do |type, entries|
        entries.select { |entry| entry.status == :ready }.each { |entry| digest << [type, entry.id, entry.assignment, entry.source_hash].to_json }
      end
    end
    authority.inventory_record = Embeddings::Lifecycle::Completeness::Evidence.new(order, action, digest.hexdigest)
  end

  # Approve and start another generation, fill it by hand and hand over to it.
  def switch_to(vectors, **)
    order = start(approve(**))
    vectors.each { |record, vector| store_vector(record, vector, generation_id: order.target_generation_id) }
    complete(ready(order))
  end

  def fragment_of(owner, text = "Text of #{owner.class.name}", token: SecureRandom.uuid)
    create(:fragment, organisation: owner.organisation, fragmentable: owner, plain_text_content: text, version_token: token)
  end

  def ticket_text(text, in_project: project)
    fragment_of(create(:ticket, organisation: in_project.organisation, project: in_project, title: text, content: nil), text)
  end

  def note_text(text, **)
    fragment_of(create(:note, organisation: org, project:, creator: admin, content: text, **), text)
  end

  # A symbol of a repository whose last run is on record.
  def indexed_symbol(signature = 'def call', repo: create(:project_repository, project:), **)
    create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'a' * 40)
    create(:code_symbol, project_repository: repo, signature:, **)
  end

  def nearest(query, type: 'Fragment', limit: 10, from: index, **)
    next_operation
    from.nearest(embeddable_type: type, organisation: org, query_vector: query, limit:, **)
  end

  def ask(from: index)
    next_operation
    from.embed('question', org)
  end

  def refused_as(error, reason = nil, &block)
    expect(&block).to raise_error(error) { |raised| expect(raised.try(:reason)).to eq(reason) }
  end

  def access_changed(&)
    refused_as(Lalabase::Llm::Factory::MissingCredentialError, :access_changed, &)
  end

  def refused(reason, kind = Embeddings::Lifecycle::Refused, &) = refused_as(kind, reason, &)

  # One run of the build of an order, by default the one the example started.
  def build_up(with = order)
    next_operation
    Embeddings::Lifecycle::Build.call(organisation_id: org.id, authority:, place: Embeddings::Lifecycle::Place.for(with))
  end

  # Runs once, right after the inputs were read and before anything is sent.
  def before_sending(&change)
    pending = change
    allow(Lalabase::Llm::Factory).to receive(:generation_client).and_wrap_original do |method, *args, &check|
      once = pending
      pending = nil
      once&.call
      next_operation
      method.call(*args, &check)
    end
  end
end
