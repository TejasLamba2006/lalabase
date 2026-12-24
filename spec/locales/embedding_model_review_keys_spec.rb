# frozen_string_literal: true

require 'rails_helper'

# What: the words of the review of the search model in the AI settings.
# Type: Architecture spec (locale files against the lists of the code).
# Contract: whatever the review can answer has its line in both languages, and
#   no line stands for a word it cannot answer. A missing one would show the
#   German text on an English page, or the name of a key.
RSpec.describe 'Texts of the search model review' do
  let(:review) { Embeddings::Lifecycle::Review }

  # The answers that stand in the code as words of their own, not in a constant.
  let(:words) do
    { 'states' => EmbeddingReviewHelper::EMBEDDING_REVIEW_TONES.keys,
      'next_steps' => EmbeddingReviewHelper::EMBEDDING_REVIEW_TONES.keys + %i[ai_disabled quota gap operator held],
      'reasons' => review::REASONS.values + review::PAUSED.values + %i[held in_flight unclear],
      'profiles' => %i[native dimensions output_dimensionality],
      'outcomes' => %i[approved unchanged refused unreviewed],
      'check.verdicts' => %i[approvable refused unavailable setup ordered occupied unchanged choosable separate],
      'check.changes' => %i[model dims profile recipient recipient_unknown],
      'check.basis' => %i[external unknown empty],
      'check.quota' => %i[not_counted unknown within short grace exhausted],
      'check.units' => %i[credits micro_eur credits_amount] }
  end

  %i[de en].each do |locale|
    it "has one #{locale} line for every word, and none for another" do
      words.each do |group, keys|
        lines = I18n.t("#{EmbeddingReviewHelper::EMBEDDING_REVIEW_SCOPE}.#{group}", locale:, fallback: false)
        expect(lines.keys).to match_array(keys.uniq.map(&:to_sym)), "#{group}: #{lines.keys.map(&:to_s).sort} instead of #{keys.uniq.map(&:to_s).sort}"
        expect(lines.values.map(&:keys)).to all(eq(%i[title body])) if group == 'states'
      end
    end
  end
end
