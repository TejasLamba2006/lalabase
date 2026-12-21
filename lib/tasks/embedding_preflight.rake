# frozen_string_literal: true

namespace :embeddings do
  desc 'Inspect one organisation locally without rebuilding the index (ORGANISATION_ID, optional LOCALE=de|en)'
  task :preflight, [:organisation_id] => :environment do |_, args|
    locale = ENV.fetch('LOCALE', I18n.locale.to_s)
    message_locale = locale == 'en' ? :en : :de
    raise Embeddings::Preflight::InvalidOrganisation unless %w[en de].include?(locale) && args.extras.empty?

    result = Embeddings::Preflight.call(organisation_id: args[:organisation_id])
    groups = result.fetch(:owners).values + result.fetch(:inputs).values
    counts = groups.flat_map(&:values).flat_map(&:keys)
    reasons = result.values_at(:blockers, :uncertainties).flatten | counts | result.fetch(:findings).keys
    summary = I18n.t!("embedding_preflight.status.#{result.fetch(:status)}", locale:)
    explanations = reasons.index_with { |reason| I18n.t!("embedding_preflight.reasons.#{reason}", locale:) }
    puts JSON.pretty_generate(result.merge(summary:, explanations:))
  rescue Embeddings::Preflight::InvalidOrganisation
    warn I18n.t('embedding_preflight.usage', locale: message_locale)
    exit 64
  rescue StandardError
    warn I18n.t('embedding_preflight.error', locale: message_locale)
    exit 1
  end
end
