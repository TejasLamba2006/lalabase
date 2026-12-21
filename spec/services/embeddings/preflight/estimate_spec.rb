# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Embeddings::Preflight::Estimate, :ci_guard do
  let(:organisation) { create(:organisation, ai_quota_credits_override: 10, ai_quota_buffer_override: 2) }
  let(:credential) { create(:ai_credential, :embedding_only, embedding_cost_per_1m_cents: 3) }
  let(:destination) { Data.define(:provider, :model, :dims, :kind, :credential) }
  let(:target) { destination.new('openai', 'text-embedding-3-small', 1536, 'system', credential) }
  let(:input) { Data.define(:type, :characters, :bytes) }
  let(:estimate) { described_class.new(organisation:, target:) }
  let(:report) { estimate.report }

  def add(text, type: 'Fragment')
    estimate.add(input.new(type, text.length, text.bytesize))
  end

  it 'quotes a whole new pass at the selected credential price, including the last partial batch of each type' do
    create(:ai_credential, :active, embedding_cost_per_1m_cents: 700)
    100.times { add('a' * 40) }
    add('ö')
    add('code', type: 'CodeSymbol')
    add('edited', type: 'ProjectCapability')
    add('more', type: 'ProjectLayer4Vision')

    # 100 * 10 + 1 + 1 + 2 + 1 estimated tokens, one started block per 1,000 across all types.
    expect(report[:assumptions]).to include(target: :configured, scope: :ready_inputs, bookings: :one_per_run)
    expect(report[:total]).to include(records: 104, characters: 4015, bytes: 4016, tokens: 1005,
                                      requests: 5, raw_vector_bytes: 638_976)
    expect(report.dig(:by_type, 'Fragment')).to include(records: 101, tokens: 1001, requests: 2)
    expect(report.dig(:by_type, 'CodeSymbol', :requests)).to eq(1)
    expect(report[:pricing]).to include(action: 'document_indexing', basis: :credential, micro_eur: '30.15', credits: 2, quota_credits: 2)
    # Conditional on byte-pair encoding of each plain input, no special tokens and one run.
    expect(report[:single_pass_upper]).to include(tokens: 4016, micro_eur: 121, credits: 5, quota_credits: 5)
    expect(report[:overall_upper]).to include(micro_eur: nil, credits: nil, quota_credits: nil)
    expect(estimate.uncertainties).to include(:unbounded_follow_up)
  end

  it 'keeps one credit at the exact block boundary across separate requests' do
    add('a' * 2000)
    add('b' * 2000, type: 'ProjectCapability')
    expect(report[:pricing]).to include(credits: 1, micro_eur: '30.0')
    expect(report[:total]).to include(tokens: 1000, requests: 2)
  end

  it 'uses the byte budget to split a large array and flags uncertain single inputs without silently truncating' do
    40.times { add('a' * 8000) }
    add('ü' * 4096)
    expect(report[:total]).to include(records: 41, characters: 324_096, requests: 2, input_risks: 1)
    expect(estimate.uncertainties).to include(:input_limit_risk)
  end

  it 'flags an input only above the input screen, not at it' do
    add('a' * described_class::OPENAI_INPUT_SCREEN)
    expect(estimate.report[:total][:input_risks]).to eq(0)
    add('a' * (described_class::OPENAI_INPUT_SCREEN + 1))
    expect(estimate.report[:total][:input_risks]).to eq(1)
  end

  it 'fills a request up to exactly the byte screen and starts the next one with one more byte' do
    37.times { add('a' * 8000) }
    add('a' * (described_class::OPENAI_BATCH_SCREEN - (37 * 8000)))
    expect(estimate.report[:total]).to include(bytes: described_class::OPENAI_BATCH_SCREEN, requests: 1)
    add('a')
    expect(estimate.report[:total]).to include(requests: 2)
  end

  it 'starts a new request after exactly the batch size of texts' do
    Embeddings::OrganisationReindexer::BATCH_SIZE.times { add('one') }
    expect(estimate.report[:total][:requests]).to eq(1)
    add('one')
    expect(estimate.report[:total][:requests]).to eq(2)
  end

  described_class::OPENAI_BPE_MODELS.each do |model|
    context "with the OpenAI tokenizer model #{model}" do
      let(:target) { destination.new('openai', model, 1536, 'system', credential) }

      it 'bounds a single pass by the UTF-8 bytes and screens each input and request' do
        add('ö')
        expect(report[:single_pass_upper]).to include(tokens: 2)
        expect(report[:assumptions]).to include(upper_token_basis: :utf8_byte_pairs, input_screen_bytes: 8191,
                                                request_screen_bytes: 300_000)
        expect(estimate.uncertainties).not_to include(:input_limits_unknown)
      end
    end
  end

  context 'with an OpenAI model outside the tokenizer list' do
    let(:target) { destination.new('openai', 'text-embedding-next', 1536, 'system', credential) }

    it 'claims no token bound and no input screen' do
      add('ö')
      expect(report[:single_pass_upper]).to include(tokens: nil, credits: nil)
      expect(report[:assumptions]).to include(upper_token_basis: :unknown, input_screen_bytes: nil, request_screen_bytes: nil)
      expect(report[:total]).to include(requests: 1, input_risks: nil)
      expect(estimate.uncertainties).to include(:input_limits_unknown)
    end
  end

  it 'reports no shortfall when the quote uses exactly what remains' do
    create(:ai_usage, organisation:, ai_credential: credential, credits_used: 11)
    add('x' * 4000)
    expect(report[:quota]).to include(remaining_to_limit: 1)
    expect(report[:pricing]).to include(quota_credits: 1)
    expect(estimate.uncertainties).not_to include(:quota_shortfall)
  end

  it 'never reports a negative remainder above the limit' do
    create(:ai_usage, organisation:, ai_credential: credential, credits_used: 13)
    add('x')
    expect(report[:quota]).to include(state: :exhausted, remaining_to_limit: 0)
    expect(estimate.blockers).to eq([:quota_exhausted])
  end

  it 'distinguishes no work from an unknown price and charges no minimum block' do
    expect(report[:total]).to include(records: 0, tokens: 0, requests: 0, raw_vector_bytes: 0)
    expect(report[:pricing]).to include(basis: :empty, credits: 0, quota_credits: 0, micro_eur: '0.0')
    expect(report[:single_pass_upper]).to include(tokens: 0, credits: 0, micro_eur: 0)
    expect(report[:overall_upper]).to include(credits: 0, quota_credits: 0, micro_eur: 0)
    expect(estimate.uncertainties).to be_empty
  end

  context 'with no selected access' do
    let(:target) { destination.new(nil, nil, nil, nil, nil) }

    it 'keeps volume but leaves target-specific values open' do
      add('one')
      expect(report[:total]).to include(records: 1, characters: 3, requests: nil, raw_vector_bytes: nil)
      expect(report[:pricing]).to include(basis: :unknown, micro_eur: nil, quota_credits: nil)
      expect(report[:quota]).to include(state: :unknown)
      expect(estimate.uncertainties).to include(:price_unavailable)
    end
  end

  context 'with an own compatible access' do
    let(:target) { destination.new('openai_compatible', 'text-embedding-3-small', 3072, 'own', nil) }

    it 'leaves external fees and token bounds unknown even when the name resembles another model' do
      101.times { add('one') }
      expect(report[:total]).to include(requests: 2, raw_vector_bytes: 1_241_088)
      expect(report[:pricing]).to include(basis: :external, micro_eur: nil, credits: 1, quota_credits: 0)
      expect(report[:single_pass_upper]).to include(tokens: nil, credits: nil, micro_eur: nil, quota_credits: 0)
      expect(report[:quota]).to include(state: :not_counted)
      expect(estimate.uncertainties).to include(:external_price, :input_limits_unknown)
    end
  end

  context 'with an unmetered system access' do
    let(:credential) { create(:ai_credential, :not_metered) }

    it 'does not use the internal accounting fallback when the price is missing' do
      add('x')
      expect(report[:pricing]).to include(basis: :unknown, micro_eur: nil, quota_credits: 0)
      expect(report[:single_pass_upper]).to include(tokens: 1, credits: 1, micro_eur: nil)
      expect(estimate.uncertainties).to include(:price_unavailable)
    end

    it 'retains an explicit zero tariff' do
      credential.update!(embedding_cost_per_1m_cents: 0)
      add('x')
      expect(report[:pricing]).to include(basis: :zero_rate, micro_eur: '0.0', credits: 1, quota_credits: 0)
      expect(report[:single_pass_upper]).to include(micro_eur: 0)
      expect(estimate.uncertainties).not_to include(:price_unavailable)
    end
  end

  context 'with Vertex' do
    let(:credential) { create(:ai_credential, :google) }
    let(:target) { destination.new('google', 'gemini-embedding-001', 768, 'system', credential) }

    it 'counts one predict per text, screens very long inputs and never claims a tokenizer guarantee' do
      100.times { add('abc') }
      add('x' * 9000)
      expect(report[:total]).to include(records: 101, requests: 101, tokens: 2350, input_risks: 1,
                                        raw_vector_bytes: 310_272)
      expect(report[:pricing]).to include(micro_eur: '47.0', credits: 3)
      expect(report[:single_pass_upper]).to include(tokens: nil, credits: nil, micro_eur: nil)
      expect(estimate.uncertainties).to include(:input_limit_risk)
    end

    it 'flags a text only above the Vertex input screen, not at it' do
      add('x' * described_class::VERTEX_INPUT_SCREEN)
      expect(estimate.report[:total][:input_risks]).to eq(0)
      add('x' * (described_class::VERTEX_INPUT_SCREEN + 1))
      expect(estimate.report[:total][:input_risks]).to eq(1)
    end
  end

  it 'checks the counted quota for this month in this organisation including its buffer' do
    create(:ai_usage, organisation:, ai_credential: credential, credits_used: 11)
    create(:ai_usage, organisation:, ai_credential: credential, credits_used: 10, used_at: 1.month.ago)
    create(:ai_usage, ai_credential: credential, credits_used: 20)
    add('x' * 4001)
    expect(report[:quota]).to include(state: :grace, budget: 10, buffer: 2, used: 11, remaining_to_limit: 1)
    expect(estimate.uncertainties).to include(:quota_shortfall)
    expect(estimate.blockers).to be_empty
  end

  it 'rejects a malformed zero price on a quota credential and keeps the tariff visible' do
    credential.update_column(:embedding_cost_per_1m_cents, 0)
    add('x')
    expect(report[:pricing]).to include(basis: :unknown, micro_eur: nil, credits: 1, quota_credits: 1)
    expect(estimate.uncertainties).to include(:price_unavailable)
  end

  it 'rounds an exact single-pass bound up even beyond floating point precision' do
    # One extra byte starts a block even when Float could no longer distinguish it.
    bytes = (2**54 * 1000) + 1
    estimate.add(input.new('Fragment', bytes, bytes))
    expect(report[:single_pass_upper]).to include(credits: (2**54) + 1, micro_eur: (2**54 * 30) + 1)
  end

  it 'blocks at the actual limit, independent of the estimate' do
    create(:ai_usage, organisation:, ai_credential: credential, credits_used: 12)
    add('x')
    expect(estimate.blockers).to include(:quota_exhausted)
    expect(report[:quota]).to include(state: :exhausted, remaining_to_limit: 0)
    expect(report[:pricing]).to include(micro_eur: '0.03')
  end
end
