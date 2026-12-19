# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'A meeting suggestion without a similarity check', :ci_guard, type: :system do
  include_context 'assistant ticket suggestions', stub_llm: false
  include ChatWire

  let(:organisation) do
    create(:organisation, name: 'Studio Nord', assistant_enabled: true, ai_enabled: true, ai_provider: 'openai',
                          ai_access_token: wire.key('chat'), preferred_chat_model: 'gpt-own-synthetic')
  end
  let(:project) { create(:project, organisation: organisation, name: 'Aurora') }

  before do
    driven_by :selenium_chrome_headless_full
    sign_in user
  end

  { 'de' => 'Nicht auf ähnliche Tickets geprüft.', 'en' => 'Not checked for similar tickets.' }.each do |language, notice|
    it "updates the assistant and the meeting in #{language} as soon as the job finishes" do
      user.update!(language_preference: language)
      task = language == 'de' ? 'Angebot prüfen' : 'Review the proposal'
      run = in_org do
        meeting.update!(title: 'Planning', notes: 'Review the proposal.', transcript: nil) if language == 'en'
        chat.chatposts.first.update!(content: 'Aurora')
        start_run(instruction: language == 'de' ? 'Nur konkrete Aufgaben.' : 'Only actionable tasks.')
      end
      visit organisation_project_meetings_path(organisation, project, meeting_id: meeting.id, assistant_chat_id: chat.id)
      expect(page).to have_css('#assistant_panel [data-assistant-suggestion-result-active-value="true"]')
      expect(page).to have_css("#ticket_suggestions_meeting_#{meeting.id} [role=status]")

      # Only the job uses the model. Leave ChromeDriver's local HTTP connection alone.
      RSpec::Mocks.with_temporary_scope do
        intercept_chat_requests
        wire.reply = [{ title: task }].to_json
        in_org { finish_run(run) }
      end
      expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/chat/completions', 'gpt-own-synthetic', 'chat']])
      expect(page).to have_css('#assistant_panel [data-assistant-suggestion-result-active-value="false"]', wait: 35)
      expect(page.has_css?('#assistant_panel [role=alert]', wait: 0)).to be(false)
      expect(run.status).to eq('succeeded')
      ['#assistant_panel', "#ticket_suggestions_meeting_#{meeting.id}"].each do |section|
        expect(page).to have_css("#{section} [data-suggestion-id]", text: notice, count: 1, wait: 35)
      end
      page.save_screenshot(Rails.root.join("tmp/guards/meeting-check-#{language}.png")) # rubocop:disable Lint/Debugger -- bilingual UI evidence
    end
  end
end
