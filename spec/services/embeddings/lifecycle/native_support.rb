# frozen_string_literal: true

# The two adapters that speak to a provider directly, with what their requests
# look like from the outside. Included after the context of the lifecycle or of
# the data, whose access they replace.
module NativeEmbeddings
  Wire = Data.define(:model, :host, :path, :minted) do
    # The recorded call of one request for vectors.
    def request(marker, name: model)
      ['POST', host, format(path, name), name, marker]
    end
  end

  WIRES = {
    'openai' => Wire.new('text-embedding-3-large', 'api.openai.com', '/v1/embeddings', false),
    'google' => Wire.new('text-multilingual-embedding-002', 'europe-west3-aiplatform.googleapis.com',
                         '/v1/projects/sample/locations/europe-west3/publishers/google/models/%s:predict', true)
  }.freeze

  # Another service account with a key of its own shape, as a rotation brings one.
  def service_account(name)
    JSON.parse(wire.service_account).merge('client_email' => "#{name}@example.com").to_json
  end

  # The bodies of the requests that carried a text, as they left.
  def sent_bodies
    @sent_bodies ||= [].tap do |bodies|
      allow(wire).to receive(:handle).and_wrap_original do |original, host, request|
        bodies << JSON.parse(request.body) unless request.path.end_with?('/token')
        original.call(host, request)
      end
    end
  end

  def texts_of(body)
    body.key?('input') ? body['input'] : body.fetch('instances').pluck('content')
  end

  # The dimensions field of a body: :none where the request does not name one.
  def dimensions_of(body)
    (body['parameters'] || body).fetch(body.key?('parameters') ? 'outputDimensionality' : 'dimensions', :none)
  end

  # The answer of either provider to one request, each vector turned by its degrees.
  def native_answer(*degrees, dims: 1536, tokens: 3)
    vectors = degrees.map { |angle| [Math.cos(angle * Math::PI / 180), Math.sin(angle * Math::PI / 180), *Array.new(dims - 2, 0.0)] }
    if credential.provider == 'google'
      { predictions: vectors.map { |values| { embeddings: { values:, statistics: { token_count: tokens } } } } }
    else
      { data: vectors.each_with_index.map { |embedding, index| { index:, embedding: } }, usage: { prompt_tokens: tokens, total_tokens: tokens } }
    end
  end

  # What the provider answers to its next requests. The exchange of a token is
  # answered as ever, unless something is named for it. The permission is read
  # anew for each request, so each of them ends one operation and starts the next.
  def on_transfer(minting: nil)
    wire.on_request = lambda do |call|
      next_operation
      next minting&.call if call.last == 'mint'

      yield call
    end
  end

  # The provider answers each text with the direction the block names for it.
  # Returns the texts of the requests, one list per request.
  def native_endpoint(minting: nil, &degrees)
    bodies = sent_bodies
    on_transfer(minting:) { native_answer(*Array(texts_of(bodies.last)).map { |text| degrees ? degrees.call(text) : 0 }) }
    Enumerator.new { |list| bodies.each { |body| list << Array(texts_of(body)) } }
  end

  def transfers = wire.calls.reject { |call| call.last == 'mint' }
  def mints = wire.calls.count { |call| call.last == 'mint' }
end

RSpec.shared_context 'native access' do |provider|
  include NativeEmbeddings

  let(:native) { NativeEmbeddings::WIRES.fetch(provider) }
  let(:marker) { native.minted ? 'vertex' : 'original' }
  let(:model) { native.model }
  let(:dims) { 1536 }
  let(:credential) do
    common = { region: 'eu', embedding_cost_per_1m_cents: 0 }
    if native.minted
      create(:ai_credential, :google, :eu_company, :not_metered, **common, access_token: wire.service_account,
                                                                           additional_config: { 'project_id' => 'sample', 'location' => 'europe-west3' })
    else
      create(:ai_credential, :eu_company, :not_metered, **common, access_token: wire.key('original'))
    end
  end
  let(:package) do
    create(:ai_package, :with_tiers, active: true, embedding_credential: credential, embedding_model: model, embedding_dims: dims)
  end

  before { on_transfer { nil } }
end
