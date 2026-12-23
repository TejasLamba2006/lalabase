# frozen_string_literal: true

# Display of the organisation's AI settings.
module AiConfigurationHelper
  # Distinct processing regions must stay visible even for the same recipient.
  def ai_activation_recipients(organisation, recipients, regions: nil)
    regions ||= Lalabase::Llm::Factory.activation_regions(organisation)
    recipients.group_by { |task, label| [label, regions[task]] }.transform_values do |pairs|
      pairs.map { |task, _| t("views.organisations.ai_overview.activation.tasks.#{task}") }.join(', ')
    end
  end

  def ai_processing_location(region)
    return t('views.organisations.ai_settings.search.location_unknown') if region.blank?

    region = region.upcase if %w[eu us].include?(region)
    t('views.organisations.ai_settings.search.location', region:)
  end

  # `space: :configured` with a `package:` judges the destination a selection would write to.
  def ai_search_problem(organisation, space: :active, package: :current)
    reason = Lalabase::Llm::Factory.embedding_failure(organisation, space:, package:)
    return unless reason

    state = reason == :not_configured ? :not_configured : :unavailable
    t("views.organisations.ai_settings.search.#{state}")
  end

  # A prompt prevents the browser from submitting the first listed model
  # implicitly. A saved choice stays selected even if the list is unavailable.
  def ai_model_options(catalogue)
    outside = catalogue.chosen_outside_list
    options = []
    options << [t('views.organisations.ai_overview.configuration.model_prompt'), ''] if catalogue.chosen.blank?
    options << [t('views.organisations.ai_overview.configuration.model_not_listed_option', model: outside), outside] if outside
    options + catalogue.models.map { |model| [ai_model_name(model), model.id] }
  end

  # A model as a person reads it, with the name a request sends where the two differ.
  def ai_model_name(model)
    model.label == model.id ? model.id : "#{model.label} (#{model.id})"
  end

  def ai_current_model_line(catalogue)
    return t('shared.ai.unavailable.missing_model') if catalogue.chosen.blank?

    listed = catalogue.models.find { |model| model.id == catalogue.chosen }
    t('views.organisations.ai_overview.configuration.current_model', model: listed ? ai_model_name(listed) : catalogue.chosen)
  end

  def ai_chat_problem_hint(reason)
    # A legacy provider identifier is free text. Never reflect it in the page.
    reason = :missing_provider if reason == :unsupported_provider
    reason = :no_chat_access if reason == :no_credential
    t("shared.ai.unavailable.#{reason}")
  end

  def ai_package_selection_hint(package)
    tier = package.default_selection_tier
    ai_chat_selection_hint(tier: tier.label, recipient: Lalabase::Llm::Factory.tier_recipient_label(tier), model: tier.effective_chat_model)
  end

  # A rejected selection returns to the pane that contained the form.
  # The mode is only for navigation and never part of the choice itself.
  def ai_package_selection_fields(organisation, package:, mode:, **options)
    Actors::SelectAiPackage.selection_params(organisation, package:, **options).merge(package_mode: mode).compact
  end

  def ai_deselection_hint(organisation)
    ai_chat_selection_hint(recipient: Lalabase::Llm::Factory.own_chat_recipient_label(organisation))
  end

  def ai_chat_selection_hint(recipient:, tier: nil, model: nil)
    return t('views.organisations.ai_settings.packages.card.selection_tier', tier:, recipient:, model:) if tier
    return t('views.organisations.ai_settings.packages.custom.after_without_chat') if recipient.blank?

    t('views.organisations.ai_settings.packages.custom.after_with_chat', recipient: recipient)
  end
end
