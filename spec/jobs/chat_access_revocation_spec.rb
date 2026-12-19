# frozen_string_literal: true

require 'rails_helper'

# Exercise Active Job's tenant handoff and the SDKs together. A worker starts
# without the object used for enqueueing, or any of that object's cached state.
RSpec.describe 'Chat access at execution time', :chat_wire, :ci_guard, type: :job do
  let(:organisation) do
    create(:organisation, ai_provider: 'openai', ai_access_token: wire.key('original'),
                          preferred_chat_model: 'gpt-original', ai_quota_credits_override: 100)
  end
  let(:user) { create(:user) }
  let(:chat) { create(:chat, organisation: organisation, user: user, language: 'en') }
  let(:group) { create(:time_session_group, organisation: organisation, creator: user) }
  let(:package) { create(:ai_package, :with_tiers, active: true) }

  before do
    ActsAsTenant.current_tenant = organisation
    create(:membership, organisation: organisation, user: user, role: create(:role, organisation: organisation, is_default: true))
  end

  def serialize(job)
    payload = JSON.parse(job.serialize.to_json)
    expect(payload.to_json.include?(wire.key('original'))).to be(false)
    payload
  end

  def chat_job
    question = chat.chatposts.not_assistant.last
    question.update_columns(user_id: user.id)
    serialize(ChatResponseJob.new(chat, acting_user_id: user.id, question_chatpost_id: question.id))
  end

  def description_job
    project = create(:project, organisation: organisation)
    create(:time_session, organisation: organisation, project: project, creator: user,
                          time_session_group: group, description: 'Login tested')
    serialize(GenerateCustomerDescriptionsJob.new(time_session_group_id: group.id, user_id: user.id))
  end

  def execute(payload)
    ActsAsTenant.with_tenant(nil) { ActiveJob::Base.execute(payload) }
  end

  def post_to(marker)
    ['POST', 'api.openai.com', '/v1/chat/completions', "gpt-#{marker}", marker]
  end

  def select_package
    %w[fast thorough].each do |key|
      tier = package.tier_for(key)
      tier.chat_credential.update!(access_token: wire.key(key))
      tier.update!(chat_model: "gpt-#{key}")
    end
    organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')
  end

  def remove_own_key
    result = Actors::RemoveAiConfiguration.call(organisation: Organisation.find(organisation.id), current_user: user)
    expect(result.success?).to be(true)
  end

  def replace_own_key
    params = { ai_provider: 'openai', ai_access_token: wire.key('replacement'), preferred_chat_model: 'gpt-replacement' }
    result = Actors::SaveAiConfiguration.call(organisation: Organisation.find(organisation.id), current_user: user, params: params)
    expect(result.success?).to be(true)
  end

  def expect_refusal(job, result, reason)
    locale = job == :chat_job ? :en : I18n.locale
    hint = I18n.t("shared.ai.unavailable.#{reason}", locale: locale, provider: AiCredential.provider_display_names.fetch('openai'))
    if job == :chat_job
      expect(chat.chatposts.assistant.sole).to have_attributes(content: hint, tool_calls: [], model_used: nil)
    else
      expect(result).to include(success: 0, errors: [hint])
      expect(group.time_sessions.sole.customer_description).to be_blank
    end
  end

  def expect_booking(action, marker, credential: nil, tokens: 6)
    expect(AiUsage.sole).to have_attributes(organisation_id: organisation.id, action: action, provider: 'openai',
                                            ai_credential_id: credential&.id, model_used: "gpt-#{marker}", tokens_used: tokens)
  end

  { chat_job: 'chat_message', description_job: 'customer_description' }.each do |job, action|
    context "when the #{action} job was queued with an own key" do
      it 'does not use a system account after removal' do
        create(:ai_credential, :active, access_token: wire.key('system'))
        payload = public_send(job)
        remove_own_key

        result = execute(payload)

        expect(wire.calls).to be_empty
        expect(AiUsage.count).to be_zero
        expect_refusal(job, result, :no_chat_access)
      end

      it 'uses the new choice once and excludes that usage from the system quota' do
        payload = public_send(job)
        replace_own_key
        organisation.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)

        execute(payload)

        expect(wire.calls).to eq([post_to('replacement')])
        expect_booking(action, 'replacement')
        expect(AiUsage.quota_counted.count).to be_zero
      end

      it 'uses the newly selected package and attributes usage to its exact credential' do
        payload = public_send(job)
        select_package

        execute(payload)

        expect(wire.calls).to eq([post_to('thorough')])
        expect_booking(action, 'thorough', credential: package.tier_for('thorough').chat_credential)
      end

      it 'does not substitute fast or the unused own key for a missing selected tier' do
        select_package
        payload = public_send(job)
        package.tier_for('thorough').delete

        result = execute(payload)

        expect(wire.calls).to be_empty
        expect(AiUsage.count).to be_zero
        expect_refusal(job, result, :missing_tier)
      end
    end
  end

  context 'with accessible project content' do
    before do
      project = create(:project, organisation: organisation)
      create(:project_permission, user: user, project: project, tickets_access: 'read_only')
      space = create(:embedding_space, organisation: organisation, access_token: wire.key('search'))
      organisation.update!(embedding_provider: 'openai', embedding_access_token: space.access_token, active_embedding_space: space)
      wire.on_request = lambda do |call|
        next unless call[2] == '/v1/embeddings'

        { data: [{ embedding: Array.new(1536, 0.1) }], usage: { total_tokens: 4 } }
      end
    end

    it 'keeps normal retrieval and its booking with valid chat access' do
      execute(chat_job)
      expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'search'], post_to('original')])
      expect(AiUsage.pluck(:organisation_id, :action)).to contain_exactly([organisation.id, 'semantic_search'], [organisation.id, 'chat_message'])
    end

    it 'does not pay for retrieval when the selected chat access is over quota' do
      payload = chat_job
      select_package
      organisation.update!(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)

      execute(payload)

      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
      expect(chat.chatposts.assistant.sole.content).to eq(I18n.t('shared.ai.quota_exhausted_member_hint', locale: :en))
    end

    it 'declines the chat before triggering any context search' do
      payload = chat_job
      remove_own_key

      execute(payload)

      expect(wire.calls).to be_empty
      expect(AiUsage.count).to be_zero
    end
  end

  context 'when the first response asks for a tool' do
    def request_tool(&during_first_answer)
      wire.on_request = lambda do |_call|
        next unless wire.calls.one?

        # Each dispatch needs an independent, uncached access check. Still
        # detect repeated reads within each round of the tool conversation.
        Prosopite.finish
        Prosopite.scan
        during_first_answer&.call
        tool = { id: 'tool-1', type: 'function', function: { name: 'help_contents', arguments: '{}' } }
        { choices: [{ message: { role: 'assistant', tool_calls: [tool] }, finish_reason: 'tool_calls' }],
          usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 } }
      end
    end

    it 'sends both rounds and books the combined usage once when unchanged' do
      request_tool

      execute(chat_job)

      expect(wire.calls).to eq([post_to('original')] * 2)
      expect_booking('chat_message', 'original', tokens: 19)
      expect(chat.chatposts.assistant.sole.tool_calls).not_to be_empty
    end

    it 'sends both rounds through the selected package when unchanged' do
      select_package
      request_tool

      execute(chat_job)

      expect(wire.calls).to eq([post_to('thorough')] * 2)
      expect_booking('chat_message', 'thorough', credential: package.tier_for('thorough').chat_credential, tokens: 19)
    end

    it 'books only the completed round when the second request times out' do
      request_tool { wire.on_request = ->(_) { raise Net::ReadTimeout } }

      execute(chat_job)

      expect(wire.calls).to eq([post_to('original')] * 2)
      expect_booking('chat_message', 'original', tokens: 13)
      expect(chat.chatposts.assistant.sole.tool_calls).to be_empty
    end

    it 'stops after removal and still accounts for the first answer' do
      request_tool { remove_own_key }

      execute(chat_job)

      expect(wire.calls).to eq([post_to('original')])
      expect_booking('chat_message', 'original', tokens: 13)
      expect(chat.chatposts.assistant.sole.content).to eq(I18n.t('shared.ai.unavailable.access_changed', locale: :en))
    end

    it 'stops after key rotation and still accounts for the first answer' do
      request_tool { replace_own_key }

      execute(chat_job)

      expect(wire.calls).to eq([post_to('original')])
      expect_booking('chat_message', 'original', tokens: 13)
      expect(chat.chatposts.assistant.sole.content).to eq(I18n.t('shared.ai.unavailable.access_changed', locale: :en))
    end

    it 'never sends tool results to a replacement tier and charges the first tier alone' do
      select_package
      request_tool { Organisation.find(organisation.id).update_columns(ai_package_tier_key: 'fast') }

      execute(chat_job)

      expect(wire.calls).to eq([post_to('thorough')])
      expect_booking('chat_message', 'thorough', credential: package.tier_for('thorough').chat_credential, tokens: 13)
    end
  end
end
