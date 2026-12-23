# frozen_string_literal: true

require 'rails_helper'

# The decisions the notice and the check page take on the plain values of
# Embeddings::Lifecycle::Review: which models are told apart, which reason a
# closed way names, and which quota state the estimate is said in.
RSpec.describe EmbeddingReviewHelper do
  around { |example| I18n.with_locale(:en) { example.run } }

  def stamp(model, dims: 1536)
    Embeddings::Lifecycle::Review::Stamp.new(provider: 'openai', model:, dims:, profile: 'v1:native')
  end

  def overview(active:, approved:, proposed:)
    Embeddings::Lifecycle::Review::Overview.new(
      state: :changed, reason: nil, active:, proposed:, approved:, changes: [], search: nil, indexing: nil, gap: false,
      later: false, next_step: nil, order_scope: nil, ai_enabled: true
    )
  end

  def estimate(quota:, basis: :tariff, short: false)
    Embeddings::Lifecycle::Review::Estimate.new(records: 10, credits: 5, basis:, quota:, remaining: nil, short:, incomplete: false)
  end

  describe '#embedding_review_models' do
    let(:red) { stamp('vectors-red') }
    let(:blue) { stamp('vectors-blue') }

    it 'names the proposed model only where it is neither the active nor the approved one' do
      expect(helper.embedding_review_models(overview(active: red, approved: nil, proposed: red))).to eq([[:active, red]])
      expect(helper.embedding_review_models(overview(active: red, approved: blue, proposed: blue)))
        .to eq([[:active, red], [:approved, blue]])
      third = stamp('vectors-green')
      expect(helper.embedding_review_models(overview(active: red, approved: blue, proposed: third)))
        .to eq([[:active, red], [:approved, blue], [:proposed, third]])
    end

    it 'takes the same name in another length for another model' do
      longer = stamp('vectors-red', dims: 3072)
      expect(helper.embedding_review_models(overview(active: red, approved: nil, proposed: longer)))
        .to eq([[:active, red], [:proposed, longer]])
    end

    it 'leaves out what is missing and does not take a missing approval for the proposal' do
      expect(helper.embedding_review_models(overview(active: nil, approved: nil, proposed: blue))).to eq([[:proposed, blue]])
      expect(helper.embedding_review_models(overview(active: nil, approved: nil, proposed: nil))).to eq([])
    end
  end

  describe '#embedding_review_closed' do
    def way(reason)
      Embeddings::Lifecycle::Review::Way.new(stamp: nil, package_id: nil, reason:, recipient: nil)
    end

    let(:closed) { 'Semantic search does not answer at the moment.' }

    it 'adds the reason the state has not named yet' do
      expect(helper.embedding_review_closed(:search, way(:quota), named: [:access]))
        .to eq("#{closed} The monthly AI quota is used up.")
    end

    it 'leaves out a reason the state named, and one that is not known' do
      expect(helper.embedding_review_closed(:search, way(:quota), named: [:quota])).to eq(closed)
      expect(helper.embedding_review_closed(:search, way(:unclear), named: [])).to eq(closed)
    end

    it 'says the task the way is for' do
      expect(helper.embedding_review_closed(:indexing, way(:quota), named: []))
        .to start_with('New content is currently not being prepared for semantic search.')
    end
  end

  describe '#embedding_review_quota' do
    it 'keeps every state of the quota that decides by itself, whatever the estimate' do
      %i[grace exhausted unknown not_counted].each do |state|
        [[:tariff, true], [:tariff, false], [:unknown, true]].each do |basis, short|
          expect(helper.embedding_review_quota(estimate(quota: state, basis:, short:))).to eq(state)
        end
      end
    end

    it 'says unknown for a counted quota without a basis, and short or within by the estimate' do
      expect(helper.embedding_review_quota(estimate(quota: :within, basis: :unknown, short: true))).to eq(:unknown)
      expect(helper.embedding_review_quota(estimate(quota: :within, short: true))).to eq(:short)
      expect(helper.embedding_review_quota(estimate(quota: :within, short: false))).to eq(:within)
    end
  end
end
