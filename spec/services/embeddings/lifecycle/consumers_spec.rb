# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# Every reader of the application, run whole with the index of a generation.
# The standard index holds a contradicting answer in each example, so a reader
# that fell back to it would be seen.
RSpec.describe 'The readers over a generation', :ci_guard, :chat_wire, :real_transactions, :aggregate_failures do
  include_context 'generation data'

  let!(:current) { activate.target_generation_id }
  let!(:near) { indexed('Delivery dates', direction(10)) }
  let!(:far) { indexed('Office plants', direction(85)) }
  let(:repo) { create(:project_repository, project:) }
  let(:symbol) { create(:code_symbol, project_repository: repo, signature: 'def ship', qualified_name: 'Shipping#ship') }
  let(:chat) { create(:chat, organisation: org, user: admin, language: 'en') }

  before do
    wire.on_request = ->(call) { embedding(direction(0)) if call[2].end_with?('/embeddings') }
  end

  def embedding(vector)
    { data: [{ index: 0, embedding: vector }], usage: { prompt_tokens: 3, total_tokens: 3 } }
  end

  # The standard index says the opposite: what is near here is far there.
  def indexed(text, vector)
    record = ticket_text(text)
    store_vector(record, vector, generation_id: current)
    create(:content_embedding, organisation: org, embeddable: record, embedding: direction(90 - (vector == direction(10) ? 0 : 90)),
                               embedding_provider: 'openai_compatible', embedding_model: 'first', embedding_dims: 1536)
    record
  end

  def requests(path)
    wire.calls.count { |call| call[2].end_with?(path) }
  end

  def legacy_statements(&)
    capture_sql(&).grep(/content_embeddings|embedding_spaces/)
  end

  # What a trusted caller would hand in. Between two stages of one reader the
  # example may change the world.
  def interrupted(after:, &change)
    index.tap do |real|
      allow(real).to receive(after).and_wrap_original do |method, *args, **options|
        method.call(*args, **options).tap { change.call }
      end
    end
  end

  describe PowerSearchService do
    def search(query, search_index: index)
      next_operation
      service = PowerSearchService.new(query, org, nil, admin, search_index:)
      [service.execute, service]
    end

    it 'ranks by the generation, also a hit that was found by its words alone' do
      results = nil
      standard = legacy_statements { results, = search('plants') }
      expect(results.pluck(:title)).to eq(['Delivery dates', 'Office plants'])
      expect(results.pluck(:match_types)).to eq([[:semantic], [:fulltext]])
      expect(results.last[:similarity]).to be_within(1e-4).of(Math.cos(85 * Math::PI / 180))
      expect(standard).to be_empty
      expect(requests('/embeddings')).to eq(1)
    end

    it 'keeps the words and drops every semantic hit once the source is withdrawn between the stages' do
      withdrawn = interrupted(after: :nearest) { near.update_columns(plain_text_content: 'Another text') }
      results, service = search('plants', search_index: withdrawn)
      expect(results.pluck(:title)).to eq(['Office plants'])
      expect(results.pluck(:similarity)).to eq([0.0])
      expect(service).to be_semantic_degraded
      expect(requests('/embeddings')).to eq(1)
    end

    it 'keeps the words when the access changes in between or the provider fails' do
      changed = interrupted(after: :embed) { credential.update!(access_token: wire.key('unknown')) }
      results, service = search('plants', search_index: changed)
      expect(results.pluck(:title)).to eq(['Office plants'])
      expect(service).to be_semantic_degraded

      credential.update!(access_token: wire.key('original'))
      wire.on_request = ->(_call) { raise Faraday::ConnectionFailed, 'synthetic outage' }
      results, service = search('plants', search_index:)
      expect(results.pluck(:title)).to eq(['Office plants'])
      expect(service).to be_semantic_degraded
    end
  end

  it 'gives the assistant the texts of the generation as context' do
    result = Lalabase::ProjectRag::Retriever.new(chat:, query: 'delivery', asker: admin, search_index: index).call
    expect(result.content.map(&:id)).to eq([near.id, far.id])
    expect(result.citations.pluck(:id)).to eq([near.fragmentable_id, far.fragmentable_id])
  end

  it 'builds a prompt from the generation and without context once it may not be read' do
    prompt = PromptBuildingService.new('When?', org, search_index: index).call
    expect(prompt).to include("Delivery dates\n\nOffice plants")
    next_operation
    org.update!(ai_enabled: false)
    expect(PromptBuildingService.new('When?', org, search_index: index).call).not_to include('Delivery dates')
  end

  describe Lalabase::Tools::SearchCodeSymbols do
    before { store_vector(symbol, direction(10), generation_id: current) }

    it 'answers a client over a token through the same index' do
      token = create(:personal_access_token, user: admin, organisations: [org], read_only: true)
      ask_tool = lambda do
        next_operation
        Mcp::ToolCall.new(token:, tool_class: Lalabase::Tools::SearchCodeSymbols, args: { project_id: project.id, query: 'shipping' }, search_index: index).response
      end
      answer = ask_tool.call
      expect(answer.content.first[:text]).to include('Shipping#ship')

      wire.on_request = ->(_call) { raise Faraday::ConnectionFailed, 'synthetic outage' }
      answer = ask_tool.call
      expect(answer).to be_error
      expect(answer.content.first[:text]).not_to include('synthetic', 'vectors.example.com')
    end
  end

  # The nearest vectors of all belong to what the person may not open. No text
  # holds the word that is asked for, so every hit comes from a vector.
  describe 'the rights of the person asking' do
    let(:member) { reader_of_tickets(create(:role, organisation: org)) }
    let(:hidden) { create(:project, organisation: org) }

    before do
      store_vector(ticket_text('Hidden project', in_project: hidden), direction(1), generation_id: current)
      store_vector(note_text('Closed area'), direction(2), generation_id: current)
    end

    def reader_of_tickets(role)
      create(:membership, organisation: org, role:).user.tap { |user| create(:project_permission, user:, project:, tickets_access: 'read_only') }
    end

    def comment(text, **)
      fragment_of(create(:post, organisation: org, ticket: near.fragmentable, user: admin, content: text, **), text)
    end

    def found(person)
      next_operation
      PowerSearchService.new('shipping', org, nil, person, search_index: index).execute.pluck(:title)
    end

    def context(person)
      next_operation
      Lalabase::ProjectRag::Retriever.new(chat: create(:chat, organisation: org, user: person, language: 'en'), query: 'delivery', asker: person,
                                          search_index: index).call.content.map(&:plain_text_content)
    end

    it 'narrow the search and the context of the assistant to open projects and areas' do
      expect(found(member)).to eq(['Delivery dates'])
      expect(nearest(ask).first(3).map { |hit| hit.record.plain_text_content }).to eq(['Hidden project', 'Closed area', 'Delivery dates'])
      expect(context(member)).to eq(['Delivery dates', 'Office plants'])
      ProjectPermission.where(user: member).update_all(tickets_access: 'no_access')
      expect([found(member), context(member)]).to eq([[], []])
    end

    it 'show a private comment to its reader in the search, and never to the assistant' do
      db.execute('DELETE FROM embedding_vectors')
      store_vector(comment('For one person', is_private: true, visible_to_user: member), direction(3), generation_id: current)
      colleague = reader_of_tickets(member.memberships.sole.role)
      expect([found(member).size, found(colleague), found(admin).size]).to eq([1, [], 1])
      expect([context(member), context(admin)]).to eq([[], []])
    end

    it 'stop a token at the door of a project outside its reach, before anything is asked' do
      token = create(:personal_access_token, user: admin, organisations: [org], project_scopes: { org => [hidden] }, read_only: true)
      next_operation
      answer = Mcp::ToolCall.new(token:, tool_class: Lalabase::Tools::SearchCodeSymbols, args: { project_id: project.id, query: 'shipping' },
                                 search_index: index).response
      expect(answer).to be_error
      expect(wire.calls).to be_empty
    end
  end

  # A job reaches the index through a subclass only: nothing in its arguments,
  # in a row or in a setting names one.
  describe 'the jobs' do
    def trusted(job, name)
      trust = -> { search_index }
      stub_const(name, Class.new(job) { define_method(:search_options) { { search_index: trust.call } } })
    end

    def tool_call(name, arguments)
      { choices: [{ message: { role: 'assistant', tool_calls: [{ id: 'c', type: 'function', function: { name:, arguments: arguments.to_json } }] },
                    finish_reason: 'tool_calls' }],
        usage: { prompt_tokens: 4, completion_tokens: 2, total_tokens: 6 } }
    end

    it 'answers a chat with context and symbols of the generation' do
      store_vector(symbol, direction(10), generation_id: current)
      question = chat.chatposts.not_assistant.sole
      question.update!(user: admin, content: 'Delivery status')
      bodies = []
      allow(wire).to receive(:handle).and_wrap_original do |method, host, request|
        next_operation
        bodies << request.body.to_s
        method.call(host, request)
      end
      wire.on_request = lambda do |call|
        next embedding(direction(0)) if call[2].end_with?('/embeddings')

        tool_call('search_code_symbols', { query: 'shipping' }) if requests('/chat/completions') == 1
      end

      job = trusted(ChatResponseJob, 'TrustedChatJob')
      standard = legacy_statements { job.new(chat, acting_user_id: admin.id, question_chatpost_id: question.id).perform_now }
      answer = chat.chatposts.assistant.sole
      expect(answer.source_citations.pluck('id')).to include(near.fragmentable_id, symbol.id)
      expect(bodies.last).to include('Shipping#ship', 'Delivery dates')
      expect(requests('/embeddings')).to eq(2)
      expect(standard).to be_empty
    end

    it 'compares suggested tickets with the generation and names what was not compared' do
      meeting = create(:meeting, organisation: org, project:, transcript: 'We talked about delivery.', creator: admin)
      wire.reply = [{ title: 'Delivery', description: 'Dates' }].to_json
      suggest = lambda do
        next_operation
        job = trusted(Meetings::TicketSuggestionJob, 'TrustedSuggestionJob').new(meeting_id: meeting.id)
        run = MeetingTicketSuggestionRun.create!(meeting:, organisation: org, project_id: project.id, meeting_title: meeting.title,
                                                 project_title: project.name, status: :queued, job_id: job.job_id)
        job.perform_now
        run.reload.results.sole
      end
      expect(suggest.call['similarity_check']).to eq('matched')
      expect(meeting.meeting_ticket_suggestions.open.sole.similar_ticket_id).to eq(near.fragmentable_id)

      wire.on_request = ->(call) { embedding(direction(180)) if call[2].end_with?('/embeddings') }
      expect(suggest.call['similarity_check']).to eq('no_match')
      unseen = ticket_text('Not indexed yet')
      expect(suggest.call['similarity_check']).to eq('unchecked')
      unseen.fragmentable.destroy!
      expect(suggest.call['similarity_check']).to eq('no_match')
      waiting = create(:ticket, organisation: org, project:, title: 'Delivery dates', content: nil)
      create(:ticket, organisation: org, project: create(:project, organisation: org))
      expect(waiting.fragments).to be_empty
      expect(suggest.call['similarity_check']).to eq('unchecked')
      waiting.destroy!
      expect(suggest.call['similarity_check']).to eq('no_match')

      authority.allow_delivery = false
      expect(suggest.call['similarity_check']).to eq('unchecked')
    end
  end
end
