# frozen_string_literal: true

require 'rails_helper'

# What the OpenAI family makes of an answer with an error status, asked through the
# real client (spec/support/llm_http_statuses.rb: only the socket is replaced).
#
# Until 2026-12-12 the provider knew three statuses (400, 401, 429) and caught them in
# six places with two different lists: the model list and the embeddings let a 400
# pass, and everywhere a 403, a 404 or a 5xx left as an error of the HTTP client. A
# chat on a model the key does not reach (OpenAI answers 404) was told "an unexpected
# error occurred", where Anthropic's answer to the same mistake read "refused".
#
# So every call the provider makes is asked with every status of the table: a status
# that one call forgets is a red line with the call's name on it.
RSpec.describe Lalabase::Llm::OpenAiProvider, 'the HTTP status of an answer', :ci_guard do
  include LlmHttpStatuses::OpenAiSocket

  subject(:provider) { described_class.new(api_key: 'sk-test-secret', chat_model: 'gpt-test-selected', embedding_model: 'text-embedding-3-small') }

  let(:messages) { [{ role: 'user', content: 'hi' }] }

  before { answer_open_ai_clients_from_the_socket }

  # The six calls of the client: the method, where its request goes, how to make it.
  calls = {
    '#chat' => [:post, '/v1/chat/completions', ->(provider) { provider.chat(messages: [{ role: 'user', content: 'hi' }]) }],
    '#stream_chat' => [:post, '/v1/chat/completions',
                       ->(provider) { provider.stream_chat(messages: [{ role: 'user', content: 'hi' }]) { |_| nil } }],
    '#embed_with_usage' => [:post, '/v1/embeddings', ->(provider) { provider.embed_with_usage(text: 'hi') }],
    '#embed_batch_with_usage' => [:post, '/v1/embeddings', ->(provider) { provider.embed_batch_with_usage(texts: %w[a b]) }],
    '#connectivity_check' => [:get, '/v1/models', lambda(&:connectivity_check)],
    '#chat_models' => [:get, '/v1/models', lambda(&:chat_models)]
  }.freeze

  calls.each do |name, (verb, path, call)|
    describe name do
      LlmHttpStatuses.table.each do |status, error_class|
        it "raises #{error_class.name.demodulize} for HTTP #{status}" do
          open_ai_answers(verb, path, status: status, body: { error: { message: "the words of #{status}" } })

          expect { call.call(provider) }.to raise_error(error_class) { |error|
            expect(error.class).to eq(error_class)
            expect(error.message).to eq(LlmHttpStatuses.message('openai', status, "the words of #{status}"))
          }
        end
      end

      # No answer is no status. A timeout and a refused connection stay the HTTP
      # client's own errors. The address check of a custom endpoint raises a
      # ConnectionFailed of its own (PublicEndpointAdapter::EndpointNotPublicError).
      [Faraday::TimeoutError.new('execution expired'),
       Faraday::ConnectionFailed.new('Failed to open TCP connection'),
       Lalabase::Llm::PublicEndpointAdapter::EndpointNotPublicError.new('the address is not public')].each do |failure|
        it "passes #{failure.class.name.demodulize} as it came: nobody answered" do
          open_ai_fails(verb, path, failure)

          expect { call.call(provider) }.to raise_error(failure.class) { |error| expect(error).to equal(failure) }
        end
      end
    end
  end

  describe 'what the error says' do
    it "is the provider's own sentence: the one thing that says what to change" do
      open_ai_answers(:post, '/v1/chat/completions', status: 404, body: {
                        error: { message: 'The model `gpt-9` does not exist or you do not have access to it.',
                                 type: 'invalid_request_error', param: nil, code: 'model_not_found' }
                      })

      expect { provider.chat(messages: messages) }.to raise_error(
        Lalabase::Llm::Provider::RequestRefusedError,
        'openai HTTP 404: The model `gpt-9` does not exist or you do not have access to it.'
      )
    end

    # OpenAI's answer to a key it does not take, as it comes: the sentence holds the
    # first and the last characters of the key. Every caller logs this error.
    it 'says the status alone for a key that was not taken: the sentence quotes the key' do
      open_ai_answers(:post, '/v1/chat/completions', status: 401, body: {
                        error: { message: 'Incorrect API key provided: sk-test-********cret. ' \
                                          'You can find your API key at the dashboard.',
                                 type: 'invalid_request_error', param: nil, code: 'invalid_api_key' }
                      })

      expect { provider.chat(messages: messages) }
        .to raise_error(Lalabase::Llm::Provider::AuthError, 'openai HTTP 401')
    end

    # The error of the HTTP client holds the whole request beside the answer, the
    # Authorization header with the key included, and its own message names the
    # address. The provider's error quotes the answer and nothing else.
    it 'names neither the key nor the address, and keeps the error it came from as its cause' do
      open_ai_answers(:post, '/v1/chat/completions', status: 400, body: { error: { message: 'no' } })

      expect { provider.chat(messages: messages) }.to raise_error(Lalabase::Llm::Provider::RequestRefusedError) { |error|
        expect(error.message).to eq('openai HTTP 400: no')
        expect(error.cause).to be_a(Faraday::BadRequestError)
        expect(error.cause.response.dig(:request, :headers, 'Authorization')).to include('sk-test-secret')
      }
    end

    it 'quotes an answer that is no JSON (the page of a gateway), cut' do
      open_ai_answers(:post, '/v1/embeddings', status: 502, body: "<html>Bad Gateway #{'x' * 900}</html>",
                                               headers: { 'Content-Type' => 'text/html' })

      expect { provider.embed_with_usage(text: 'hi') }.to raise_error(Lalabase::Llm::Provider::Error) { |error|
        expect(error.message).to start_with('openai HTTP 502: <html>Bad Gateway xxx')
        expect(error.message.length).to be < 350
      }
    end

    it 'says the status alone for an answer without a body' do
      open_ai_answers(:get, '/v1/models', status: 503, body: '', headers: {})

      expect { provider.connectivity_check }.to raise_error(Lalabase::Llm::Provider::Error, 'openai HTTP 503')
    end

    # A gateway that answers its own page and calls it JSON: the client fails at the
    # parser before it looks at the status, so the error is no client or server error
    # of Faraday's. It carries the status all the same, and the table reads it.
    it 'goes by the status of an answer the client could not parse' do
      open_ai_answers(:post, '/v1/chat/completions', status: 502, body: '<html>Bad Gateway</html>')

      expect { provider.chat(messages: messages) }.to raise_error(Lalabase::Llm::Provider::Error) { |error|
        expect(error).not_to be_a(Lalabase::Llm::Provider::RequestRefusedError)
        expect(error.http_status).to eq(502)
        expect(error.cause).to be_a(Faraday::ParsingError)
      }
    end
  end

  # The client can write every error answer to standard output, whole
  # (OpenAI.configuration.log_errors, its MiddlewareErrors). That line would hold what
  # the message above leaves out on purpose: the characters of a key in the sentence of
  # a 401, and whatever an endpoint a customer typed chose to write.
  describe 'what the client writes by itself' do
    it 'leaves standard output empty for a key that was not taken, whatever the process-wide setting says' do
      allow(OpenAI.configuration).to receive(:log_errors).and_return(true)
      open_ai_answers(:post, '/v1/chat/completions', status: 401, body: {
                        error: { message: 'Incorrect API key provided: sk-test-********cret.' }
                      })

      expect do
        expect { provider.chat(messages: messages) }.to raise_error(Lalabase::Llm::Provider::AuthError)
      end.not_to output.to_stdout
    end
  end

  describe 'an answer that is no error' do
    it 'is the result, as before' do
      open_ai_answers(:get, '/v1/models', status: 200, body: { data: [{ id: 'gpt-4o-mini', created: 1 }] })

      expect(provider.connectivity_check).to be(true)
      expect(provider.chat_models.map(&:id)).to eq(['gpt-4o-mini'])
    end

    # A 200 the client cannot parse is no refusal and no failing provider this table
    # knows: it stays the HTTP client's error, as every failure without an error status.
    it 'passes as it came when it cannot be parsed' do
      open_ai_answers(:get, '/v1/models', status: 200, body: '{not json')

      expect { provider.connectivity_check }.to raise_error(Faraday::ParsingError)
    end
  end

  describe Lalabase::Llm::OpenAiCompatibleProvider do
    let(:words) { { error: { message: 'what the endpoint wrote' } } }

    def compatible(**options)
      described_class.new(api_key: 'sk-test-secret', uri_base: 'https://llm.example.com/v1',
                          chat_model: 'my-model', embedding_model: 'my-embed', **options)
    end

    LlmHttpStatuses.table.each do |status, error_class|
      it "goes by the same table: HTTP #{status} is #{error_class.name.demodulize}" do
        open_ai_answers(:post, '/v1/chat/completions', status: status, body: words)

        expect { compatible.chat(messages: messages) }
          .to raise_error(error_class) { |error| expect(error.class).to eq(error_class) }
      end
    end

    # Provider#customer_endpoint?: what an endpoint somebody typed writes is not
    # shown, and the message of this error reaches pages (the flash of "ask the AI").
    it 'says the status and nothing the endpoint wrote when a customer typed the address' do
      open_ai_answers(:post, '/v1/chat/completions', status: 404, body: words)
      open_ai_answers(:post, '/v1/embeddings', status: 400, body: words)
      open_ai_answers(:get, '/v1/models', status: 403, body: words)
      provider = compatible

      [-> { provider.chat(messages: messages) }, -> { provider.stream_chat(messages: messages) { |_| nil } },
       -> { provider.embed_with_usage(text: 'hi') }, -> { provider.connectivity_check }, -> { provider.chat_models }]
        .each do |call|
          expect { call.call }.to raise_error(Lalabase::Llm::Provider::RequestRefusedError) { |error|
            expect(error.message).to match(/\Aopenai_compatible HTTP 40[034]\z/)
          }
        end
    end

    it "quotes an operator's endpoint, under the name the access is shown by" do
      open_ai_answers(:post, '/v1/chat/completions', status: 404, body: words)

      expect { compatible(operator_endpoint: true, provider_name: 'Mistral EU').chat(messages: messages) }
        .to raise_error(Lalabase::Llm::Provider::RequestRefusedError, 'Mistral EU HTTP 404: what the endpoint wrote')
    end
  end

  # A tripwire beside the examples above, for the seventh call somebody adds: the
  # family catches the HTTP client in one place, and no call of the client stands
  # outside it. Read as text: it sees a call written as `client.<method>` or
  # `build_client(...).<method>` on one line, not a client behind another name.
  describe 'the one place that catches the HTTP client' do
    sources = %w[open_ai_provider open_ai_compatible_provider].index_with do |file|
      Rails.root.join("app/services/lalabase/llm/#{file}.rb").read.lines.reject { |line| line.match?(/\A\s*#/) }
    end

    it 'is #with_mapped_errors, and there is no second rescue of it' do
      rescues = sources.transform_values { |lines| lines.grep(/\brescue\b.*\bFaraday\b/).size }

      expect(rescues).to eq('open_ai_provider' => 1, 'open_ai_compatible_provider' => 0)
    end

    # A call of the client, as a line of the source shows it: on `client` or on a
    # client built for one request, with or without the safe navigation.
    client_call = /\b(?:client|build_client\([^)]*\))&?\.\w/

    it 'stands around every call of the client' do
      client_calls = sources.values.flatten.grep(client_call)

      expect(client_calls.size).to be >= calls.size
      expect(client_calls.grep_v(/with_mapped_errors/)).to be_empty
    end

    it 'knows a call of the client in each of its spellings' do
      expect(['client.chat(parameters: body)', 'client&.embeddings(parameters: body)',
              'build_client(request_timeout: 5).models.list', 'build_client(request_timeout: 5)&.models'])
        .to all(match(client_call))
      expect(['def client', '@client ||= build_client', 'OpenAI::Client.new('].grep(client_call)).to be_empty
    end
  end
end
