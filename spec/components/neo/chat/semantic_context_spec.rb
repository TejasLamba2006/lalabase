# frozen_string_literal: true

require 'rails_helper'

# Follow the queued question through the real adapters to the answer a reader
# sees after a reload. Only the HTTP responses are synthetic.
RSpec.describe Neo::Chat::MessageComponent, 'optional project search', :ci_guard, :chat_wire, :aggregate_failures, type: :component do
  let(:organisation) do
    create(:organisation, ai_provider: 'anthropic', ai_access_token: wire.key('chat'),
                          preferred_chat_model: 'claude-selected')
  end
  let(:user) { create(:user) }
  let(:project) { create(:project, organisation: organisation) }
  let(:chat) { create(:chat, organisation: organisation, user: user, language: 'de') }
  let(:chat_call) { ['POST', 'api.anthropic.com', '/v1/messages', 'claude-selected', 'chat'] }

  before do
    ActsAsTenant.current_tenant = organisation
    create(:membership, organisation: organisation, user: user, role: create(:role, organisation: organisation))
    create(:project_permission, user: user, project: project, notes_access: :read_only)
  end

  after { ActsAsTenant.current_tenant = nil }

  def answer
    question = chat.chatposts.not_assistant.sole
    question.update!(user: user, content: 'Project status')
    run_job(question)
    chat.chatposts.assistant.sole
  end

  def run_job(question)
    job = ChatResponseJob.new(chat, acting_user_id: user.id, question_chatpost_id: question.id)
    ActsAsTenant.with_tenant(nil) { ActiveJob::Base.execute(JSON.parse(job.serialize.to_json)) }
  end

  def notice(post, locale)
    I18n.with_locale(locale) do
      html = render_inline(described_class.new(chatpost: post, current_user: user, current_organisation: organisation))
      html.at_css('[data-clipboard-target="source"] [data-testid="coverage-notice"]')&.text
    end
  end

  def expect_without_context(post, attempted: [])
    expect(wire.calls).to eq([*attempted, chat_call])
    expect(wire.requested_dimensions).to eq([1536] * attempted.size)
    expect(AiUsage.pluck(:organisation_id, :action, :provider, :tokens_used, :ai_credential_id))
      .to eq([[organisation.id, 'chat_message', 'anthropic', 6, nil]])
    expect(post.model_used).to eq('claude-selected')
    expect(post.content == 'Test OK.').to be(true)
    expect(post.source_citations).to eq([])
    expect(notice(post, :de)).to eq('Die semantische Suche war nicht verfügbar. Der Assistent hat ohne diesen Suchkontext geantwortet.')
    expect(notice(post, :en)).to eq('Semantic search was unavailable. The assistant replied without that context.')
  end

  it 'shows the missing search context when no access works, in both languages' do
    expect_without_context(answer)
  end

  it 'retains the chat and warns about a rejected search, with no search booking' do
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('rejected'),
                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    wire.on_request = lambda do |call|
      wire.status = call[2] == '/v1/embeddings' ? '401 Unauthorized' : '200 OK'
      { error: { message: 'Rejected' } } if call[2] == '/v1/embeddings'
    end

    expect_without_context(answer, attempted: [['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'rejected']])
  end

  it 'keeps project restrictions distinct from a search outage' do
    project.project_permissions.find_by!(user: user).update!(notes_access: :no_access)
    post = answer

    expect(wire.calls).to eq([chat_call])
    expect(AiUsage.pluck(:action)).to eq(['chat_message'])
    expect(post.source_citations).to eq([])
    expect(notice(post, :de)).to eq('Durchsucht: 0 von 1 Projekten')
  end

  it 'makes no outage claim for a successful search with no matching content' do
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('search'),
                         embedding_model: 'text-embedding-3-small', embedding_dims: 1536)

    post = answer

    expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'search'], chat_call])
    expect(wire.requested_dimensions).to eq([1536])
    expect(AiUsage.pluck(:action, :provider, :ai_credential_id))
      .to contain_exactly(['chat_message', 'anthropic', nil], ['semantic_search', 'openai', nil])
    expect(post.model_used).to eq('claude-selected')
    expect(post.source_citations).to eq([])
    expect(notice(post, :en)).to be_nil
    expect(notice(post, :de)).to be_nil
  end

  it 'retains a permitted direct reference and its narrower reach alongside the search warning' do
    organisation.update!(ai_provider: 'openai', preferred_chat_model: 'gpt-selected')
    note = create(:note, organisation: organisation, project: project, creator: user)
    create(:project, organisation: organisation)
    chat.update!(scope_references: [Assistant::ReferenceRegistry.stored_entry(type: 'Note', id: note.id)])
    wire.on_request = lambda do |_call|
      next unless wire.calls.one?

      # Both HTTP requests recheck the selected chat account independently.
      Prosopite.finish
      Prosopite.scan

      tool = { id: 'n', type: 'function', function: { name: 'get_note', arguments: { note_id: note.id }.to_json } }
      { choices: [{ message: { role: 'assistant', tool_calls: [tool] }, finish_reason: 'tool_calls' }],
        usage: { prompt_tokens: 4, completion_tokens: 2, total_tokens: 6 } }
    end

    post = answer

    expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/chat/completions', 'gpt-selected', 'chat']] * 2)
    expect(AiUsage.pluck(:action, :tokens_used)).to eq([['chat_message', 12]])
    expect(post.source_citations.pluck('id')).to eq([note.id])
    expect(notice(post, :de)).to include('Durchsucht: 1 von 2 Projekten', 'Die semantische Suche war nicht verfügbar.')
  end

  it 'keeps the previous warning, selected project and outside reference when revising an answer' do
    organisation.update!(assistant_enabled: true)
    create(:permission, role: user.role_in_organisation(organisation), category: 'assistant', action: 'use_assistant', allowed: true)
    project.project_permissions.find_by!(user: user).update!(meetings_access: :read_only)
    meeting = create(:meeting, project: project, organisation: organisation, creator: user)
    citation = Lalabase::Citations.meeting(meeting).stringify_keys
    prior = chat.chatposts.create!(
      organisation: organisation, role: :assistant, content: 'Overview', model_used: 'claude-selected',
      source_citations: [citation],
      source_coverage: { searched: 1, total: 2, chosen: 'Atlas', outside: true, semantic_degraded: true },
      analysis_context: { instructions: ['Summarise'], meeting_ids: [meeting.id], provenance: [citation] }
    ).reload

    result = Actors::CreateChatpost.call(chat: chat, current_user: user,
                                         params: { content: 'Shorten', revision_answer_id: prior.id,
                                                   revision_answer_key: prior.analysis_answer_key })
    expect(result.success?).to be(true)
    run_job(result.resource)

    revised = chat.chatposts.assistant.where.not(id: prior.id).sole
    expect(wire.calls).to eq([chat_call])
    expect(AiUsage.pluck(:action)).to eq(['chat_message'])
    expect(revised.source_coverage).to eq(prior.source_coverage)
    expect(revised.source_citations.pluck('id')).to eq([meeting.id])
    expect(notice(revised, :de)).to include('Die semantische Suche war nicht verfügbar.',
                                            'Durchsucht: nur Atlas. Der Bezug liegt außerhalb und wurde zusätzlich gelesen.')
  end

  [true, false].each do |bound|
    it "does not send the question to a historical #{bound ? 'bound' : 'unbound'} space without a selection" do
      create(:ai_credential, :active, :not_metered, access_token: wire.key('default'))
      access = create(:ai_credential, :not_metered, access_token: wire.key('pinned')) if bound
      space = create(:embedding_space, organisation: organisation, ai_credential_id: access&.id, embedding_model: 'emb-previous')
      organisation.update!(active_embedding_space: space)
      snapshot = space.attributes

      expect_without_context(answer)

      expect(organisation.reload.active_embedding_space_id).to eq(space.id)
      expect(space.reload.attributes == snapshot).to be(true)
    end
  end
end
