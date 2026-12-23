# frozen_string_literal: true

# What the AI settings show of a change of the embedding model: the notice on
# the access page and the page that checks one choice. Both get plain values
# from Embeddings::Lifecycle::Review and say them in the reader's language.
module EmbeddingReviewHelper
  EMBEDDING_REVIEW_SCOPE = 'views.organisations.ai_overview.model_change'
  # Icon and edge of the notice, by the state it is about.
  EMBEDDING_REVIEW_TONES = {
    setup: %w[bi-info-circle border-cream-300], unavailable: %w[bi-exclamation-triangle border-amber-300],
    current: %w[bi-check-circle border-cream-300], changed: %w[bi-arrow-left-right border-amber-300],
    approved: %w[bi-hourglass border-cream-300], building: %w[bi-hourglass-split border-cream-300],
    ready: %w[bi-check2-square border-cream-300], paused: %w[bi-pause-circle border-amber-300],
    unclear: %w[bi-question-circle border-amber-300]
  }.freeze
  # States in which the page of the current choice has more to say than the notice.
  EMBEDDING_REVIEW_DETAILS = { changed: :check_link, unavailable: :details_link, approved: :details_link, building: :details_link,
                               ready: :details_link, paused: :details_link }.freeze
  MICRO_EUR_DECIMALS = 6

  def embedding_review_text(key, **)
    t("#{EMBEDDING_REVIEW_SCOPE}.#{key}", **)
  end

  def embedding_provider_label(name)
    AiCredential.provider_display_names.fetch(name, name)
  end

  def embedding_profile_label(profile)
    embedding_review_text("profiles.#{profile.delete_prefix('v1:')}")
  end

  # One line for a model: the same name at another provider or in another
  # length is another model for the search.
  def embedding_model_line(stamp)
    return embedding_review_text('models.none') unless stamp

    embedding_review_text('stamp.line', model: stamp.model, provider: embedding_provider_label(stamp.provider), dims: stamp.dims)
  end

  # Every model the notice has to tell apart, each once: what answers, what was
  # approved and what the choice names, where that is yet another one.
  def embedding_review_models(overview)
    rows = [[:active, overview.active], [:approved, overview.approved]]
    rows << [:proposed, overview.proposed] unless [overview.active, overview.approved].compact.include?(overview.proposed)
    rows.select { |_, stamp| stamp }
  end

  # Whether the search answers, said beside every state that has an active model.
  # The reason is left out where the state has named it already.
  def embedding_review_search(overview)
    return embedding_review_text('search_open') unless overview.search.reason

    embedding_review_closed(:search, overview.search, named: [overview.reason])
  end

  # Where new contents go, on the page of one choice: nil while the way is open.
  # The gap has a sentence of its own there.
  def embedding_review_indexing(check)
    embedding_review_closed(:indexing, check.indexing, named: [check.search.reason, (:gap if check.gap)]) if check.indexing.reason
  end

  # While contents may be missing, new ones are prepared for the active model alone, and only
  # as long as the choice in force names it. Whether this choice would end that.
  def embedding_review_ends_indexing?(check)
    check.gap && check.verdict == :choosable && check.candidate.nil? && check.indexing.reason.nil? && %i[building ready].exclude?(check.state)
  end

  # named: the reasons that stand beside it already. One without words of its own is left out.
  def embedding_review_closed(task, way, named:)
    reason = way.reason unless [:unclear, *named].include?(way.reason)
    [embedding_review_text("#{task}_closed"), (embedding_review_text("reasons.#{reason}") if reason)].compact.join(' ')
  end

  # The page that checks the choice in force. The own configuration is named by
  # an empty value: a missing one is no choice.
  def embedding_review_path(organisation, package, mode: nil)
    confirm_package_organisation_ai_settings_path(organisation, ai_package_id: package&.id.to_s, package_mode: mode)
  end

  # The recipients of the access page, with the search as its own state says it
  # is served and not as the standard index would be.
  def ai_recipients_with_review(organisation, overview)
    recipients = Lalabase::Llm::Factory.activation_recipients(organisation).except(:search, :indexing)
    regions = Lalabase::Llm::Factory.activation_regions(organisation).except(:search, :indexing)
    open = { search: overview.search, indexing: overview.indexing }.reject { |_, way| way.reason }
    packages = AiPackage.includes(:embedding_credential).where(id: open.values.filter_map(&:package_id)).index_by(&:id)
    open.each do |task, way|
      recipients[task], regions[task] = embedding_review_recipient(organisation, packages[way.package_id], way.stamp)
    end
    [recipients.compact, regions]
  end

  # Who gets the texts for a model through the access of a package, and where
  # that is. nil without an access.
  def embedding_review_recipient(organisation, package, stamp)
    stamp && Lalabase::Llm::Factory.generation_recipient(organisation, package:, stamp:)
  end

  # The recipient of the active model can only be named while the access it was
  # approved for is still the same one. package: whose access that was.
  def embedding_review_today(organisation, check, package)
    return :unknown unless check.today&.known

    embedding_review_recipient(organisation, package, check.active)
  end

  # What the quota means for the estimate, in one word of the texts. In its
  # grace the budget itself is used up. Without a price there is no estimate it
  # could be held against.
  def embedding_review_quota(estimate)
    return estimate.quota if %i[exhausted unknown not_counted].include?(estimate.quota)
    return :unknown if estimate.basis == :unknown

    estimate.short || estimate.quota == :grace ? :short : :within
  end

  # An amount in the one unit its price was named in. Euros keep two decimals
  # and as many more as the amount has.
  def embedding_review_amount(units, unit)
    return embedding_review_text("check.units.#{unit}_amount", number: number_with_delimiter(units), count: units) unless unit == 'micro_eur'

    amount = BigDecimal(units) / (10**MICRO_EUR_DECIMALS)
    number_to_currency(amount, unit: '€', precision: [2, amount.scale].max)
  end
end
