# frozen_string_literal: true

require 'rails_helper'

# Exercise the actual settings forms, the commit that starts a build, and the
# serialized jobs that can outlive that decision. Only the HTTP socket is fake.
RSpec.describe 'Search when changing AI packages', :ci_guard, :chat_wire, :real_transactions,
               :aggregate_failures, type: :request do
  let(:admin) { create(:user, language_preference: locale) }
  let(:locale) { 'de' }
  let!(:standard) { create(:ai_credential, :active, :eu_company, region: 'eu', access_token: wire.key('standard')) }
  let(:access) do
    create(:ai_credential, :openai_compatible, :eu_company, access_token: wire.key('package'),
                                                            api_base: 'https://vectors.example.com/v1')
  end
  let(:package) { publish(access, 'package-vector') }
  let(:organisation) { create(:organisation, ai_package: package, ai_package_tier_key: 'fast') }
  let(:select_path) { select_package_organisation_ai_settings_path(organisation) }
  let(:custom_path) { organisation_ai_settings_path(organisation, package_mode: 'custom') }
  let(:active) { in_org { Embeddings::EnsureSpace.call(organisation:) } }
  let(:content) { in_org { create(:project_capability, project: create(:project, organisation:)) } }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    in_org do
      create(:membership, user: admin, organisation:, active: true, role: create(:admin_role, organisation:))
      organisation.update!(active_embedding_space_id: active.id)
      create(:content_embedding, organisation:, embeddable: content, **active.triple)
    end
    sign_in admin
    clear_enqueued_jobs
    allow(EmbeddingProcessingJob).to receive(:perform_later).and_call_original
    allow(ProjectIndexerJob).to receive(:perform_later).and_call_original
  end

  def in_org(&)
    ActsAsTenant.with_tenant(organisation, &)
  end

  def publish(credential, model)
    create(:ai_package, :with_tiers, active: true, embedding_credential: credential,
                                     embedding_model: model, embedding_dims: 1536)
  end

  def save_own_chat
    path = organisation_ai_configuration_path(organisation)
    patch path, params: { ai_provider: 'anthropic', ai_access_token: wire.key('own') }
    expect(response).to redirect_to(path)
    patch path, params: { ai_provider: 'anthropic', preferred_chat_model: 'claude-test' }
    expect(response).to redirect_to(path)
    expect(organisation.reload.ai_package_id).to eq(package.id)
    expect(organisation.embedding_provider).to be_nil
    expect(organisation.embedding_access_token.present?).to be(false)
    expect(in_org { Activity.where(actor: admin, action: AiProtocolActions::CONFIGURATION_CHANGED).count }).to eq(2)
  end

  def state
    in_org do
      {
        pointer: organisation.reload.active_embedding_space_id,
        spaces: EmbeddingSpace.order(:id).map do |row|
          [row.id, row.triple, row.ai_credential_id, row.api_base, row.organization_id, row.access_token.present?,
           row.retired_at, row.updated_at]
        end,
        vectors: ContentEmbedding.order(:id).pluck(:id, :indexed, :embedded_at, :updated_at, Arel.sql('md5(embedding::text)'))
      }
    end
  end

  def selection_fields(page)
    form = page.at_css(%(form[action="#{select_path}"]))
    form.css('input[type="hidden"]').to_h { |input| [input['name'], input['value']] }
  end

  # Some changes have a separate confirmation page. Follow the actual route
  # and read only the section containing the action the administrator takes.
  def preview
    get custom_path
    expect(response).to have_http_status(:ok)
    pane = Nokogiri::HTML(response.body).at_css('#ai_package_custom')
    link = pane.at_css('a[href*="confirm_package"]')
    return pane unless link

    get link['href']
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body)
  end

  def expect_no_build(original)
    expect(state).to eq(original)
    expect(enqueued_jobs.pluck(:job)).to be_empty
    expect(wire.calls).to be_empty
    expect(wire.requested_dimensions).to be_empty
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used, :credits_used)).to be_empty
  end

  def package_choices
    in_org { Activity.where(action: AiProtocolActions::PACKAGE_SELECTED).pluck(:actor_id, :parameters) }
  end

  def deselect
    post select_path, params: selection_fields(preview)
    expect(response).to redirect_to(custom_path)
    expect_deselection
  end

  def expect_deselection
    expect(organisation.reload.ai_package_id).to be_nil
    expect(organisation.ai_package_tier_key).to be_nil
    expect(organisation.embedding_provider).to be_nil
    expect(organisation.embedding_access_token.present?).to be(false)
    expect(organisation.ai_package_selected_by_id).to eq(admin.id)
    expect(organisation.ai_package_selected_at).to be_present
    expect(Lalabase::Llm::Factory.chat_provider_name(organisation)).to eq('anthropic')
    expect(package_choices).to contain_exactly([admin.id, hash_including(
      'from_package_id' => package.id, 'from_tier_key' => 'fast', 'to_package_id' => nil,
      'to_tier_key' => nil, 'embedding_lane_moved' => false
    )])
  end

  def expect_stale_form_refused(fields, original)
    before = organisation.reload.slice(:ai_package_id, :ai_package_tier_key, :ai_package_selected_at, :ai_package_selected_by_id)
    post select_path, params: fields
    expect(response).to be_redirect
    expect(flash[:alert]).to eq(I18n.t('activerecord.errors.models.organisation.attributes.ai_package.stale_selection'))
    expect(organisation.reload.slice(*before.keys)).to eq(before)
    expect(organisation.ai_package_id).to eq(package.id)
    expect(package_choices).to be_empty
    expect_no_build(original)
    drain_enqueued_jobs
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect_no_build(original)
  end

  def search
    in_org { Lalabase::QueryEmbedding.embed('sample', organisation.reload) }
  end

  shared_examples 'leaving the package for own chat' do
    it 'explains full text before confirmation and keeps search spaces untouched through the next worker sweep' do
      original = state
      save_own_chat
      page = preview
      text = page.text.squish
      notice = locale == 'de' ? 'Semantische Suche nicht eingerichtet' : 'Semantic search is not set up'
      expect(text.include?(notice)).to be(true), "Missing notice: #{notice}"
      expect(text.match?(/Volltext|full[- ]text/i)).to be(true)
      expect(text.include?('Anthropic')).to be(true)
      %w[cost_heading search_body].each do |key|
        claim = I18n.t("views.organisations.ai_settings.packages.switch.#{key}", locale:)
        expect(text.include?(claim)).to be(false), "Unexpected switch claim: #{key}"
      end
      expect(organisation.reload.ai_package_id).to eq(package.id)
      expect(package_choices).to be_empty
      expect_no_build(original)

      post select_path, params: selection_fields(page)
      expect(response).to redirect_to(custom_path)
      expect_deselection
      expect_no_build(original)
      drain_enqueued_jobs
      expect_no_build(original)

      Embeddings::SwitchWatcherJob.perform_now
      expect_no_build(original)
      drain_enqueued_jobs
      expect_no_build(original)

      expect { search }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
      expect_no_build(original)
    end
  end

  context 'with only the package space' do
    include_examples 'leaving the package for own chat'
  end

  context 'with a retained, unbound space' do
    let(:locale) { 'en' }

    before do
      in_org do
        retired = create(:embedding_space, organisation:, retired_at: 1.day.ago)
        create(:content_embedding, organisation:, embeddable: content, indexed: false, **retired.triple)
      end
    end

    include_examples 'leaving the package for own chat'
  end

  context 'when the unbound active space matches the default' do
    let(:package) { publish(standard, 'text-embedding-3-small') }

    before { in_org { active.update!(ai_credential_id: nil) } }

    include_examples 'leaving the package for own chat'

    it 'does not resume semantic search on reactivation' do
      save_own_chat
      original = state
      deselect
      post deactivate_organisation_ai_settings_path(organisation)
      expect(organisation.reload.ai_enabled?).to be(false)
      post activate_organisation_ai_settings_path(organisation)
      expect(organisation.reload.ai_enabled?).to be(true)
      expect(organisation.ai_available_for?(:chat)).to be_available
      expect(organisation.ai_available_for?(:semantic_search)).not_to be_available
      expect { search }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
      expect_no_build(original)
    end

    it 'rechecks a queued rebuild, watcher, retirement and retention sweep after deselection' do
      save_own_chat
      organisation.update!(embedding_retention_limit: 1)
      old = in_org do
        row = create(:embedding_space, organisation:, embedding_model: 'retiring', retired_at: 1.hour.ago)
        create(:content_embedding, organisation:, embeddable: content, **row.triple)
        create(:project_capability, project: content.project, organisation:)
        row
      end
      original = state
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(Embeddings::OrphanGcJob::RETENTION_ENFORCE_ENV).and_return('1')
      Embeddings::ReindexOrganisationJob.perform_later(organisation)
      Embeddings::SwitchWatcherJob.perform_later
      Embeddings::RetireSpaceJob.perform_later(organisation.id, old.id)
      Embeddings::OrphanGcJob.perform_later

      deselect
      perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob)
      expect(wire.calls).to be_empty
      expect(state).to eq(original)
      perform_enqueued_jobs(only: Embeddings::SwitchWatcherJob)
      expect(state).to eq(original)
      perform_enqueued_jobs(only: Embeddings::RetireSpaceJob)
      expect(state).to eq(original)
      # The global sweep deliberately runs the same orphan count once per
      # fragmentable type. It is the retention decision that matters here.
      Prosopite.pause { perform_enqueued_jobs(only: Embeddings::OrphanGcJob) }
      expect(performed_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob, Embeddings::SwitchWatcherJob,
                                                Embeddings::RetireSpaceJob, Embeddings::OrphanGcJob])
      expect_no_build(original)
    end
  end

  it 'uses the current choice inside the actor lock and leaves no build behind the outer commit' do
    save_own_chat
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('removed'),
                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    stale = Organisation.find(organisation.id)
    organisation.update!(embedding_provider: nil, embedding_access_token: nil, embedding_model: nil, embedding_dims: nil)
    fields = selection_fields(preview).symbolize_keys
    original = state

    Organisation.transaction do
      result = Actors::SelectAiPackage.call(organisation: stale, params: fields, current_user: admin)
      expect(result.success?).to be(true)
      expect_deselection
      expect_no_build(original)
    end
    expect_no_build(original)
    drain_enqueued_jobs
    expect_no_build(original)
  end

  it 'cannot silently turn on a separate own search access added behind the package after preview' do
    save_own_chat
    original = state
    fields = selection_fields(preview)
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('new-own-search'),
                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536)

    expect_stale_form_refused(fields, original)
  end

  it 'does not treat an unresolvable destination as a paid switch either' do
    standard.update!(active: false)
    save_own_chat
    original = state
    page = preview
    heading = I18n.t('views.organisations.ai_settings.packages.switch.cost_heading')
    expect(page.text.squish.include?(heading)).to be(false)
    post select_path, params: selection_fields(page)
    expect_deselection
    expect_no_build(original)
  end

  it 'does not authorize a different recipient substituted after the package preview' do
    target = publish(standard, 'text-embedding-3-small')
    original = state
    get confirm_package_organisation_ai_settings_path(organisation, ai_package_id: target.id)
    expect(response).to have_http_status(:ok)
    fields = selection_fields(Nokogiri::HTML(response.body))
    replacement = create(:ai_credential, :openai_compatible, :eu_company, access_token: wire.key('replacement'),
                                                                          api_base: 'https://replacement.example.com/v1')
    target.update!(embedding_credential: replacement, embedding_model: 'replacement-vector')
    expect_stale_form_refused(fields, original)
  end

  it 'searches the selected package and reaches exactly the chosen chat after deselection' do
    save_own_chat
    expect(search.size).to eq(1536)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings package-vector package]])
    expect(wire.requested_dimensions).to eq([nil])
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['semantic_search', access.id, 3, 1]])
    wire.calls.clear
    wire.requested_dimensions.clear
    post select_path, params: selection_fields(preview)
    in_org do
      Lalabase::Llm::Factory.for_feature(:chat, organisation.reload).chat(messages: [{ role: 'user', content: 'Test' }])
    end
    expect(wire.calls).to eq([%w[POST api.anthropic.com /v1/messages claude-test own]])
  end

  def confirmation(target)
    get confirm_package_organisation_ai_settings_path(organisation, ai_package_id: target.id)
    expect(response).to have_http_status(:ok)
    selection_fields(Nokogiri::HTML(response.body))
  end

  it 'keeps the previous recipient for reads until the confirmed new index is ready' do
    target = publish(standard, 'text-embedding-3-small')
    original = state
    fields = confirmation(target)
    expect_no_build(original)
    post select_path, params: fields
    expect(response).to be_redirect
    expect(organisation.reload.ai_package_id).to eq(target.id)
    expect(package_choices).to contain_exactly([admin.id, hash_including(
      'from_package_id' => package.id, 'to_package_id' => target.id, 'embedding_lane_moved' => true
    )])
    expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob])
    destination = in_org { EmbeddingSpace.find_by!(ai_credential_id: standard.id) }
    expect(state[:pointer]).to eq(active.id)
    expect(state[:spaces].size).to eq(2)
    expect(state[:vectors]).to eq(original[:vectors])
    expect(wire.calls).to be_empty

    expect(search.size).to eq(1536)
    previous_call = %w[POST vectors.example.com /v1/embeddings package-vector package]
    new_call = %w[POST api.openai.com /v1/embeddings text-embedding-3-small standard]
    expect(wire.calls).to eq([previous_call])
    perform_enqueued_jobs(only: Embeddings::ReindexOrganisationJob)
    expect(state[:pointer]).to eq(active.id)
    expect(state[:vectors].size).to eq(2)
    expect(search.size).to eq(1536)
    expect(wire.calls).to eq([previous_call, new_call, previous_call])

    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect(state[:pointer]).to eq(destination.id)
    expect(in_org { active.reload.retired_at }).to be_present
    expect(search.size).to eq(1536)
    expect(wire.calls).to eq([previous_call, new_call, previous_call, new_call])
    expect(wire.requested_dimensions).to eq([nil, 1536, nil, 1536])
    expect(AiUsage.order(:created_at).pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['semantic_search', access.id, 3, 1], ['document_indexing', standard.id, 3, 1],
              ['semantic_search', access.id, 3, 1], ['semantic_search', standard.id, 3, 1]])
  end

  def choose_thorough(current)
    get organisation_ai_settings_path(organisation)
    options = Nokogiri::HTML(response.body).at_css("[data-tier-switch='#{current.id}']")
    post select_path, params: selection_fields(options)
  end

  it 'allows a tier change without an embedding migration' do
    original = state
    choose_thorough(package)
    expect(organisation.reload.ai_package_id).to eq(package.id)
    expect(organisation.ai_package_tier_key).to eq('thorough')
    expect(package_choices).to be_empty
    expect(in_org { Activity.where(action: AiProtocolActions::TIER_SELECTED).pluck(:actor_id, :parameters) })
      .to contain_exactly([admin.id, hash_including('to_tier_key' => 'thorough', 'embedding_lane_moved' => false)])
    expect_no_build(original)
  end

  it 'allows leaving a withdrawn package without a search target' do
    package.update!(active: false)
    original = state
    save_own_chat
    deselect
    expect_no_build(original)
    drain_enqueued_jobs
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect_no_build(original)
  end

  it 'cannot skip the confirmation for a new paid target by posting only its id and tier' do
    target = publish(standard, 'text-embedding-3-small')
    expect_stale_form_refused({ ai_package_id: target.id, ai_package_tier_key: 'fast' }, state)
  end

  it 'rechecks the destination after the outer commit before creating a space or enqueuing a rebuild' do
    target = publish(standard, 'text-embedding-3-small')
    fields = confirmation(target)
    original = state
    in_org do
      Organisation.transaction do
        result = Actors::SelectAiPackage.call(organisation:, params: fields, current_user: admin)
        expect(result).to be_success
        target.update!(embedding_credential: access, embedding_model: 'substituted-vector')
        expect_no_build(original)
      end
    end
    expect(organisation.reload.ai_package_id).to eq(target.id)
    expect_no_build(original)
    drain_enqueued_jobs
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect_no_build(original)
  end

  def expect_deployment_conflict(target)
    organisation.update!(active_embedding_space_id: nil)
    in_org { active.delete }
    original = state
    card = package_card(target)
    link = card.at_css('a[href*="confirm_package"]')
    if link
      get link['href']
    else
      post select_path, params: selection_fields(card)
    end
    expect(response).to be_redirect
    expect(flash[:alert]).to eq(I18n.t('activerecord.errors.models.organisation.attributes.ai_package.conflicting_deployment'))

    fields = Actors::SelectAiPackage.selection_params(organisation, package: target)
    result = Actors::SelectAiPackage.call(organisation:, params: fields, current_user: admin)
    expect(result.code).to eq(:conflicting_deployment)
    expect(organisation.reload.ai_package_id).to eq(package.id)
    expect(package_choices).to be_empty
    expect_no_build(original)
  end

  it 'does not silently mix two deployments with the same model when a historical space is missing' do
    other = create(:ai_credential, :openai_compatible, :eu_company, access_token: wire.key('other'),
                                                                    api_base: 'https://other.example.com/v1')
    expect_deployment_conflict(publish(other, 'package-vector'))
  end

  it 'starts a confirmed first search with no previous space or package' do
    organisation.update!(ai_package: nil, ai_package_tier_key: nil, active_embedding_space_id: nil)
    in_org do
      ContentEmbedding.delete_all
      active.delete
    end
    original = state
    target = publish(standard, 'text-embedding-3-small')
    fields = confirmation(target)
    expect_no_build(original)
    post select_path, params: fields
    expect(response).to be_redirect
    expect(organisation.reload.ai_package_id).to eq(target.id)
    expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob])
    destination = in_org { EmbeddingSpace.sole }
    expect(destination.ai_credential_id).to eq(standard.id)
    expect(wire.calls).to be_empty
    drain_enqueued_jobs
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect(state[:pointer]).to eq(destination.id)
    expect(state[:vectors].size).to eq(1)
    expect(search.size).to eq(1536)
    expect(wire.calls).to eq([%w[POST api.openai.com /v1/embeddings text-embedding-3-small standard]] * 2)
    expect(wire.requested_dimensions).to eq([1536, 1536])
    expect(AiUsage.order(:created_at).pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['document_indexing', standard.id, 3, 1], ['semantic_search', standard.id, 3, 1]])
  end

  it 'keeps an explicit own search access separate from the own chat and the operator default' do
    save_own_chat
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('own-search'),
                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    original = state
    page = preview
    expect(page.text.squish.include?('OpenAI')).to be(true)
    expect(page.text.squish.include?('Anthropic')).to be(true)
    expect(page.text.squish.include?(I18n.t('views.organisations.ai_settings.search.location_unknown'))).to be(true)
    expect_no_build(original)
    post select_path, params: selection_fields(page)
    expect(organisation.reload.ai_package_id).to be_nil
    expect(organisation.embedding_access_token == wire.key('own-search')).to be(true)
    expect(Lalabase::Llm::Factory.chat_provider_name(organisation)).to eq('anthropic')
    expect(package_choices).to contain_exactly([admin.id, hash_including(
      'from_package_id' => package.id, 'to_package_id' => nil, 'embedding_lane_moved' => true
    )])
    expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob])
    destination = in_org { EmbeddingSpace.find_by!(embedding_provider: 'openai') }
    expect(destination.ai_credential_id).to be_nil
    expect(destination.access_token == wire.key('own-search')).to be(true)
    expect(wire.calls).to be_empty
    drain_enqueued_jobs
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect(state[:pointer]).to eq(destination.id)
    expect(search.size).to eq(1536)
    expect(wire.calls).to eq([%w[POST api.openai.com /v1/embeddings text-embedding-3-small own-search]] * 2)
    expect(wire.requested_dimensions).to eq([1536, 1536])
    expect(AiUsage.order(:created_at).pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['document_indexing', nil, 3, 1], ['semantic_search', nil, 3, 1]])
  end

  it 'refuses a stale confirmation when the old search access has been disabled' do
    target = publish(standard, 'text-embedding-3-small')
    fields = confirmation(target)
    original = state
    access.update_columns(enabled: false)
    expect_stale_form_refused(fields, original)
  end

  it 'does not serve reads from the unfinished target if the old access fails during migration' do
    target = publish(standard, 'text-embedding-3-small')
    post select_path, params: confirmation(target)
    expect(organisation.reload.ai_package_id).to eq(target.id)
    expect(state[:pointer]).to eq(active.id)
    access.update_columns(enabled: false)
    expect { search }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
    expect(AiUsage.count).to be_zero
    drain_enqueued_jobs
    expect(wire.calls).to eq([%w[POST api.openai.com /v1/embeddings text-embedding-3-small standard]])
    expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['document_indexing', standard.id, 3, 1]])
  end

  it 'ignores a queued start after a newer action replaced the pointer inside the same commit' do
    target = publish(standard, 'text-embedding-3-small')
    fields = confirmation(target)
    original = state.merge(pointer: nil)
    in_org do
      Organisation.transaction do
        result = Actors::SelectAiPackage.call(organisation:, params: fields, current_user: admin)
        expect(result).to be_success
        Organisation.where(id: organisation.id).update_all(active_embedding_space_id: nil)
      end
    end
    expect(organisation.reload.ai_package_id).to eq(target.id)
    expect_no_build(original)
    drain_enqueued_jobs
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    expect_no_build(original)
  end

  def package_card(target)
    get organisation_ai_settings_path(organisation, package_mode: 'packages', provider_scope: 'any', processing_scope: 'any')
    Nokogiri::HTML(response.body).at_css("[data-package-card='#{target.id}']")
  end

  def package_form(target)
    card = package_card(target)
    link = card.at_css('a[href*="confirm_package"]')
    return selection_fields(card) unless link

    get link['href']
    expect(response).to have_http_status(:ok)
    selection_fields(Nokogiri::HTML(response.body))
  end

  it 'retains a pending switch when another package explicitly selects exactly the same destination' do
    target = publish(standard, 'text-embedding-3-small')
    replacement = publish(standard, 'text-embedding-3-small')
    post select_path, params: confirmation(target)
    expect(organisation.reload.ai_package_id).to eq(target.id)
    partial = state
    expect(partial[:pointer]).to eq(active.id)
    expect(partial[:spaces].size).to eq(2)
    expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob])

    choose_thorough(target)
    expect(organisation.reload.ai_package_id).to eq(target.id)
    expect(organisation.ai_package_tier_key).to eq('thorough')
    expect(state).to eq(partial)
    expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob])
    expect(package_choices.size).to eq(1)
    expect(wire.calls).to be_empty

    post select_path, params: package_form(replacement)
    expect(organisation.reload.ai_package_id).to eq(replacement.id)
    expect(state).to eq(partial)
    expect(enqueued_jobs.pluck(:job)).to eq([Embeddings::ReindexOrganisationJob])
    expect(package_choices).to contain_exactly(
      [admin.id, hash_including('to_package_id' => target.id, 'embedding_lane_moved' => true)],
      [admin.id, hash_including('to_package_id' => replacement.id, 'embedding_lane_moved' => false,
                                'embedding_switch_continued' => true)]
    )
    expect(wire.calls).to be_empty
    expect(search.size).to eq(1536)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings package-vector package]])
    drain_enqueued_jobs
    Embeddings::SwitchWatcherJob.perform_now
    drain_enqueued_jobs
    destination = in_org { EmbeddingSpace.find_by!(ai_credential_id: standard.id) }
    expect(state[:pointer]).to eq(destination.id)
    expect(search.size).to eq(1536)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings package-vector package],
                              %w[POST api.openai.com /v1/embeddings text-embedding-3-small standard],
                              %w[POST api.openai.com /v1/embeddings text-embedding-3-small standard]])
    expect(wire.requested_dimensions).to eq([nil, 1536, 1536])
    expect(AiUsage.order(:created_at).pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
      .to eq([['semantic_search', access.id, 3, 1], ['document_indexing', standard.id, 3, 1],
              ['semantic_search', standard.id, 3, 1]])
  end

  context 'with retained matching vectors behind a deselected package' do
    let(:package) { publish(standard, 'text-embedding-3-small') }

    it 'can explicitly return to the same active space without paying for existing vectors again' do
      save_own_chat
      original = state
      deselect
      expect_no_build(original)
      fields = package_form(package)
      unavailable = I18n.t('views.organisations.ai_settings.packages.switch.search_body_hard')
      notice = I18n.t('views.organisations.ai_settings.packages.switch.search_return')
      text = Nokogiri::HTML(response.body).text.squish
      expect(text.include?(unavailable)).to be(false)
      expect(text.include?(notice)).to be(true)
      post select_path, params: fields
      expect(organisation.reload.ai_package_id).to eq(package.id)
      expect(organisation.ai_available_for?(:semantic_search)).to be_available
      drain_enqueued_jobs
      Embeddings::SwitchWatcherJob.perform_now
      drain_enqueued_jobs
      expect_no_build(original)
      expect(search.size).to eq(1536)
      expect(wire.calls).to eq([%w[POST api.openai.com /v1/embeddings text-embedding-3-small standard]])
      expect(wire.requested_dimensions).to eq([1536])
      expect(AiUsage.pluck(:action, :ai_credential_id, :tokens_used, :credits_used))
        .to eq([['semantic_search', standard.id, 3, 1]])
    end
  end

  context 'with Vertex vectors predating the space catalogue' do
    def vertex_access(project, location)
      create(:ai_credential, :google, :eu_company, region: nil, access_token: wire.service_account,
                                                   additional_config: { 'project_id' => project, 'location' => location })
    end

    let(:package) { publish(vertex_access('sample', 'europe-west3'), 'gemini-embedding-001') }

    [%w[sample europe-west4], %w[other europe-west3]].each do |project, location|
      it "rejects a silent switch to #{project} in #{location} with the same model" do
        expect_deployment_conflict(publish(vertex_access(project, location), 'gemini-embedding-001'))
      end
    end
  end
end
