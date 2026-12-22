# frozen_string_literal: true

require_relative 'support'

# Synthetic sources with vectors whose direction the example chooses, so an
# expected order of hits can be written down.
RSpec.shared_context 'generation data' do
  include_context 'generation lifecycle'

  let(:described_class) { Embeddings::Lifecycle }
  let(:project) { create(:project, organisation: org) }
  let(:index) { search_index }

  before { authority.allow_delivery = true }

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
end
