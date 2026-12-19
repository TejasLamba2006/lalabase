# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Independent chat and search access', :ci_guard, type: :system do
  include ChatWire

  let(:organisation) do
    create(:organisation, name: 'Feldstudio', ai_enabled: true, assistant_enabled: true,
                          ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-selected')
  end
  let(:reader) { create(:user, language_preference: language) }
  let(:project) { create(:project, organisation:, name: 'Atlas') }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    driven_by :selenium_chrome_headless_full
    ActsAsTenant.current_tenant = organisation
    role = create(:admin_role, organisation:)
    create(:permission, role:, category: 'assistant', action: 'use_assistant', allowed: true)
    create(:membership, organisation:, user: reader, role:, active: true)
    sign_in reader
    page.current_window.resize_to(1440, 1300)
  end

  after { ActsAsTenant.current_tenant = nil }

  # The existing guard-results artifact contains only synthetic data here.
  def capture(area)
    expect(page).to have_no_css('main', text: /translation missing/i)
    expect(page.evaluate_script('document.documentElement.scrollWidth <= window.innerWidth')).to be(true)
    page.save_screenshot(Rails.root.join("tmp/guards/search-#{area}-#{language}.png")) # rubocop:disable Lint/Debugger -- bilingual UI evidence
  end

  %w[de en].each do |locale|
    context "in #{locale}" do
      let(:language) { locale }
      let(:notice) { I18n.t('views.organisations.ai_settings.search.not_configured', locale:) }

      it 'offers packages before consent and explains the effect of leaving one' do
        credential = create(:ai_credential, :openai_compatible, :eu_company, api_base: 'https://vectors.example.com/v1')
        description = locale == 'de' ? 'Getrennte Zugänge für Chat und semantische Suche.' : 'Separate accounts for chat and semantic search.'
        package = create(:ai_package, :with_tiers, name: 'Atlas', active: true, description:, processing_region: 'EU',
                                                   embedding_credential: credential, embedding_model: 'package-vector', embedding_dims: 1536)
        package.default_selection_tier.update!(label: 'Fast') if locale == 'en'
        organisation.update!(ai_enabled: false)

        visit organisation_ai_overview_path(organisation)
        expect(page).to have_css('#ai_activation', text: notice)
        expect(page).to have_css('#ai_activation', text: /Volltext|full-text/i)
        expect(page).to have_no_css('#ai_activation', text: 'vectors.example.com')
        capture('consent')
        within('#ai_activation') { find('a[href*="package_mode=packages"]').click }
        expect(page).to have_css('#ai_packages')
        expect(organisation.reload.ai_package_id).to be_nil

        organisation.update!(ai_enabled: true, ai_package: package, ai_package_tier_key: 'fast')
        space = Embeddings::EnsureSpace.call(organisation:)
        organisation.update!(active_embedding_space: space)
        visit organisation_ai_settings_path(organisation, package_mode: 'custom')
        expect(page).to have_css('#ai_package_custom', text: notice)
        expect(page).to have_css('#ai_package_custom', text: 'Anthropic')
        capture('own-chat')
        find('#ai_package_custom form[action*="select_package"] button').click
        expect(page).to have_no_css('#ai_package_custom form[action*="select_package"] button')
        expect(organisation.reload.ai_package_id).to be_nil
        visit confirm_package_organisation_ai_settings_path(organisation, ai_package_id: package.id)
        expect(page).to have_css('main', text: 'vectors.example.com')
        expect(page).to have_css('main', text: I18n.t('views.organisations.ai_settings.packages.switch.search_return', locale:))
        capture('return')
        expect(organisation.reload.active_embedding_space_id).to eq(space.id)
        expect(AiUsage.count).to be_zero
      end

      it 'shows the paused index and answers the question without claiming search context' do
        create(:project_permission, user: reader, project:, documents_access: 'read_write')
        document = create(:document, organisation:, project:)
        version = create(:document_version, document:, organisation:, title: 'Atlas', plain_text_version: 'Atlas')
        document.update!(current_version: version)
        chat = create(:chat, organisation:, user: reader, language: locale)
        question = chat.chatposts.first
        question.update!(user: reader, content: locale == 'de' ? 'Was ist eine Projektskizze?' : 'What is a project brief?')
        reply = locale == 'de' ? 'Eine Projektskizze beschreibt Ziel und Zeitrahmen.' : 'A project brief describes the goal and timeline.'
        RSpec::Mocks.with_temporary_scope do
          intercept_chat_requests
          EmbeddingProcessingJob.perform_now(record_class: DocumentVersion, record_id: version.id)
          wire.reply = reply
          ChatResponseJob.perform_now(chat, acting_user_id: reader.id, question_chatpost_id: question.id)
        end
        expect(wire.calls).to eq([['POST', 'api.anthropic.com', '/v1/messages', 'claude-selected', 'chat']])
        expect(AiUsage.pluck(:action)).to eq(['chat_message'])

        visit organisation_ai_sync_status_path(organisation)
        expect(page).to have_css('[data-index-summary-state="paused"]')
        expect(page).to have_no_css('form[action*="reprocess"]', visible: :all)
        capture('indexing')
        visit organisation_assistant_chat_path(organisation, chat)
        expect(page).to have_css('#assistant_panel_body', text: reply)
        warning = locale == 'de' ? 'Die semantische Suche war nicht verfügbar.' : 'Semantic search was unavailable.'
        expect(page).to have_css('#assistant_panel_body [data-testid="coverage-notice"]', text: warning)
        capture('answer')
      end
    end
  end
end
