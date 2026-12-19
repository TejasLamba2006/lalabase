# frozen_string_literal: true

# Observe the SDK's serialized request, including Google token exchange. Keep
# only the synthetic account marker, never the request body or header values.
require_relative 'llm_transport'

module ChatWire
  include LlmTransport

  class Recorder
    attr_reader :calls, :requested_dimensions
    attr_accessor :dimensions, :empty_models, :reply, :on_request, :status

    def initialize
      @calls = []
      @requested_dimensions = []
      @dimensions = 1536
      @markers = {}
      @status = '200 OK'
    end

    def key(marker)
      token = "sk-fixture-#{marker}-#{'x' * 24}"
      @markers[token] = marker
      token
    end

    def service_account
      @service_account ||= JSON.generate(type: 'service_account', private_key: OpenSSL::PKey::RSA.new(2048).to_pem,
                                         client_email: 'vertex@example.com', project_id: 'sample',
                                         token_uri: 'https://oauth2.googleapis.com/token')
    end

    def handle(host, request)
      path = request.path.split('?').first
      oauth = %w[www.googleapis.com oauth2.googleapis.com].include?(host) && path.end_with?('/token')
      raw = request.body || request.body_stream&.read
      body = JSON.parse(raw) unless oauth || raw.blank?
      model = body&.dig('model')
      model ||= path[%r{/models/([^/:]+):}, 1]
      marker = oauth ? 'mint' : account(request)
      calls << [request.method, host, path, model, marker]
      requested_dimensions << (body&.dig('dimensions') || body&.dig('parameters', 'outputDimensionality')) if embedding_path?(path)
      on_request&.call(calls.last) || response(host, path, model, body)
    end

    private

    def account(request)
      token = request['x-api-key'] || request['authorization'].to_s.delete_prefix('Bearer ').delete_prefix('token ')
      @markers.fetch(token, 'unknown')
    end

    def embedding_path?(path)
      path.end_with?('/embeddings', ':predict')
    end

    def response(host, path, model, body)
      output = reply || 'Test OK.'
      case path
      when %r{/token$}
        { access_token: key('vertex'), token_type: 'Bearer', expires_in: 3600 }
      when %r{/models$}
        listing(host)
      when %r{/embeddings$}
        { data: Array(body.fetch('input')).each_index.map { |i| { index: i, embedding: Array.new(dimensions, 0.1) } },
          usage: { prompt_tokens: 3, total_tokens: 3 } }
      when /:predict$/
        { predictions: [{ embeddings: { values: Array.new(dimensions, 0.1), statistics: { token_count: 3 } } }] }
      when /:generateContent$/
        { candidates: [{ content: { parts: [{ text: output }] }, finishReason: 'STOP' }],
          usageMetadata: { promptTokenCount: 4, candidatesTokenCount: 2, totalTokenCount: 6 } }
      when %r{/messages$}
        { id: 'm', type: 'message', role: 'assistant', content: [{ type: 'text', text: output }],
          stop_reason: 'end_turn', model: model, usage: { input_tokens: 4, output_tokens: 2 } }
      when %r{/chat/completions$}
        return chat_stream(output) if body['stream']

        { choices: [{ message: { role: 'assistant', content: output }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 4, completion_tokens: 2, total_tokens: 6 } }
      else
        raise "Unexpected request to #{host}"
      end
    end

    def chat_stream(output)
      delta = { choices: [{ delta: { content: output } }] }
      usage = { choices: [], usage: { prompt_tokens: 4, completion_tokens: 2, total_tokens: 6 } }
      "data: #{delta.to_json}\n\ndata: #{usage.to_json}\n\ndata: [DONE]\n\n"
    end

    def listing(host)
      model = if host == 'api.anthropic.com'
                { id: 'claude-test', type: 'model', display_name: 'Alpha', created_at: '2026-01-01T00:00:00Z' }
              else
                { id: 'gpt-test-listed', object: 'model', created: 1 }
              end
      { object: 'list', data: empty_models ? [] : [model], has_more: false, first_id: nil, last_id: nil }
    end
  end

  def wire
    @wire ||= Recorder.new
  end

  def intercept_chat_requests
    allow_any_instance_of(Net::HTTP).to receive(:connect)
    allow_any_instance_of(Net::HTTP).to receive(:transport_request) do |http, request, &block|
      payload = wire.handle(http.address, request)
      type = payload.is_a?(String) ? 'text/event-stream' : 'application/json'
      llm_response(payload, status: wire.status, content_type: type, &block)
    end
  end
end

RSpec.configure do |config|
  config.include ChatWire, :chat_wire
  config.before(:each, :chat_wire) { intercept_chat_requests }
end
