# frozen_string_literal: true

require 'rails_helper'

# Start a structured request, let its transaction commit, then execute the
# serialized job and read the two frames a browser refreshes on completion.
RSpec.describe 'Checking meeting suggestions for similar tickets', :chat_wire, :ci_guard, :real_transactions, type: :request do
  include_context 'assistant ticket suggestions', stub_llm: false

  let(:organisation) do
    create(:organisation, assistant_enabled: true, ai_enabled: true, ai_provider: 'openai',
                          ai_access_token: wire.key('chat'), preferred_chat_model: 'gpt-own-synthetic')
  end
  let(:chat_call) { ['POST', 'api.openai.com', '/v1/chat/completions', 'gpt-own-synthetic', 'chat'] }
  let(:search_call) { ['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'search'] }

  before do
    sign_in user
    wire.reply = [{ title: 'Review schedule', description: 'Check the proposed dates' }].to_json
  end

  def enable_search
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('search'),
                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
  end

  def candidate_in(target)
    ticket = create(:ticket, organisation: organisation, project: target)
    fragment = create(:fragment, fragmentable: ticket, organisation: organisation)
    seed_sidecar_embedding(fragment, vector: Array.new(1536, 0.1))
    ticket
  end

  def expect_usage(searches: 0, attempted: searches)
    expect(wire.calls).to eq([chat_call] + [search_call] * attempted)
    expect(wire.requested_dimensions).to eq([1536] * attempted)
    expect(AiUsage.count).to eq(1 + searches)
    expect(AiUsage.where(action: 'ticket_suggestions').sole).to have_attributes(
      organisation_id: organisation.id, subject_id: meeting.id, provider: 'openai', ai_credential_id: nil,
      model_used: 'gpt-own-synthetic', tokens_used: 6, credits_used: 2
    )
    expect(AiUsage.where(action: 'semantic_search', organisation: organisation, ai_credential_id: nil,
                         provider: 'openai', tokens_used: 3, credits_used: 1).count).to eq(searches)
    expect(AiUsage.quota_counted).not_to exist
  end

  def expect_frames(run, shown:, hidden:)
    [organisation_assistant_chat_ticket_suggestion_run_path(organisation, chat, run),
     organisation_project_meeting_path(organisation, project, meeting, frame: 'content')].each do |url|
      # The browser refreshes each frame in its own request.
      Prosopite.finish
      Prosopite.scan
      get url, headers: { 'Turbo-Frame' => 'meeting_display_frame' }
      expect(response).to have_http_status(:ok)
      row = Nokogiri::HTML5.fragment(response.body).css('[data-suggestion-id]').sole
      expect(row['data-suggestion-id']).to eq(run.results.sole.fetch('id'))
      expect(row.text.include?(shown)).to be(true), "Expected #{shown.inspect} in the suggestion"
      expect(row.text.include?(hidden)).to be(false), "Unexpected #{hidden.inspect} in the suggestion"
    end
  end

  { 'de' => ['Nicht auf ähnliche Tickets geprüft.', 'Kein ähnliches Ticket gefunden.'],
    'en' => ['Not checked for similar tickets.', 'No similar ticket found.'] }.each do |locale, (unchecked, empty)|
    context "in #{locale}" do
      let(:user) { create(:user, language_preference: locale) }

      it 'keeps one suggestion and explains the unavailable check in both frames' do
        # A stored provider that cannot embed, even with its own key.
        organisation.update_columns(embedding_provider: 'anthropic', embedding_access_token: wire.key('unsupported'))
        run = finish_run(start_run)
        expect_usage
        expect(meeting.reload.meeting_ticket_suggestions.open.count).to eq(1)
        expect(run.status).to eq('succeeded')
        expect(run.meeting_ticket_suggestions.sole.similar_ticket_id).to be_nil
        expect(meeting.suggestions_creation_flag?).to be(false)
        expect(meeting.suggestions_creation_error).to be_empty
        expect_frames(run, shown: unchecked, hidden: empty)
        expect(wire.calls).to eq([chat_call])
      end

      it 'distinguishes no matches in this project from a skipped check' do
        enable_search
        candidate_in(create(:project, organisation: organisation))
        run = finish_run(start_run)
        expect_usage(searches: 1)
        expect(run.status).to eq('succeeded')
        expect(run.meeting_ticket_suggestions.sole.similar_ticket_id).to be_nil
        expect_frames(run, shown: empty, hidden: unchecked)
        expect(wire.calls).to eq([chat_call, search_call])
      end
    end
  end

  it 'also saves the suggestion without a configured search account, even after redelivery' do
    run = finish_run(start_run)
    finish_run(run)
    expect_usage
    expect(run.meeting_ticket_suggestions.open.count).to eq(1)
    expect(run.status).to eq('succeeded')
    expect_frames(run, shown: 'Nicht auf ähnliche Tickets geprüft.', hidden: 'Kein ähnliches Ticket gefunden.')
  end

  it 'links the matching ticket and stops showing it on loss of ticket access' do
    enable_search
    ticket = candidate_in(project)
    run = finish_run(start_run)
    expect_usage(searches: 1)
    expect(run.status).to eq('succeeded')
    expect(run.meeting_ticket_suggestions.sole.similar_ticket_id).to eq(ticket.id)
    expect_frames(run, shown: 'Ähnliches Ticket', hidden: 'Nicht auf ähnliche Tickets geprüft.')
    Prosopite.finish
    Prosopite.scan
    in_org { access.update!(tickets_access: 'no_access') }
    get organisation_assistant_chat_ticket_suggestion_run_path(organisation, chat, run)
    expect(response).to have_http_status(:ok)
    expect(response.body.include?(ticket.id)).to be(false)
    expect(response.body.include?('Kein ähnliches Ticket gefunden.')).to be(false)
  end

  it 'keeps the suggestion unchecked when a correctly sized search vector contains null' do
    enable_search
    wire.on_request = lambda do |call|
      next unless call == search_call

      vector = Array.new(1536, 0.1)
      vector[42] = nil
      { data: [{ index: 0, embedding: vector }], usage: { prompt_tokens: 3, total_tokens: 3 } }
    end

    run = finish_run(start_run)

    expect_usage(searches: 1)
    expect(run.status).to eq('succeeded')
    expect(run.meeting_ticket_suggestions.open.sole.similar_ticket_id).to be_nil
    expect_frames(run, shown: 'Nicht auf ähnliche Tickets geprüft.', hidden: 'Kein ähnliches Ticket gefunden.')
  end

  it 'keeps the result of each check when the second request fails' do
    enable_search
    wire.reply = [{ title: 'First' }, { title: 'Second' }].to_json
    wire.on_request = lambda do |_call|
      # Check the queries for each transfer independently. The access read
      # immediately before a transfer cannot be shared across responses.
      Prosopite.finish
      Prosopite.scan
      next unless wire.calls.size == 3

      wire.status = '401 Unauthorized'
      { error: { message: 'Refused' } }
    end
    run = finish_run(start_run)
    expect_usage(searches: 1, attempted: 2)
    expect(run.meeting_ticket_suggestions.open.count).to eq(2)
    expect(run.status).to eq('succeeded')
    get organisation_assistant_chat_ticket_suggestion_run_path(organisation, chat, run)
    rows = Nokogiri::HTML5.fragment(response.body).css('[data-suggestion-id]')
    expect(rows.size).to eq(2)
    expect(rows[0].text.include?('Kein ähnliches Ticket gefunden.')).to be(true)
    expect(rows[1].text.include?('Nicht auf ähnliche Tickets geprüft.')).to be(true)
  end

  it 'also reports a skipped check for a queued legacy job without a run' do
    Meetings::TicketSuggestionJob.perform_now(meeting_id: meeting.id)
    expect_usage
    expect(meeting.reload.meeting_ticket_suggestions.open.count).to eq(1)
    get organisation_project_meeting_path(organisation, project, meeting, frame: 'content'), headers: { 'Turbo-Frame' => 'meeting_display_frame' }
    row = Nokogiri::HTML5.fragment(response.body).css('[data-suggestion-id]').sole
    expect(row.text.include?('Nicht auf ähnliche Tickets geprüft.')).to be(true)
  end

  it 'keeps the shared suggestion but reports an unknown check after chat deletion' do
    enable_search
    run = finish_run(start_run)
    expect_usage(searches: 1)
    id = run.meeting_ticket_suggestions.open.sole.id
    chat.destroy!
    expect(MeetingTicketSuggestion.find(id).meeting_ticket_suggestion_run_id).to be_nil
    get organisation_project_meeting_path(organisation, project, meeting, frame: 'content'), headers: { 'Turbo-Frame' => 'meeting_display_frame' }
    row = Nokogiri::HTML5.fragment(response.body).css('[data-suggestion-id]').sole
    expect(row['data-suggestion-id']).to eq(id)
    expect(row.text.include?('Prüfung auf ähnliche Tickets nicht dokumentiert.')).to be(true)
    expect(row.text.include?('Kein ähnliches Ticket gefunden.')).to be(false)
  end

  it 'does not let a late legacy response clear a newer successful run' do
    enable_search
    current = nil
    wire.on_request = lambda do |_call|
      next unless wire.calls.one?

      current = finish_run(start_run)
      wire.reply = '[]'
      nil
    end
    Meetings::TicketSuggestionJob.perform_now(meeting_id: meeting.id)
    expect(wire.calls).to eq([chat_call, chat_call, search_call])
    expect(AiUsage.group(:action).count).to eq('ticket_suggestions' => 2, 'semantic_search' => 1)
    expect(current.status).to eq('succeeded')
    expect(MeetingTicketSuggestionRun.sole.id).to eq(current.id)
    expect(meeting.reload.meeting_ticket_suggestions.open.sole.meeting_ticket_suggestion_run_id).to eq(current.id)
  end

  it 'does not call chat if write access is revoked while the request is queued' do
    run = start_run
    access.update!(meetings_access: 'read_only')
    finish_run(run)
    expect(run.status).to eq('failed')
    expect(run.meeting_ticket_suggestions).not_to exist
    expect(wire.calls).to be_empty
    expect(AiUsage).not_to exist
  end

  it 'does not publish if the user loses access during generation' do
    wire.on_request = lambda do |_call|
      access.update!(meetings_access: 'read_only')
      nil
    end
    run = finish_run(start_run)
    expect_usage
    expect(run.status).to eq('failed')
    expect(run.error).to eq(I18n.t('assistant_suggestions.unavailable'))
    expect(run.meeting_ticket_suggestions).not_to exist
  end

  it 'keeps earlier suggestions when the chat refuses the request' do
    prior = create(:meeting_ticket_suggestion, meeting: meeting)
    wire.status = '401 Unauthorized'
    run = finish_run(start_run)
    expect(wire.calls).to eq([chat_call])
    expect(AiUsage).not_to exist
    expect(run.status).to eq('failed')
    expect(run.error).to eq(I18n.t('services.meetings.ticket_suggestions.invalid_key'))
    expect(meeting.meeting_ticket_suggestions.open.ids).to eq([prior.id])
  end

  it 'rolls back replacement when PostgreSQL cannot store the second suggestion' do
    enable_search
    prior = create(:meeting_ticket_suggestion, meeting: meeting)
    wire.reply = [{ title: 'First' }, { title: 'Second', description: "Invalid\0text" }].to_json
    # Each suggestion requires an independent nearest-neighbour query.
    wire.on_request = lambda do |_call|
      Prosopite.finish
      Prosopite.scan
      nil
    end
    run = finish_run(start_run)
    expect_usage(searches: 2)
    expect(run.status).to eq('failed')
    expect(run.error).to eq(I18n.t('services.meetings.ticket_suggestions.generic_error'))
    expect(run.results).to be_empty
    expect(meeting.reload.meeting_ticket_suggestions.open.ids).to eq([prior.id])
    expect(meeting.suggestions_creation_flag?).to be(false)
  end
end
