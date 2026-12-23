# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'
require_relative 'native_support'

# What a generation sends to a provider that is spoken to directly, and what has
# to hold in front of each request that leaves.
RSpec.describe Embeddings::Lifecycle, 'the native adapters', :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include ActiveSupport::Testing::TimeHelpers

  include_context 'generation lifecycle'

  before { authority.allow_delivery = true }

  def send_input(route, input = 'synthetic', through: lifecycle)
    next_operation
    through.embed(route:, input:)
  end

  def expect_closed(route, reason = nil, input: 'synthetic', through: lifecycle)
    count = wire.calls.size
    expect_refusal(reason) { send_input(route, input, through:) }
    expect(wire.calls.size).to eq(count)
  end

  def rotate(token)
    credential.update!(access_token: token)
    authority.attest(package, token, account:)
  end

  %w[openai google].each do |provider|
    context "with #{provider}" do
      include_context 'native access', provider

      it 'names the model and the recipient that were approved, for a search, a change and a list, and never the chat model' do
        credential.update_columns(default_model: 'a-chat-model')
        generation = activate.target_generation_id
        decision = lifecycle.resolve
        bodies = sent_bodies
        results = [send_input(decision.reader), send_input(decision.writer), send_input(decision.writer, %w[one two])]
        expect(results.map { |result| result.route.generation_id }.uniq).to eq([generation])
        expect(results.map { |result| result.vectors.map(&:size) }).to eq([[1536], [1536], [1536, 1536]])
        expect(transfers.uniq).to eq([native.request(marker)])
        expect(bodies.map { |body| texts_of(body) }).to eq(native.minted ? [%w[synthetic], %w[synthetic], %w[one], %w[two]] : ['synthetic', 'synthetic', %w[one two]])
        expect([AiUsage.count, ContentEmbedding.count, EmbeddingSpace.count]).to eq([0, 0, 0])
      end

      it 'keeps A while the package already names another model, other dimensions or another profile' do
        original = activate
        bodies = sent_bodies
        [{ embedding_model: 'vectors-next' }, { embedding_dims: 768 }, { embedding_dims: 3072, embedding_model: 'vectors-next' }].each do |change|
          package.update_columns(embedding_model: model, embedding_dims: 1536, **change)
          decision = lifecycle.resolve
          expect(decision).to have_attributes(action: :review, approved: nil, order: nil, recipient_change: :same)
          [decision.reader, decision.writer].each do |route|
            expect(route.generation_id).to eq(original.target_generation_id)
            send_input(route)
          end
        end
        expect(transfers).to eq([native.request(marker)] * 6)
        expect(bodies.map { |body| dimensions_of(body) }.uniq).to eq([1536])
        expect(counts).to eq([1, 1])
      end

      it 'sends to A before the start, then builds B and reads A, whatever the package proposes meanwhile' do
        activate
        order = approve(kind: 'selection', package_id: publish('vectors-second').id)
        expect_closed(lifecycle.resolve.build)
        start(order)
        package.update_column(:embedding_model, 'vectors-third')
        decision = lifecycle.resolve
        expect(decision.proposal.model).to eq('vectors-third')
        [decision.reader, decision.writer, decision.build].each { |route| send_input(route) }
        expect(transfers.map { |call| call[3] }).to eq([model, 'vectors-second', 'vectors-second'])
      end

      it 'refuses a missing model before a token and before a request' do
        activate
        next_operation
        ['', '  ', nil].each do |missing|
          package.update_column(:embedding_model, missing)
          expect(lifecycle.resolve).to have_attributes(proposal: nil, proposal_error: :invalid_access)
          expect_refusal(:invalid_access) { preview(kind: 'selection') }
        end
        expect(wire.calls).to be_empty
        send_input(lifecycle.resolve.reader)
        expect(transfers).to eq([native.request(marker)])
      end

      it 'does not let a client that is bound to its target name another model' do
        activate
        client = Lalabase::Llm::Factory.send(:generation_client, lifecycle, lifecycle.resolve.writer)
        ['vectors-other', '', ' '].each do |name|
          expect { client.embed(text: 'one', model: name) }.to raise_error(Lalabase::Llm::Provider::Error, /model/i)
          expect { client.embed_batch(texts: %w[one], model: name) }.to raise_error(Lalabase::Llm::Provider::Error, /model/i)
        end
        expect(wire.calls).to be_empty
        next_operation
        client.embed(text: 'one', model:)
        expect(transfers).to eq([native.request(marker)])
      end

      it 'refuses an answer that is short, long, of another size or no vector of numbers' do
        activate
        route = lifecycle.resolve.writer
        [[], [0, 0]].each do |degrees|
          on_transfer { native_answer(*degrees) }
          expect_refusal(:invalid_answer) { send_input(route) }
        end
        on_transfer { native_answer(0, dims: 768) }
        expect_refusal(:transport_error) { send_input(route) }
        expect(transfers.size).to eq(3)
      end

      it 'does not return an unusable direction or send any later text for it' do
        activate
        route = lifecycle.resolve.writer
        bodies = sent_bodies
        zero = Array.new(dims, 0.0)
        on_transfer do
          if native.minted
            { predictions: [{ embeddings: { values: zero } }] }
          else
            { data: Array(texts_of(bodies.last)).each_index.map { |index| { index:, embedding: index.zero? ? zero : Array.new(dims, 0.1) } } }
          end
        end
        expect_refusal(:invalid_answer) { send_input(route) }
        expect_refusal(:invalid_answer) { send_input(route, %w[one two]) }
        expect(bodies.map { |body| texts_of(body) }).to eq(native.minted ? [%w[synthetic], %w[one]] : ['synthetic', %w[one two]])
      end

      it 'keeps the priced way, the default permission and an unknown adapter closed' do
        activate
        route = lifecycle.resolve.writer
        # No price named is no proof of a free way.
        [{ embedding_cost_per_1m_cents: 4 }, { embedding_cost_per_1m_cents: nil }, { included_in_quota: true }].each do |priced|
          credential.update_columns(**priced)
          authority.attest(package, credential.access_token, account:)
          expect_closed(route)
          credential.update_columns(embedding_cost_per_1m_cents: 0, included_in_quota: false)
        end
        authority.attest(package, credential.access_token, account:)
        expect_closed(route, through: described_class.new(organisation_id: org.id))
        authority.allow_delivery = false
        expect_closed(route, :transport_disabled)
        authority.allow_delivery = true
        stub_const('Embeddings::Lifecycle::ADAPTERS', %w[openai_compatible])
        expect_closed(route, :unsupported_adapter)
        expect(wire.calls).to be_empty
      end

      it 'never sends through a changed recipient, and stays with A through a new key of the same account' do
        original = activate
        route = lifecycle.resolve.reader
        rotate(native.minted ? service_account('second') : wire.key('second'))
        send_input(route)
        expect(transfers.map(&:last)).to eq([native.minted ? 'vertex' : 'second'])
        expect(lifecycle.resolve.activation_id).to eq(original.id)
        credential.update_columns(region: 'us')
        expect_closed(route)
        expect(lifecycle.resolve.recipient_change).to eq(:different)
      end

      it 'asks for no token and sends no text once any part of the recipient is another one, under the same model and length' do
        activate
        routes = lifecycle.resolve.then { |decision| [decision.reader, decision.writer] }
        send_input(routes.first)
        attached = { region: credential.region, organization_id: credential.organization_id, additional_config: credential.additional_config }
        parts = [{ region: 'us' }]
        parts += if native.minted
                   [{ 'project_id' => 'another' }, { 'location' => 'europe-west4' }].map { |part| { additional_config: attached[:additional_config].merge(part) } }
                 else
                   [{ organization_id: 'org-another' }]
                 end
        parts.each do |part|
          credential.update_columns(attached.merge(part))
          routes.product(['one', %w[one two]]) { |route, input| expect_closed(route, input:) }
          expect(lifecycle.resolve.recipient_change).to eq(:different)
        end
        credential.update_columns(attached)
        { SecureRandom.uuid => :different, nil => :unknown }.each do |binding, change|
          authority.attest(package, credential.access_token, account: binding)
          routes.each { |route| expect_closed(route) }
          expect(lifecycle.resolve.recipient_change).to eq(change)
        end
        authority.attest(package, credential.access_token, account:)
        expect { send_input(routes.first) }.to change { transfers.size }.by(1)
      end

      it 'serves no other organisation, although it chose the same package' do
        activate
        route = lifecycle.resolve.reader
        neighbour = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
        grants = GenerationGrants.new(neighbour).tap { |own| own.allow_delivery = true }
        grants.attest(package, credential.access_token, account:)
        other = described_class.new(organisation_id: neighbour.id, authority: grants)
        ActsAsTenant.with_tenant(neighbour) do
          expect_closed(route, through: other)
          expect(other.resolve).to have_attributes(activation_id: nil, reader: have_attributes(generation_id: nil))
        end
      end

      it 'does not repeat a request without an answer, and says nothing about it' do
        activate
        on_transfer { raise Net::ReadTimeout, credential.access_token }
        expect { send_input(lifecycle.resolve.writer) }.to raise_error(described_class::Refused) do |error|
          expect([error.message, error.cause]).to eq(['transport_error', nil])
        end
        expect(transfers.size).to eq(1)
      end

      it 'gives an answer up when the permission went while it was on its way' do
        activate
        route = lifecycle.resolve.reader
        on_transfer do
          expect(db.transaction_open?).to be(false)
          membership.update!(active: false)
          org.update_column(:ai_enabled, false)
          nil
        end
        expect_refusal(:stale) { send_input(route) }
        expect(transfers.size).to eq(1)
        expect_closed(route)
      end
    end
  end

  # What a request says about the length of its vectors comes from the target,
  # also after the settings it came from are gone.
  describe 'the form of a request' do
    forms = [
      ['openai', 'text-embedding-3-large', 768, 'v1:dimensions', 768],
      ['openai', 'text-embedding-3-large', 1024, 'v1:dimensions', 1024],
      ['openai', 'text-embedding-3-large', 1536, 'v1:dimensions', 1536],
      ['openai', 'text-embedding-3-large', 3072, 'v1:dimensions', 3072],
      ['openai', 'text-embedding-ada-002', 1536, 'v1:native', :none],
      ['google', 'text-multilingual-embedding-002', 768, 'v1:output_dimensionality', 768],
      ['google', 'gemini-embedding-001', 768, 'v1:output_dimensionality', 768],
      ['google', 'gemini-embedding-001', 1024, 'v1:output_dimensionality', 1024],
      ['google', 'gemini-embedding-001', 1536, 'v1:output_dimensionality', 1536],
      ['google', 'gemini-embedding-001', 3072, 'v1:output_dimensionality', 3072]
    ]

    forms.each do |provider, name, length, profile, field|
      context "of #{provider} for #{name} with #{length} dimensions" do
        include_context 'native access', provider
        let(:model) { name }
        let(:dims) { length }

        it "is #{profile}, single and as a list, before and after the setting changed" do
          wire.dimensions = length
          activate
          expect(lifecycle.resolve.active).to have_attributes(model: name, dims: length, profile:)
          bodies = sent_bodies
          2.times do
            # A new object, as another process has one.
            fresh = described_class.new(organisation_id: org.id, authority:)
            route = fresh.resolve.writer
            vectors = [send_input(route, through: fresh), send_input(route, %w[one two], through: fresh)].flat_map(&:vectors)
            expect(vectors.map(&:size)).to eq([length] * 3)
            package.update_columns(embedding_dims: nil)
          end
          expect(bodies.map { |body| dimensions_of(body) }.uniq).to eq([field])
          expect(transfers.map { |call| call[3] }.uniq).to eq([name])
        end
      end
    end

    # Without a configured length the provider returns the model's native length.
    context 'of an own access to openai' do
      include_context 'native access', 'openai'

      it 'refuses a native length mismatch before approval when no dimensions were requested' do
        org.update!(ai_package: nil, ai_package_tier_key: nil, embedding_provider: 'openai', embedding_model: 'text-embedding-3-large',
                    embedding_access_token: wire.key('own'), embedding_dims: nil)
        authority.attest(nil, wire.key('own'), account:)
        expect_refusal(:invalid_profile) { preview(package_id: nil, tier_key: nil) }
        expect(wire.calls).to be_empty
      end

      it 'is v1:native without the field, for the model the organisation named, also after it named another one or the length' do
        org.update!(ai_package: nil, ai_package_tier_key: nil, embedding_provider: 'openai', embedding_model: 'text-embedding-3-small',
                    embedding_access_token: wire.key('own'), embedding_dims: nil)
        authority.attest(nil, wire.key('own'), account:)
        activate(package_id: nil, tier_key: nil)
        expect(lifecycle.resolve.active).to have_attributes(model: 'text-embedding-3-small', dims: 1536, profile: 'v1:native')
        bodies = sent_bodies
        send_input(lifecycle.resolve.reader)
        org.update_column(:embedding_model, 'text-embedding-3-large')
        send_input(lifecycle.resolve.writer, %w[one two])
        # The same model and the same length, now asked for by name: another form of request.
        org.update_columns(embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
        expect(lifecycle.resolve).to have_attributes(action: :review, order: nil, proposal: have_attributes(dims: 1536, profile: 'v1:dimensions'))
        send_input(lifecycle.resolve.reader)
        expect(bodies.map { |body| dimensions_of(body) }).to eq(%i[none none none])
        expect(transfers).to eq([native.request('own', name: 'text-embedding-3-small')] * 3)
        expect(counts).to eq([1, 1])
      end
    end

    it 'allows a compatible endpoint to use the same name for a different native length' do
      package.update!(embedding_model: 'text-embedding-3-small', embedding_dims: 3072)
      expect(preview.subject.target).to have_attributes(provider: 'openai_compatible', dims: 3072, profile: 'v1:native')
      expect(wire.calls).to be_empty
    end

    # In front of the approval already, so nothing is approved that cannot be sent.
    [['openai', 'text-embedding-3-small', 3072], ['google', 'text-multilingual-embedding-002', 1536], ['google', 'text-embedding-005', 1024]].each do |provider, name, length|
      context "of #{provider} for #{name} with #{length} dimensions" do
        include_context 'native access', provider
        let(:model) { name }
        let(:dims) { length }

        it 'refuses a request above the model maximum before approval' do
          expect(lifecycle.resolve).to have_attributes(proposal: nil, proposal_error: :invalid_profile)
          expect_refusal(:invalid_profile) { preview }
          expect(wire.calls).to be_empty
        end
      end
    end

    { 'text-embedding-ada-002' => 1024, 'azure-ada-002-eastus' => 3072 }.each do |name, configured|
      context "of openai for #{name} with #{configured} dimensions" do
        include_context 'native access', 'openai'
        let(:model) { name }
        let(:dims) { configured }

        it 'does not exist, because the model takes no length' do
          expect(lifecycle.resolve).to have_attributes(proposal: nil, proposal_error: :invalid_profile)
          expect_refusal(:invalid_profile) { preview }
          expect([wire.calls, counts]).to eq([[], [0, 0]])
        end
      end
    end

    { 'openai' => 'v1:output_dimensionality', 'google' => 'v1:dimensions' }.each do |provider, foreign|
      context "of the other provider at #{provider}" do
        include_context 'native access', provider

        it 'is refused by the rules and by the adapter itself' do
          activate
          route = lifecycle.resolve.writer
          rules = described_class::Store.allocate
          fitting = [route.target.profile, foreign, 'v2:native'].select { |profile| rules.profile_fits?(route.target.with(profile:)) }
          expect(fitting).to eq([route.target.profile])
          client = Lalabase::Llm::Factory.send(:build_provider, Lalabase::Llm::Factory.send(:generation_descriptor, org, package, retained: route.target),
                                               org, -> {}, :generation, model:, embedding_profile: foreign)
          expect { client.prepare_embedding_transport! }.to raise_error(Lalabase::Llm::Provider::Error, /profile/)
          expect(wire.calls).to be_empty
        end
      end
    end
  end

  it 'allows a compatible endpoint to report the model behind its deployment name' do
    activate
    wire.on_request = lambda do |_call|
      { model: 'vectors-internal', data: [{ index: 0, embedding: Array.new(1536, 0.1) }] }
    end
    expect(send_input(lifecycle.resolve.reader).vectors.sole.size).to eq(1536)
    expect(wire.calls.sole[3]).to eq('first')
  end

  describe 'OpenAI' do
    include_context 'native access', 'openai'

    it 'refuses a response that names another model even when the vector length matches' do
      activate
      route = lifecycle.resolve.reader
      reported = 'text-embedding-3-small'
      on_transfer { native_answer(0).merge(model: reported) }
      expect_refusal(:invalid_answer) { send_input(route) }
      expect_refusal(:invalid_answer) { send_input(lifecycle.resolve.writer, %w[one]) }
      reported = model
      expect(send_input(route).vectors.sole.size).to eq(dims)
      expect(transfers).to eq([native.request(marker)] * 3)
    end

    it 'treats a non-numeric index as an invalid answer, without repeating the request' do
      activate
      route = lifecycle.resolve.writer
      on_transfer { native_answer(0, 10).tap { |body| body[:data].last[:index] = false } }
      expect_refusal(:invalid_answer) { send_input(route, %w[one two]) }
      expect(transfers).to eq([native.request(marker)])
    end

    it 'takes a list in one request and files each vector by the position the answer names' do
      activate
      route = lifecycle.resolve.writer
      answer = lambda do |*positions|
        on_transfer { native_answer(*positions.map { |position| position.to_i * 10 }).tap { |body| body[:data].zip(positions) { |row, position| row[:index] = position } } }
        send_input(route, %w[one two three]).vectors.map { |vector| (Math.atan2(vector[1], vector[0]) * 180 / Math::PI).round }
      end
      expect(answer.call(2, 0, 1)).to eq([0, 10, 20])
      [[0, 0, 1], [0, 1], [0, 1, 2, 3], [1, 2, 3], [nil, 1, 2]].each do |positions|
        expect_refusal(:invalid_answer) { answer.call(*positions) }
      end
      on_transfer { native_answer(0).tap { |body| body[:data].sole[:index] = 1 } }
      expect_refusal(:invalid_answer) { send_input(route) }
      expect(transfers.size).to eq(7)
    end

    { single: 'one', list: %w[one two] }.each do |kind, input|
      it "asks for the permission once more between building the client and sending a #{kind}" do
        activate
        built = 0
        change = -> { rotate(wire.key('second')) }
        allow_any_instance_of(Lalabase::Llm::OpenAiProvider).to receive(:build_client).and_wrap_original do |method, *args|
          method.call(*args).tap do
            built += 1
            change.call if built != 2
          end
        end
        send_input(lifecycle.resolve.writer, input)
        expect([built, transfers]).to eq([2, [native.request('second')]])
        change = -> { credential.update_column(:enabled, false) }
        expect_closed(lifecycle.resolve.writer, input:)
        expect(built).to eq(3)
      end
    end
  end

  describe 'Vertex' do
    include_context 'native access', 'google'

    let(:texts) { %w[one two three] }

    # Tokens with a marker each, and what happens once one was given out.
    def mint(&)
      given = 0
      lambda do
        given += 1
        yield given if block_given?
        { access_token: wire.key("token-#{given}"), token_type: 'Bearer', expires_in: 3600 }
      end
    end

    it 'asks once per text and once for a token, and adds up what the answers count' do
      activate
      degrees = [10, 20, 30]
      on_transfer { native_answer(degrees.shift, tokens: 5) }
      result = send_input(lifecycle.resolve.writer, texts)
      expect(result.vectors.map { |vector| (Math.atan2(vector[1], vector[0]) * 180 / Math::PI).round }).to eq([10, 20, 30])
      expect(result.total_tokens).to eq(15)
      expect(wire.calls).to eq([%w[POST oauth2.googleapis.com /token].push(nil, 'mint'), *Array.new(3) { native.request('vertex') }])
        .or eq([%w[POST www.googleapis.com /oauth2/v4/token].push(nil, 'mint'), *Array.new(3) { native.request('vertex') }])
    end

    it 'brings the vectors to the length of one' do
      activate
      on_transfer { { predictions: [{ embeddings: { values: Array.new(1536, 0.5), statistics: { token_count: 3 } } }] } }
      vector = send_input(lifecycle.resolve.writer).vectors.sole
      expect(Math.sqrt(vector.sum { |value| value * value })).to be_within(1e-9).of(1.0)
    end

    it 'rejects a truncated prediction for a generation and preserves the standard adapter response' do
      activate
      route = lifecycle.resolve.reader
      truncated = true
      on_transfer { native_answer(0).tap { |body| body[:predictions].sole[:embeddings][:statistics][:truncated] = truncated } }
      expect_refusal(:invalid_answer) { send_input(route) }
      standard = Lalabase::Llm::Factory.for_embeddings(org, space: :configured)
      expect(standard.embed(text: 'one').size).to eq(dims)
      truncated = false
      expect(send_input(route).vectors.sole.size).to eq(dims)
    end

    it 'exchanges no token and sends nothing while the location has no such model' do
      activate
      route = lifecycle.resolve.writer
      allow(Lalabase::Llm::VertexAvailabilityProbe).to receive(:cached)
        .with(credential_id: credential.id).and_return(results: [{ region: 'europe-west3', model:, status_code: 404 }])
      expect_closed(route)
      expect(lifecycle.resolve.writer.reason).to eq(:invalid_model)
      expect_refusal(:invalid_model) { preview(kind: 'selection') }
      expect(wire.calls).to be_empty
    end

    it 'sends nothing when the permission went while the token was on its way' do
      activate
      [-> { authority.allow_delivery = false }, -> { credential.update_column(:enabled, false) },
       -> { step(:pause, start(approve(kind: 'selection', package_id: publish('vectors-second').id)), reason: 'operator') }].each do |change|
        on_transfer(minting: mint { change.call }) { raise 'a text left' }
        route = lifecycle.resolve.writer
        expect_refusal { send_input(route, through: described_class.new(organisation_id: org.id, authority:)) }
        authority.allow_delivery = true
        credential.update_column(:enabled, true)
      end
      expect([mints, transfers]).to eq([3, []])
    end

    it 'takes the new key for the request when it changed while the token was on its way' do
      activate
      minted = []
      allow(Google::Auth::ServiceAccountCredentials).to receive(:make_creds).and_wrap_original do |method, **options|
        method.call(**options).tap { |account| minted << account.issuer }
      end
      on_transfer(minting: mint { |number| rotate(service_account('second')) if number == 1 }) { nil }
      send_input(lifecycle.resolve.writer)
      expect(minted).to eq(%w[vertex@example.com second@example.com])
      expect(transfers).to eq([native.request('token-2')])
    end

    it 'asks for the permission in front of every text, with the token it already has' do
      activate
      sent = 0
      on_transfer do
        sent += 1
        authority.allow_delivery = false if sent == 2
        nil
      end
      route = lifecycle.resolve.writer
      expect_refusal(:transport_disabled) { send_input(route, texts) }
      expect([mints, transfers.size]).to eq([1, 2])
      expect_closed(route, :transport_disabled)
      authority.allow_delivery = true
      send_input(route)
      expect([mints, transfers.size]).to eq([1, 3])
    end

    it 'takes the new key for the next text only, and sends no text twice' do
      activate
      bodies = sent_bodies
      on_transfer(minting: mint) do
        rotate(service_account('second')) if bodies.size == 2
        nil
      end
      expect(send_input(lifecycle.resolve.writer, texts).vectors.size).to eq(3)
      expect(bodies.flat_map { |body| texts_of(body) }).to eq(texts)
      expect(transfers.map(&:last)).to eq(%w[token-1 token-1 token-2])
    end

    it 'ends with the first text that got no answer, and gives nothing of the list back' do
      activate
      bodies = sent_bodies
      failures = [-> { raise Net::ReadTimeout }, -> { native_answer }, -> { native_answer(0, dims: 768) }]
      failures.each do |failure|
        bodies.clear
        on_transfer { bodies.size == 2 ? failure.call : nil }
        expect_refusal { send_input(lifecycle.resolve.writer, texts) }
        expect(bodies.flat_map { |body| texts_of(body) }).to eq(%w[one two])
      end
    end

    it 'says that nothing was sent when there was no token, and that it cannot know once a text had left' do
      activate
      route = lifecycle.resolve.writer
      refused_tokens = [-> { raise Net::ReadTimeout, wire.service_account }, -> { { error: 'no token here' } }]
      refused_tokens.each do |failure|
        on_transfer(minting: failure) { raise 'a text left' }
        expect { send_input(route, texts) }.to raise_error(described_class::Refused) do |error|
          expect([error.message, error.cause]).to eq(['not_sent', nil])
        end
      end
      expect([mints, transfers.size]).to eq([2, 0])

      # The token of the first text has run out in front of the second one.
      minting = mint
      on_transfer(minting: -> { mints == 3 ? minting.call.merge(expires_in: 1) : raise(Net::ReadTimeout) }) { nil }
      expect_refusal(:transport_error) { send_input(route, texts) }
      expect([mints, transfers.size]).to eq([4, 1])
    end

    it 'never sends a text or reuses a token when the exchange returns a structured value instead of a token' do
      activate
      route = lifecycle.resolve.writer
      on_transfer(minting: -> { { access_token: { error: 'unavailable' }, expires_in: 3600 } }) { nil }
      expect_refusal(:not_sent) { send_input(route) }
      expect(transfers).to be_empty

      on_transfer { nil }
      send_input(route)
      expect([mints, transfers]).to eq([2, [native.request('vertex')]])
    end

    it 'never sends a text when the exchange returns an empty token' do
      activate
      route = lifecycle.resolve.writer
      ['', ' '].each do |token|
        on_transfer(minting: -> { { access_token: token, expires_in: 3600 } }) { nil }
        expect_refusal(:not_sent) { send_input(route) }
      end
      expect(transfers).to be_empty

      on_transfer { nil }
      send_input(route)
      expect([mints, transfers]).to eq([3, [native.request('vertex')]])
    end

    it 'does not reuse the previous token when a refresh returns no access token' do
      activate
      route = lifecycle.resolve.writer
      on_transfer(minting: mint) { nil }
      send_input(route)
      travel_to(90.minutes.from_now) do
        on_transfer(minting: -> { { error: 'no token here', expires_in: 3600 } }) { nil }
        expect_refusal(:not_sent) { send_input(route) }
        expect(transfers.map(&:last)).to eq(%w[token-1])
        on_transfer { nil }
        send_input(route)
        expect(transfers.map(&:last)).to eq(%w[token-1 vertex])
        expect(mints).to eq(3)
      end
    end

    it 'gets another token before the old one ends, after another look at the permission' do
      activate
      route = lifecycle.resolve.writer
      on_transfer(minting: mint) { nil }
      send_input(route)
      travel_to(90.minutes.from_now) { send_input(route) }
      expect(transfers.map(&:last)).to eq(%w[token-1 token-2])
      travel_to(3.hours.from_now) do
        authority.allow_delivery = false
        expect_closed(route, :transport_disabled)
      end
    end

    it 'holds no transaction while a token or a text is on its way, and shows no key of what it holds' do
      activate
      open = []
      on_transfer(minting: mint { open << db.transaction_open? }) do
        open << db.transaction_open?
        nil
      end
      send_input(lifecycle.resolve.writer, texts)
      expect(open).to eq([false] * 4)
      expect(lifecycle.inspect).not_to match(/PRIVATE KEY|token|vertex@/)
    end
  end
end
