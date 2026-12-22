# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  include_context 'generation lifecycle'

  before { authority.allow_delivery = true }

  def send_input(route, input = 'synthetic')
    next_operation
    lifecycle.embed(route:, input:)
  end

  def expect_closed(route)
    count = wire.calls.size
    expect_refusal { send_input(route) }
    expect(wire.calls.size).to eq(count)
  end

  def rotate(marker)
    credential.update!(access_token: wire.key(marker))
    authority.attest(package, wire.key(marker), account:)
  end

  def query_and_index(decision, generation, model:, marker:, dimensions: nil)
    wire.calls.clear
    wire.requested_dimensions.clear
    dimension_fields = []
    allow(wire).to receive(:handle).and_wrap_original do |method, host, request|
      dimension_fields << JSON.parse(request.body).key?('dimensions')
      method.call(host, request)
    end
    results = [send_input(decision.reader), send_input(decision.writer), send_input(decision.writer, %w[one two])]
    expect(results.map { |r| r.route.generation_id }.uniq).to eq([generation])
    expect(results.map { |r| r.route.target.model }.uniq).to eq([model])
    expect(results.map { |r| r.vectors.size }).to eq([1, 1, 2])
    expect(results.flat_map(&:vectors).map(&:length).uniq).to eq([wire.dimensions])
    expect(wire.calls).to eq([['POST', 'vectors.example.com', '/v1/embeddings', model, marker]] * 3)
    expect(wire.requested_dimensions).to eq([dimensions] * 3)
    expect(dimension_fields).to eq([!dimensions.nil?] * 3)
    expect(AiUsage.count).to be_zero
  end

  { model: ['next', 1536, false], dimensions: ['first', 768, false], both: ['next', 3072, false],
    profile: ['first', 1536, true] }.each do |change, (model, dims, send_dimensions)|
    it "keeps reader, single and batch writer on A when only #{change} changes" do
      original = activate
      package.update_columns(embedding_model: model, embedding_dims: dims)
      credential.update!(additional_config: { 'send_dimensions' => send_dimensions })
      decision = lifecycle.resolve
      expect(decision.proposal).to have_attributes(model:, dims:, profile: send_dimensions ? 'v1:dimensions' : 'v1:native')
      expect(decision).to have_attributes(action: :review, approved: nil, order: nil, recipient_change: :same)
      query_and_index(decision, original.target_generation_id, model: 'first', marker: 'original')
      expect(counts).to eq([1, 1])
      expect(EmbeddingSpace.count).to be_zero
    end
  end

  it 'keeps A usable when a new model name cannot be displayed safely' do
    original = activate
    package.update!(embedding_model: 'vendor/embedding-v2')
    decision = lifecycle.resolve
    expect(decision.proposal_error).to eq(:invalid_model)
    expect(decision.proposal).to be_nil
    query_and_index(decision, original.target_generation_id, model: 'first', marker: 'original')
    expect_refusal(:invalid_model) { preview(kind: 'selection') }
    expect(counts).to eq([1, 1])
  end

  it 'validates the retained own model independently of a missing proposal' do
    org.update!(ai_package: nil, ai_package_tier_key: nil, embedding_provider: 'openai_compatible', embedding_model: 'own',
                embedding_access_token: wire.key('own'), embedding_api_base: 'https://vectors.example.com/v1')
    authority.attest(nil, wire.key('own'), account:)
    a = activate(package_id: nil, tier_key: nil)
    org.update_column(:embedding_model, nil)
    decision = lifecycle.resolve
    expect(decision.proposal_error).to eq(:invalid_access)
    query_and_index(decision, a.target_generation_id, model: 'own', marker: 'own')
    org.update_column(:embedding_access_token, nil)
    expect_closed(decision.reader)
  end

  it 'keeps authorized use after catalogue withdrawal and refuses a new selection of the withdrawn package' do
    a = activate
    package.update_column(:active, false)
    expect_refusal(:unavailable_package) { preview(kind: 'selection', tier_key: 'thorough') }
    expect(approve(kind: 'selection', package_id: publish('first').id)).to eq(:unchanged)
    query_and_index(lifecycle.resolve, a.target_generation_id, model: 'first', marker: 'original')
    route = lifecycle.resolve.writer
    credential.update_column(:enabled, false)
    expect_closed(route)
    expect(lifecycle.resolve.reader.reason).to eq(:invalid_access)
    expect(counts).to eq([1, 1])
  end

  it 'uses the SDK path including a deployment, a non-default port and the effective dimensions option' do
    credential.update!(api_base: 'https://vectors.example.com:8443/deploy/red', additional_config: { 'send_dimensions' => true })
    authority.attest(package, credential.access_token, account:)
    package.update_column(:embedding_dims, 768)
    wire.dimensions = 768
    activate
    credential.update!(additional_config: { 'send_dimensions' => false })
    route = lifecycle.resolve.reader
    observed = []
    allow_any_instance_of(Net::HTTP).to receive(:connect) { |http| observed << http.port }
    send_input(route)
    expect(wire.calls).to eq([%w[POST vectors.example.com /deploy/red/v1/embeddings first original]])
    expect(observed).to eq([8443])
    expect(route.target.recipient['endpoint']).to eq(Digest::SHA256.hexdigest(['https', 'vectors.example.com', 8443, wire.calls.sole[2]].to_json))
    expect(wire.requested_dimensions).to eq([768])
  end

  it 'keeps A during rotation, re-encryption and an unrelated display edit even with a model proposal' do
    a = activate
    route = lifecycle.resolve.reader
    rotate('second')
    credential.update!(display_name: 'Other display name')
    Admin::AiCredential.reencrypt_tokens!
    package.update_column(:embedding_model, 'proposed')
    expect(lifecycle.current?(route)).to be(true)
    query_and_index(lifecycle.resolve, a.target_generation_id, model: 'first', marker: 'second')
    expect(lifecycle.resolve.activation_id).to eq(a.id)
  end

  it 'keeps the approved model when rotation follows a proposal and still checks the region' do
    original = activate
    package.update_column(:embedding_model, 'proposed')
    route = lifecycle.resolve
    rotate('later')
    query_and_index(route, original.target_generation_id, model: 'first', marker: 'later')
    credential.update_column(:region, 'us')
    expect_closed(route.reader)
    expect_closed(route.writer)
    expect(lifecycle.resolve.recipient_change).to eq(:different)
  end

  it 'discards a constructed provider on rotation inside the pre-send guard' do
    activate
    built = 0
    allow(Lalabase::Llm::Factory).to receive(:generation_client).and_wrap_original do |method, *args|
      method.call(*args).tap do
        built += 1
        rotate('rotated') if built == 1
      end
    end
    send_input(lifecycle.resolve.writer)
    expect(built).to eq(2)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first rotated]])
  end

  { single: 'one', batch: %w[one two] }.each do |kind, input|
    it "rechecks after the actual SDK client is built before sending a #{kind} request" do
      activate
      built = 0
      allow_any_instance_of(Lalabase::Llm::OpenAiCompatibleProvider).to receive(:build_client).and_wrap_original do |method, *args|
        method.call(*args).tap do
          built += 1
          rotate('sdk-rotation') if built == 1
        end
      end
      send_input(lifecycle.resolve.writer, input)
      expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first sdk-rotation]])
      expect(built).to eq(2)
    end
  end

  it 'revokes an already constructed client before any request' do
    activate
    allow(Lalabase::Llm::Factory).to receive(:generation_client).and_wrap_original do |method, *args|
      method.call(*args).tap { credential.update_column(:enabled, false) }
    end
    expect_closed(lifecycle.resolve.writer)
    expect(credential.reload).not_to be_enabled
  end

  it 'checks again after receiving a response, retaining a pure rotation but rejecting a withdrawal' do
    activate
    reader = lifecycle.resolve.reader
    wire.on_request = lambda do |_call|
      expect(db.transaction_open?).to be(false)
      rotate('after')
      nil
    end
    expect(send_input(reader).route).to eq(reader)
    wire.on_request = lambda do |_call|
      membership.update!(active: false)
      org.update_column(:ai_enabled, false)
      nil
    end
    expect_refusal(:stale) { send_input(reader) }
    expect(wire.calls.map(&:last)).to eq(%w[original after])
    expect_closed(reader)
  end

  %i[permission price attempt completion].each do |change|
    it "discards a response on a change of #{change} before use" do
      in_progress = start(approve)
      route = lifecycle.resolve.writer
      wire.on_request = lambda do |_call|
        expect(db.transaction_open?).to be(false)
        case change
        when :permission then authority.allow_delivery = false
        when :price then credential.update_column(:embedding_cost_per_1m_cents, 4)
        when :attempt then step(:resume, step(:pause, in_progress, reason: 'operator'))
        when :completion then complete(ready(in_progress))
        end
        nil
      end
      expect_refusal(:stale) { send_input(route) }
      expect(lifecycle.current?(route)).to be(false)
      expect_closed(route)
      expect(wire.calls.size).to eq(1)
    end
  end

  it 'uses the approved provider organisation header and clears it only on a new approval' do
    credential.update_column(:organization_id, 'org-laboratory')
    authority.attest(package, credential.access_token, account:)
    activate
    route = lifecycle.resolve.reader
    observed = []
    allow(wire).to receive(:handle).and_wrap_original do |method, host, request|
      observed << (request['OpenAI-Organization'] == 'org-laboratory')
      method.call(host, request)
    end
    send_input(route)
    credential.update_column(:organization_id, nil)
    expect_closed(route)
    expect_refusal(:unknown) { preview(kind: 'selection') }
    authority.attest(package, credential.access_token, account:)
    activate(kind: 'selection')
    send_input(lifecycle.resolve.reader)
    expect(observed).to eq([true, false])
  end

  it 'does not repeat an ambiguous request or expose provider details' do
    activate
    wire.on_request = ->(_) { raise Net::ReadTimeout, wire.key('never-log') }
    expect { send_input(lifecycle.resolve.writer) }.to raise_error(described_class::Refused) do |e|
      expect(e.message).to eq('transport_error')
      expect(e.cause).to be_nil
    end
    expect(wire.calls.size).to eq(1)
  end

  it 'takes a batch in any order and refuses one with a position repeated, missing or unknown' do
    activate
    route = lifecycle.resolve.writer
    vectors = [0.1, 0.2, 0.3].map { |value| Array.new(1536, value) }
    answer = lambda do |*positions|
      data = positions.map { |position| { index: position, embedding: vectors[position.to_i % 3] } }
      wire.on_request = ->(_call) { { data:, usage: { prompt_tokens: 3, total_tokens: 3 } } }
      send_input(route, %w[one two three])
    end

    expect(answer.call(2, 0, 1).vectors).to eq(vectors)
    [[0, 0, 1], [0, 1, 1], [0, 1], [0, 1, 2, 3], [1, 2, 3], [nil, 1, 2]].each do |positions|
      expect_refusal(:invalid_answer) { answer.call(*positions) }
    end
    expect(wire.calls.size).to eq(7)
  end

  it 'keeps the free writer active while a priced build is only approved' do
    a = activate
    next_package = publish('other')
    authority.price_record = authority.price_record.with(estimated_units: 1, limit_units: 2)
    order = approve(kind: 'selection', package_id: next_package.id)
    decision = lifecycle.resolve
    expect(decision.writer.generation_id).to eq(a.target_generation_id)
    expect(send_input(decision.writer).route).to eq(decision.writer)
    start(order)
    running = lifecycle.resolve
    expect(send_input(running.reader).route.generation_id).to eq(a.target_generation_id)
    expect_refusal(:billable) { send_input(running.writer) }
    expect_refusal(:billable) { send_input(running.build) }
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first original]] * 2)
  end

  it 'sends only to A before start and keeps B pinned through rotation and a proposal of C' do
    a = activate
    old = lifecycle.resolve.reader
    other = publish('second')
    order = approve(kind: 'selection', package_id: other.id)
    expect_closed(old)
    approved = lifecycle.resolve
    expect(approved.approved.model).to eq('second')
    expect_closed(approved.build)
    query_and_index(approved, a.target_generation_id, model: 'first', marker: 'original')
    running = start(order)
    rotate('during')
    authority.attest(other, credential.access_token, account:)
    package.update_column(:embedding_model, 'third')
    decision = lifecycle.resolve
    expect(decision.proposal.model).to eq('third')
    expect(decision.order).to eq(running)
    expect(decision.reader.generation_id).to eq(a.target_generation_id)
    expect(decision.writer.generation_id).to eq(running.target_generation_id)
    wire.calls.clear
    send_input(decision.reader)
    send_input(decision.writer)
    send_input(decision.build, %w[first second])
    expect(wire.calls).to eq(%w[first second second].map { |name| ['POST', 'vectors.example.com', '/v1/embeddings', name, 'during'] })
    other.update_column(:embedding_model, 'third')
    expect_closed(decision.writer)
    expect(lifecycle.resolve.build.reason).to eq(:stale)
    expect_closed(lifecycle.resolve.build)
  end

  it 'honours source withdrawal, pause, abort and the resulting gap without an implicit retry' do
    a = activate
    package.update_column(:embedding_model, 'next')
    building = start(approve(kind: 'selection', keep_source: false))
    decision = lifecycle.resolve
    expect_closed(decision.reader)
    paused = step(:pause, building, reason: 'operator')
    expect_closed(decision.build)
    expect_closed(lifecycle.resolve.writer)
    resumed = step(:resume, paused)
    expect_closed(decision.writer)
    step(:abort, resumed, reason: 'operator')
    expect_closed(decision.writer)
    expect(lifecycle.resolve).to have_attributes(gap: true, activation_id: a.id)
    expect_closed(lifecycle.resolve.writer)
    package.update_column(:embedding_model, 'first')
    expect(lifecycle.resolve.writer.generation_id).to eq(a.target_generation_id)
    expect(wire.calls).to be_empty
  end

  %i[api_base region organization_id].each do |field|
    it "never sends via changed #{field}, even after an equivalent selection and a model edit" do
      activate
      expect(approve(kind: 'selection', package_id: publish('first').id)).to eq(:unchanged)
      original = lifecycle.resolve
      value = { api_base: 'https://vectors.example.com:8443/other/v1', region: 'us', organization_id: 'another' }.fetch(field)
      credential.update_column(field, value)
      package.update_column(:embedding_model, 'proposed')
      expect_closed(original.reader)
      expect_closed(original.writer)
      expect(lifecycle.resolve.recipient_change).to eq(:different)
      expect_closed(lifecycle.resolve.reader)
      expect_closed(lifecycle.resolve.writer)
    end
  end

  it 'reuses a restored 768-dimensional generation after another edit without reauthorizing the first activation' do
    package.update_column(:embedding_dims, 768)
    wire.dimensions = 768
    a = activate
    old_route = lifecycle.resolve.reader
    activate(kind: 'selection', package_id: publish('next').id)
    restored = activate(**returning(a))
    rotate('new')
    space = Embeddings::EnsureSpace.call(organisation: org)
    org.update!(active_embedding_space: space, embedding_retention_limit: 1)
    create(:embedding_space, organisation: org, embedding_model: 'discarded', retired_at: 1.day.ago)
    package.update_column(:embedding_model, 'proposal')
    expect(Embeddings::OrphanGc.new(organisation: org).send(:sweep_retention)).to eq([1, 0])
    expect(lifecycle.resolve).to have_attributes(activation_id: restored.id, action: :review, order: nil)
    expect_closed(old_route)
    query_and_index(lifecycle.resolve, a.target_generation_id, model: 'first', marker: 'new')
    expect(counts).to eq([2, 3])
  end

  it 'uses the own live key without a credential, rejects a missing key and never calls DNS' do
    org.update!(ai_package: nil, ai_package_tier_key: nil, embedding_provider: 'openai_compatible', embedding_model: 'own',
                embedding_access_token: wire.key('own'), embedding_api_base: 'https://vectors.example.com/v1')
    authority.attest(nil, wire.key('own'), account:)
    a = activate(package_id: nil, tier_key: nil)
    route = lifecycle.resolve.reader
    expect(route.target.recipient['credential_id']).to be_nil
    org.update!(embedding_access_token: wire.key('own-new'), embedding_model: 'proposal')
    expect_closed(route)
    authority.attest(nil, wire.key('own-new'), account:)
    query_and_index(lifecycle.resolve, a.target_generation_id, model: 'own', marker: 'own-new')
    org.update_column(:embedding_access_token, nil)
    expect_closed(route)
  end
end
