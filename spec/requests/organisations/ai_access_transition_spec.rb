# frozen_string_literal: true

require 'rails_helper'

# Exercise the real administrator forms through the SDK. Only the HTTP transport
# is synthetic, so the model listing and the answer can be distinguished.
RSpec.describe 'Organisation chat access transitions', :ci_guard, :chat_wire, type: :request do
  let(:organisation) { create(:organisation, :ai_disabled) }
  let(:admin) { create(:user) }
  let(:settings) { organisation_ai_configuration_path(organisation) }
  let(:select_path) { select_package_organisation_ai_settings_path(organisation) }
  let(:package) { create(:ai_package, :with_tiers, active: true) }
  let(:own) { { ai_provider: 'openai', ai_access_token: wire.key('own') } }
  let(:list) { ['GET', 'api.openai.com', '/v1/models', nil, 'own'] }
  let(:answer) { ['POST', 'api.openai.com', '/v1/chat/completions', 'gpt-choice', 'own'] }

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: admin, organisation: organisation, active: true,
                          role: create(:admin_role, organisation: organisation))
    end
    sign_in admin
  end

  def chat
    ActsAsTenant.with_tenant(organisation) do
      Lalabase::Llm::Factory.for_feature(:chat, organisation.reload).chat(messages: [{ role: 'user', content: 'Test' }])
    end
  end

  def activate
    post activate_organisation_ai_settings_path(organisation)
  end

  it 'requires a choice before activation, without recording consent or starting a backfill' do
    create(:ai_credential, :active, access_token: wire.key('operator'))
    get organisation_ai_overview_path(organisation)

    with_test_queue_adapter { expect { activate }.not_to have_enqueued_job }
    expect(response).to redirect_to(organisation_ai_settings_path(organisation))
    expect(organisation.reload).to have_attributes(ai_enabled: false, ai_activated_at: nil,
                                                   ai_activated_by_id: nil, active_embedding_space_id: nil)
    ActsAsTenant.with_tenant(organisation) { expect(Activity.where(action: 'ai_activated')).to be_empty }
    expect(wire.calls).to be_empty
  end

  it 'activates an explicitly configured search without authorizing chat' do
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('search'))
    activate
    expect(organisation.reload).to be_ai_enabled
    expect(organisation.ai_available_for?(:semantic_search)).to be_available
    expect { chat }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'preserves a historical snapshot without treating the stored key as an active choice' do
    space = ActsAsTenant.with_tenant(organisation) { create(:embedding_space, :byok, organisation: organisation) }
    organisation.update!(active_embedding_space_id: space.id)

    with_test_queue_adapter { expect { activate }.not_to have_enqueued_job }
    expect(response).to redirect_to(organisation_ai_settings_path(organisation))
    expect(organisation.reload).not_to be_ai_enabled
    expect(organisation.active_embedding_space_id).to eq(space.id)
    expect(organisation.ai_available_for?(:semantic_search)).not_to be_available
    expect { chat }.to raise_error(Lalabase::Llm::AiDisabledError)
    expect(wire.calls).to be_empty
  end

  it 'keeps a separately chosen active search space available without a chat choice' do
    space = ActsAsTenant.with_tenant(organisation) { create(:embedding_space, :byok, organisation: organisation) }
    organisation.update!(active_embedding_space: space, embedding_provider: space.embedding_provider,
                         embedding_model: space.embedding_model, embedding_dims: space.embedding_dims,
                         embedding_access_token: space.access_token, embedding_api_base: space.api_base)
    activate
    expect(organisation.reload).to be_ai_enabled
    expect(organisation.active_embedding_space_id).to eq(space.id)
    search = Lalabase::Llm::Factory.for_feature(:semantic_search, organisation, space: :active)
    expect(search.api_base).to eq(space.api_base)
    expect { chat }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'lets the organisation activate an available speech service without enabling chat' do
    create(:ai_credential, :speech)
    activate
    expect(organisation.reload).to be_ai_enabled
    expect(organisation.ai_available_for?(:dictation)).to be_available
    expect { chat }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'allows dictation with an own speech key while the chat model is still missing' do
    patch settings, params: own
    activate
    expect(organisation.reload).to be_ai_enabled
    expect(organisation.ai_available_for?(:dictation)).to be_available
    expect { chat }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'checks just the list for a new key and the chosen model on the second save' do
    patch settings, params: own.merge(check: '1')
    expect(response).to redirect_to(settings)
    expect(organisation.reload.ai_access_token).to be_present
    expect(wire.calls).to eq([list])
    expect(organisation).not_to be_ai_connection_ok
    expect(flash[:alert]).to eq(I18n.t('flash.ai_settings.connection_missing_model'))

    patch settings, params: { ai_provider: 'openai', preferred_chat_model: 'gpt-choice', check: '1' }
    expect(wire.calls).to eq([list, list, answer])
    expect(organisation.reload).to be_ai_connection_ok
    expect(AiUsage.unscoped.count).to eq(0)
  end

  it 'uses the chosen model after activation and stops after removal even with an active system key' do
    create(:ai_credential, :active, :chat_only, access_token: wire.key('operator'))
    patch settings, params: own.merge(preferred_chat_model: 'gpt-choice')
    activate
    expect(response).to redirect_to(organisation_ai_overview_path(organisation))
    expect(organisation.reload).to be_ai_enabled
    expect(wire.calls).to be_empty
    chat
    expect(wire.calls).to eq([answer])
    delete settings
    expect(organisation.reload.ai_access_token).to be_nil
    expect(flash[:notice]).to eq(I18n.t('flash.ai_configurations.removed'))
    expect { chat }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    post deactivate_organisation_ai_settings_path(organisation)
    activate
    expect(organisation.reload).not_to be_ai_enabled
    expect(wire.calls).to eq([answer])
  end

  { false => :connection_disabled, true => :connection_quota_exceeded }.each do |enabled, message|
    it "reports #{message} after a list-only package check" do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast', ai_enabled: enabled,
                           ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
      package.tier_for('fast').chat_credential.update!(access_token: wire.key('package'))
      post test_connection_organisation_ai_settings_path(organisation)
      expect(wire.calls).to eq([['GET', 'api.openai.com', '/v1/models', nil, 'package']])
      expect(flash[:alert]).to eq(I18n.t("flash.ai_settings.#{message}"))
      expect(flash[:notice]).to be_blank
      expect(organisation.reload.ai_connection_status).to be_nil
      expect(AiUsage.unscoped.count).to eq(0)
    end
  end

  it 'rejects own Vertex on submission and re-render, keeping the previous setup intact' do
    patch settings, params: { ai_provider: 'google', ai_access_token: wire.service_account, check: '1' }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).not_to include('value="google"')
    expect(response.body).not_to include('PRIVATE KEY')
    expect(organisation.reload.ai_access_token).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'keeps a legacy Vertex account visible and removable without OAuth' do
    organisation.update_columns(ai_provider: 'google', ai_access_token: wire.service_account)
    get settings
    expect(Nokogiri::HTML(response.body).at_css('#ai_configuration_current').text).to include(I18n.t('shared.ai.unavailable.own_vertex'))
    expect(response.body).not_to include('PRIVATE KEY')
    delete settings
    expect(organisation.reload.ai_access_token).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'keeps package chat separate from the own list and removing the unused key' do
    organisation.update!(ai_package: package, ai_package_tier_key: 'thorough', ai_enabled: true)
    tier = package.tier_for('thorough')
    tier.chat_credential.update!(access_token: wire.key('package'), default_model: 'gpt-package')
    patch settings, params: own.merge(preferred_chat_model: 'gpt-choice', check: '1')
    expect(response).to redirect_to(settings)
    expect(wire.calls).to be_empty
    get settings
    expect(wire.calls).to eq([list])
    chat
    delete settings
    expect(organisation.reload.ai_access_token).to be_nil
    expect(organisation.ai_package).to eq(package)
    expect(flash[:notice]).to eq(I18n.t('flash.ai_configurations.removed_package'))
    chat
    request = ['POST', 'api.openai.com', '/v1/chat/completions', 'gpt-package', 'package']
    expect(wire.calls).to eq([list, request, request])
  end

  it 'rejects a package-only write but accepts an explicit tier and a tierless deselection' do
    post select_path, params: { ai_package_id: package.id }
    expect(flash[:alert]).to be_present
    expect(organisation.reload.ai_package_id).to be_nil
    post select_path, params: Actors::SelectAiPackage.selection_params(organisation, package:)
    expect(organisation.reload).to have_attributes(ai_package: package, ai_package_tier_key: 'fast')
    post select_path, params: Actors::SelectAiPackage.selection_params(organisation, package: nil)
    expect(organisation.reload).to have_attributes(ai_package: nil, ai_package_tier_key: nil)
    expect(flash[:notice]).to eq(I18n.t('flash.ai_settings.package_cleared'))
    create(:ai_credential, :active, :chat_only, access_token: wire.key('operator'))
    organisation.update!(ai_enabled: true)
    expect { chat }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'leaves a package in place when the package id is missing' do
    organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')
    post select_path, params: { ai_package_tier_key: 'fast' }
    expect(organisation.reload).to have_attributes(ai_package: package, ai_package_tier_key: 'thorough')
    expect(flash[:alert]).to be_present
    expect(wire.calls).to be_empty
  end

  it 'rejects an array of package ids instead of picking a member of it' do
    post select_path, params: { ai_package_id: [package.id], ai_package_tier_key: 'fast' }
    expect(organisation.reload.ai_package_id).to be_nil
    expect(flash[:alert]).to be_present
    expect(wire.calls).to be_empty
  end

  it 'rejects whitespace as a deselection' do
    organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')
    post select_path, params: { ai_package_id: ' ' }
    expect(organisation.reload).to have_attributes(ai_package: package, ai_package_tier_key: 'thorough')
    expect(flash[:alert]).to be_present
    expect(wire.calls).to be_empty
  end

  it 'forgets an orphaned model on first key entry and waits for a new choice' do
    organisation.update_columns(ai_provider: 'openai', ai_access_token: nil, preferred_chat_model: 'gpt-orphaned')
    patch settings, params: own.merge(check: '1')
    expect(organisation.reload.preferred_chat_model).to be_nil
    expect(wire.calls).to eq([list])
    expect(flash[:alert]).to eq(I18n.t('flash.ai_settings.connection_missing_model'))
  end

  it 'keeps the explicit model during a rotation at the same recipient' do
    organisation.update!(own.merge(preferred_chat_model: 'gpt-choice'))
    patch settings, params: own.merge(ai_access_token: wire.key('rotated'), check: '1')
    expect(organisation.reload.preferred_chat_model).to eq('gpt-choice')
    expected = [
      ['GET', 'api.openai.com', '/v1/models', nil, 'rotated'],
      ['POST', 'api.openai.com', '/v1/chat/completions', 'gpt-choice', 'rotated']
    ]
    expect(wire.calls).to eq(expected)
  end

  it 'does not probe a package selected concurrently between saving and checking an own key' do
    package.tier_for('fast').chat_credential.update!(access_token: wire.key('package'))
    allow(Lalabase::Llm::ConnectionCheck).to receive(:call).and_wrap_original do |original, **options|
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
      original.call(**options)
    end
    patch settings, params: own.merge(preferred_chat_model: 'gpt-choice', check: '1')
    expect(organisation.reload.ai_package).to eq(package)
    expect(wire.calls).to be_empty
    expect(flash[:alert]).to eq(I18n.t('shared.ai.unavailable.access_changed'))
  end

  it 'discloses the own host before leaving a package, including the switch dialog' do
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast', ai_provider: 'openai_compatible',
                         ai_api_base: 'https://west.example.com/private-route/v1',
                         ai_access_token: wire.key('west'), preferred_chat_model: 'local')
    get organisation_ai_settings_path(organisation, package_mode: 'custom')
    expect(Nokogiri::HTML(response.body).text.squish).to include('west.example.com')
    expect(response.body).not_to include('private-route')
    get confirm_package_organisation_ai_settings_path(organisation)
    expect(Nokogiri::HTML(response.body).text.squish).to include('west.example.com')
    expect(response.body).not_to include('private-route')
    expect(wire.calls).to be_empty

    delete settings
    get organisation_ai_protocol_path(organisation)
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include('private-route')
  end
end
