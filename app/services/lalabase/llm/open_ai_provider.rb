# frozen_string_literal: true

require 'openai'

module Lalabase
  module Llm
    class OpenAiProvider < Provider
      # System-wide embedding default. text-embedding-3-small is ~5x cheaper than
      # the former ada-002 ($0.02 vs $0.10 / 1M tokens), scores slightly higher on
      # MTEB, and returns 1536 dims natively — so it drops straight into the
      # existing vector(1536) columns/indexes with no schema change, only a
      # re-index (ada-002 vectors live in an incompatible space).
      #
      # The adapter does not read it: a request carries the model the adapter was
      # built with. The factory does, for the standard way of an organisation and for
      # an own access that names no model (Factory::STANDARD_EMBEDDING_MODELS).
      DEFAULT_EMBEDDING_MODEL = 'text-embedding-3-small'

      # Rough chars→tokens heuristic for the streaming fallback estimate.
      # Deliberate duplication with GoogleVertexProvider::CHARS_PER_TOKEN (same
      # twin comment there) — unify in the base class at the third occurrence.
      CHARS_PER_TOKEN = 4.0

      # Embedding models that do NOT accept the `dimensions:` request parameter
      # (Matryoshka output truncation, doc/embedding_v2_multidim_plan.md §3.2).
      # Only the legacy ada-002 rejects it (400); text-embedding-3-* accept it, as
      # do OpenAI-compatible endpoints that opt in — so this is a blocklist, not an
      # allowlist. #embedding_parameters sends `dimensions:` only when a dim is
      # EXPLICITLY configured AND the model matches no marker here; with no configured
      # dim nothing is sent and the request is byte-identical to pre-v2.
      #
      # Matched as SUBSTRING markers, not exact model names (PR 5, review #350
      # follow-up): the exact match let Azure deployment aliases through
      # (`ada-002-prod`, `my-ada-002`) and sent them a param they 400 on. The
      # misclassification risk is asymmetrically small — a wrongly suppressed
      # `dimensions:` ends at worst as a loud DimensionMismatchError, a wrongly sent
      # one as a loud 400, and nobody names a 3-family deployment "ada-002".
      EMBEDDING_DIMS_UNSUPPORTED_MODEL_MARKERS = %w[ada-002].freeze

      # The two forms of a request for vectors that a bound adapter knows: without the
      # `dimensions` field, whatever length is expected, or with it.
      NATIVE_PROFILE = 'v1:native'
      DIMENSIONS_PROFILE = 'v1:dimensions'

      # Reasoning models (GPT-5 and every later GPT generation, o1/o3/o4…) speak a
      # different wire dialect than the chat-completions models: they require
      # `max_completion_tokens` (NOT `max_tokens`) and reject any `temperature` other
      # than the default. chat_parameters branches on this so the ONE seam can drive
      # both families.
      #
      # "GPT-5 and later" is read from the generation number, so the next family needs
      # no new entry. Until 2026-11-29 the pattern named gpt-5 alone and every GPT-6
      # model got the old dialect. Measured that day against gpt-6-luna, gpt-6.1-sol and
      # gpt-6.1-terra: `max_tokens` is a 400 on all three, and gpt-6-luna answers a
      # `temperature` of 0.7 with a 400 unless `reasoning_effort` is `none`.
      #
      # An allowlist on purpose, not "everything but GPT-4": OpenAiCompatibleProvider
      # inherits this, and a Mistral or IONOS model must keep `max_tokens`.
      REASONING_MODEL_PATTERN = /\A(?:gpt-(?:[5-9]|[1-9]\d)|o[1-9])/i

      # On Chat Completions a GPT-6 model takes function tools only without reasoning.
      # At its own effort it answers with a 400: "Function tools with reasoning_effort
      # are not supported for gpt-6-luna in /v1/chat/completions. To use function tools,
      # use /v1/responses or set reasoning_effort to 'none'." Measured on 2026-11-29
      # against gpt-6-luna, gpt-6.1-terra and gpt-6.1-sol; gpt-5-mini takes tools at any
      # effort. #chat therefore sends 'none' with tools, unless the caller names an
      # effort. Tools::Runner sends tools with every turn but its last, so this is what
      # lets the assistant run on GPT-6, and it runs there without reasoning.
      #
      # ⚠️ gpt-6.1-sol refuses 'none' as well ("Supported values are: 'low', 'medium',
      # 'high', and 'xhigh'"). It takes no tools on this endpoint at all: a call with
      # tools raises RequestRefusedError until this provider speaks the Responses API.
      #
      # Only the generation that was measured. What a later one wants is not known.
      TOOLS_WITHOUT_REASONING_PATTERN = /\Agpt-6/i
      TOOL_CALL_REASONING_EFFORT = 'none'

      # max_tokens is the budget of the ANSWER (Provider#chat contract). A
      # reasoning model spends its reasoning tokens out of max_completion_tokens
      # as well, so with the bare limit the reasoning can use it all and leave an
      # empty or cut answer. The reserve goes on top; a caller that sets
      # max_completion_tokens in provider_options still wins.
      REASONING_RESERVE = 4_096

      # OpenAI's finish_reason is already close to the canonical vocabulary
      # (stop / length / tool_calls / content_filter). The only legacy quirk
      # is `function_call` (predecessor of tool_calls) — normalise so the
      # Runner only ever sees one identifier for "model wants to call a tool".
      STOP_REASON_MAP = {
        'function_call' => 'tool_calls'
      }.freeze

      # Canonical name "openai" — NOT the auto-derived "open_ai". This must match
      # the Factory key, the AiCredential.provider value, and the schema default
      # for embedding_provider, because it is BOTH the provenance stamp
      # (EmbeddingColumns) AND the key for chat credential/usage resolution
      # (chat_response_job). The derived "open_ai" silently broke BYOK matching
      # and produced 'open_ai' provenance that no AiCredential ever matched.
      def self.provider_name
        ::AiCredential::PROVIDER_OPENAI
      end

      # Embedding-capable (see Provider.supports_embeddings?); inherited by
      # OpenAiCompatibleProvider. The base embed path here runs the dimension guard
      # (Provider#guard_dimensions, configured dim or default 1536) on every returned
      # vector, so both OpenAI's own and an inheriting provider's are checked.
      def self.supports_embeddings?
        true
      end

      # The models list holds every kind of model an account can call: embeddings,
      # speech, images, moderation. A chat names one of the families below, and none
      # of the kinds that take another request than a chat with tools on this
      # endpoint. A list of names, not a proof: OpenAI's list carries no capability.
      # The `-pro` models (o1-pro, o3-pro, gpt-5-pro) answer on the Responses API only, and
      # gpt-6.1-sol takes no tools on Chat Completions (TOOLS_WITHOUT_REASONING_PATTERN):
      # chosen, the one breaks every chat and the other the assistant.
      CHAT_MODEL_FAMILIES = /\A(?:gpt-|o[1-9]|chatgpt-)/i
      NOT_A_CHAT_MODEL = /embedding|whisper|tts|audio|realtime|transcribe|image|dall-e|moderation|
                          search|instruct|codex|computer-use|deep-research|-pro\b|\Agpt-6\.1-sol\b/ix
      # The list is asked while a settings page is drawn: it answers fast or not at all.
      MODEL_LIST_TIMEOUT_SECONDS = 5

      # GET /v1/models, cut to the chat models (see CHAT_MODEL_FAMILIES), the newest
      # first by the date the list gives.
      def chat_models
        listed_models
          .select { |model| chat_model_id?(model['id']) }
          .sort_by { |model| [-model['created'].to_i, model['id'].to_s] }
          .map { |model| ChatModel.new(id: model['id'].to_s, label: model['id'].to_s) }
      end

      def default_embedding_model
        configured_embedding_model.presence || raise(missing_embedding_model)
      end

      def prepare_embedding_transport!
        supported = embedding_profile == NATIVE_PROFILE ||
                    (embedding_profile == DIMENSIONS_PROFILE && !blocklisted_for_dimensions?(default_embedding_model))
        raise Error, 'The request profile does not fit this embedding model' unless supported

        client
      end

      def chat(messages:, tools: nil, model: nil, max_tokens: 1500, temperature: 0.7, provider_options: {})
        model = chat_model_for(model)
        params = chat_parameters(messages: translate_messages(messages), model:, max_tokens:, temperature:,
                                 provider_options:)
        add_tools(params, tools, model) if tools.present?

        verify_chat_access!
        response = with_mapped_errors { client.chat(parameters: params) }
        msg = response.dig('choices', 0, 'message') || {}
        content = msg['content']
        raw_tool_calls = Array(msg['tool_calls'])

        result = {
          content: content.to_s.strip,
          tool_calls: raw_tool_calls.empty? ? nil : raw_tool_calls.map { |tc| parse_tool_call(tc) },
          stop_reason: normalise_stop_reason(response.dig('choices', 0, 'finish_reason')),
          model_used: model,
          token_usage: extract_token_usage(response, model: model)
        }
        if content.nil? && raw_tool_calls.empty?
          message = "OpenAI returned empty response: #{response.inspect}"
          # Stopped at the limit before any text: see Provider::TruncatedError.
          raise TruncatedError.new(message, result: result) if result[:stop_reason] == 'length'

          raise Error, message
        end

        result
      end

      def stream_chat(messages:, model: nil, max_tokens: 1500, temperature: 0.7, provider_options: {}, &on_chunk)
        raise ArgumentError, 'stream_chat requires a block' unless block_given?

        # stream_chat is called by Tools::Runner only for the *final* turn (no tools
        # parameter) — but the message history may already contain tool-call /
        # tool-result entries from earlier iterations and needs to be translated
        # into OpenAI wire format.
        messages = translate_messages(messages)

        model = chat_model_for(model)
        start_time = Time.current
        estimated_input = estimate_tokens(messages.sum { |m| m[:content].to_s.length })
        estimated_output = 0
        captured_content = +''
        real_usage = nil

        # ruby-openai's to_json_stream calls this proc with a SINGLE argument (the
        # parsed JSON chunk), NOT (chunk, bytesize). A strict 2-arg lambda raised
        # ArgumentError "given 1, expected 2" on every streamed answer — a latent bug
        # the former ticket chat exposed (tool-free, removed in S4-T1; it ALWAYS streamed,
        # while a chat with tool rounds usually answers via the non-streaming #chat and
        # never hit this). The splat tolerates a single arg here and any arity drift
        # across gem versions.
        #
        # With stream_options.include_usage, OpenAI emits a FINAL chunk whose choices
        # array is empty but which carries the real token usage — capture it and
        # prefer it over the char-based estimate below.
        streaming_proc = lambda do |chunk, *|
          real_usage = chunk['usage'] if chunk['usage'].present?
          delta = chunk.dig('choices', 0, 'delta', 'content')
          if delta.present?
            captured_content << delta
            estimated_output += [delta.split.length, 1].max
            on_chunk.call(delta)
          end
        rescue StandardError => e
          Rails.logger.error "OpenAiProvider streaming error: #{e.message}"
        end

        params = chat_parameters(messages:, model:, max_tokens:, temperature:, provider_options:)
                 .merge(stream: streaming_proc, stream_options: { include_usage: true })
        verify_chat_access!
        with_mapped_errors { client.chat(parameters: params) }

        # Prefer the provider's real counts; fall back to the estimate when the
        # endpoint omits usage (older / non-conforming OpenAI-compatible servers).
        usage = if real_usage
                  build_usage(real_usage['prompt_tokens'].to_i, real_usage['completion_tokens'].to_i,
                              model, start_time, estimated: false)
                else
                  build_usage(estimated_input, estimated_output, model, start_time, estimated: true)
                end

        { content: captured_content, model_used: model, token_usage: usage }
      end

      # Metering variant (S3): returns the vector AND the API's total_tokens so the
      # caller can book credits. #embed delegates here, so there is ONE embeddings
      # API call site. Inherited by OpenAiCompatibleProvider.
      #
      # guard_dimensions runs on the returned vector (embedding v2 PR 2): EVERY
      # vector that reaches a store is dimension-checked here, at the base embed
      # path — not just at OpenAiCompatibleProvider / GoogleVertexProvider. With no
      # configured dim the expectation is the 1536 default, so the real OpenAI
      # endpoint (native 1536) passes byte-for-byte as before.
      def embed_with_usage(text:, model: nil)
        params = embedding_parameters(model: embedding_model_for(model), input: text)
        verify_embedding_dispatch!
        response = with_mapped_errors { client.embeddings(parameters: params) }
        data, total_tokens = embedding_response(response, params[:model])
        yield data.pluck('index') if block_given?
        { embedding: guard_dimensions(data.dig(0, 'embedding'), total_tokens:), total_tokens: }
      end

      # Metering variant of the batch path (KI-Pakete P4a+), in the same shape as
      # #embed_with_usage is to #embed: ONE request, the vectors AND the API's
      # total_tokens. The usage block was always in this response — nothing read
      # it, which is why the reindex was a blind cost path (plan §2.4 finding 1).
      #
      # #embed_batch delegates here (base class), so there is ONE embeddings batch
      # call site and an unmetered caller cannot route around the meter.
      #
      # OpenAI accepts an array as input and returns embeddings in the same order.
      # Returns as many vectors as +texts+, each dimension-guarded (embedding v2
      # PR 2) so a bulk write can't stamp a triple onto a mis-sized vector.
      #
      # @yieldparam positions [Array] the `index` each returned vector names, for a
      #   caller that has to know that every text got exactly one vector.
      def embed_batch_with_usage(texts:, model: nil)
        return { embeddings: [], total_tokens: 0 } if texts.empty?

        params = embedding_parameters(model: embedding_model_for(model), input: texts)
        verify_embedding_dispatch!
        response = with_mapped_errors { client.embeddings(parameters: params) }
        data, total_tokens = embedding_response(response, params[:model])
        # Preserve response order for unnumbered batches. Pass malformed
        # positions through unchanged so callers can still book usage before
        # rejecting the answer.
        sorted = data.all? { |row| row['index'].is_a?(Integer) } ? data.sort_by { |row| row['index'] } : data
        yield sorted.pluck('index') if block_given?
        { embeddings: sorted.map { |row| guard_dimensions(row['embedding'], total_tokens:) }, total_tokens: }
      end

      # Lightweight connectivity probe for the settings "test connection" button —
      # lists models (does NOT spend tokens). Returns true when the endpoint answers
      # with at least one model; an answer with an error status is raised as the
      # provider error of its status (#with_mapped_errors), so the caller can say why.
      def connectivity_check
        verify_chat_access!
        response = with_mapped_errors { client.models.list }
        response['data'].is_a?(Array) && response['data'].any?
      end

      private

      # Two native models can return vectors of the same length. A compatible
      # endpoint may expose a deployment alias and report the underlying model.
      def embedding_response(response, requested_model)
        raise InvalidEmbeddingError, 'Invalid embedding response' unless response.is_a?(Hash)

        total_tokens = embedding_token_count(response['usage'], 'total_tokens')
        native_model = provider_name == AiCredential::PROVIDER_OPENAI && response.key?('model')
        raise InvalidEmbeddingError.new('Embedding model differs from request', total_tokens:) if native_model && !answered_by?(response['model'], requested_model)

        data = response['data'] || []
        raise InvalidEmbeddingError.new('Invalid embedding rows', total_tokens:) unless data.is_a?(Array) && data.all?(Hash)

        [data, total_tokens]
      end

      # OpenAI may name the version it served behind the requested model
      # (text-embedding-ada-002 is answered as text-embedding-ada-002-v2).
      def answered_by?(answered, requested_model)
        answered == requested_model || (answered.is_a?(String) && answered.sub(/-v\d+\z/, '') == requested_model)
      end

      # Builds the embeddings request params, appending `dimensions:` only when a
      # dim is EXPLICITLY configured and the model accepts it (see #send_dimensions?).
      # Shared by #embed_with_usage and #embed_batch so both call sites agree.
      def embedding_parameters(model:, input:)
        params = { model: model, input: input }
        params[:dimensions] = configured_embedding_dims if dimensions_requested?(model)
        params
      end

      # A bound adapter repeats the form its target was approved with. Neither the
      # settings of today nor the length decide it again.
      def dimensions_requested?(model)
        embedding_profile ? embedding_profile == DIMENSIONS_PROFILE : send_dimensions?(model)
      end

      # Send the Matryoshka `dimensions:` param only when a dim is EXPLICITLY
      # configured (configured_embedding_dims present) AND the model carries no
      # blocklist marker. With no configured dim the request stays byte-identical
      # to pre-v2 (no dimensions key), which keeps PR 1 behaviour-neutral.
      #
      # Overridden in OpenAiCompatibleProvider (PR 5): a third-party endpoint gets
      # the param only on explicit opt-in.
      def send_dimensions?(model)
        configured_embedding_dims.present? && !blocklisted_for_dimensions?(model)
      end

      def blocklisted_for_dimensions?(model)
        name = model.to_s
        EMBEDDING_DIMS_UNSUPPORTED_MODEL_MARKERS.any? { |marker| name.include?(marker) }
      end

      # Every call of the vendor's client runs in here, and nowhere else does this
      # family catch an error of the HTTP client: one place decides what an answer
      # with an error status means, by its STATUS (Provider::HTTP_STATUS_ERRORS),
      # for the chat, the stream, the embeddings and the model list alike. Until
      # 2026-12-12 six rescues named classes, in two different lists, and the
      # statuses none of them named left as the client's own errors.
      #
      # A failure without an answer is no status: a timeout, a refused connection,
      # an address that is not public (PublicEndpointAdapter). So is an answer
      # without an error status that the client cannot read. Both pass as they
      # came.
      #
      # ⚠️ Not seen here, and read as before: an answer whose status is no error.
      # A 200 that holds an `error` object, an `error` event inside a stream that
      # began with 200, a 3xx or a 204 the client hands on without a result. The
      # table is asked for a status from 400 on and for nothing else.
      #
      # A new call of the client goes through here. Guard:
      # spec/services/lalabase/llm/open_ai_provider_http_errors_spec.rb.
      def with_mapped_errors
        yield
      rescue Faraday::Error => e
        status = e.response_status.to_i
        raise if status < 400

        raise http_status_error(status, e.response_body)
      end

      def client
        @client ||= build_client
      end

      # One place that builds a client, so the one that lists the models with a short
      # timeout goes to the same address with the same key (OpenAiCompatibleProvider
      # overrides it with its endpoint and its address check).
      def build_client(uri_base: OpenAI::Configuration::DEFAULT_URI_BASE, **options, &)
        raise AuthError, I18n.t('services.llm.missing_api_key') if api_key.blank?

        # ruby-openai fills nil options from its process-wide configuration.
        # Its last merge is extra_headers, where nil removes the header entirely.
        #
        # log_errors off on purpose. Switched on, the client writes every error answer
        # to standard output, whole. #with_mapped_errors decides what of an answer is
        # said and logged: the status and the provider's sentence, and the status alone
        # for a key that was not taken (the sentence of a 401 quotes characters of the
        # key) and for an endpoint a customer typed. The client's own line held all of
        # it. Guard: spec/services/lalabase/llm/open_ai_provider_http_errors_spec.rb.
        OpenAI::Client.new(
          access_token: api_key,
          uri_base: uri_base,
          api_type: :openai,
          api_version: OpenAI::Configuration::DEFAULT_API_VERSION,
          extra_headers: { 'OpenAI-Organization' => organisation_id_param.presence },
          log_errors: false,
          **options, &
        )
      end

      def listed_models
        verify_chat_access!
        response = with_mapped_errors { build_client(request_timeout: MODEL_LIST_TIMEOUT_SECONDS).models.list }
        Array(response['data']).select { |model| model.is_a?(Hash) && model['id'].present? }
      end

      def chat_model_id?(id)
        id.to_s.match?(CHAT_MODEL_FAMILIES) && !id.to_s.match?(NOT_A_CHAT_MODEL)
      end

      def chat_parameters(messages:, model:, max_tokens:, temperature:, provider_options: {})
        params = { model: model, messages: messages, n: 1 }
        if reasoning_model?(model)
          # GPT-5 and later / o-series: max_completion_tokens (not max_tokens), and temperature
          # must stay at the model's default — omit it entirely.
          params[:max_completion_tokens] = max_tokens + REASONING_RESERVE
        else
          params[:max_tokens] = max_tokens
          params[:temperature] = temperature
        end
        # provider_options (e.g. presence_penalty, reasoning_effort) merged last so a
        # caller can pass model-specific knobs the seam doesn't model explicitly.
        params.merge(provider_options.to_h.symbolize_keys)
      end

      # The caller's own reasoning_effort is in params already (provider_options are
      # merged last in #chat_parameters) and stays.
      def add_tools(params, tools, model)
        params[:tools] = tools.map { |t| openai_tool_schema(t) }
        return unless TOOLS_WITHOUT_REASONING_PATTERN.match?(model.to_s)

        params[:reasoning_effort] ||= TOOL_CALL_REASONING_EFFORT
      end

      def reasoning_model?(model)
        REASONING_MODEL_PATTERN.match?(model.to_s)
      end

      def extract_token_usage(response, model:)
        usage = response['usage'] || {}
        input  = usage['prompt_tokens']     || 0
        output = usage['completion_tokens'] || 0
        build_usage(input, output, model, nil, estimated: false)
      end

      def build_usage(input_tokens, output_tokens, model, start_time, estimated:)
        # Cost is no longer computed in the provider — Lalabase::Llm::CostCalculator is
        # the single source (from the credential price fields), applied at tracking
        # time. cost_cents stays in the shape (0) to satisfy the exact-key contract.
        duration_ms = start_time ? ((Time.current - start_time) * 1000).round : nil
        Lalabase::Llm::TokenUsage.build(
          input_tokens: input_tokens, output_tokens: output_tokens, cost_cents: 0,
          model: model, estimated: estimated, duration_ms: duration_ms
        )
      end

      def estimate_tokens(char_count)
        (char_count / CHARS_PER_TOKEN).round
      end

      # Most canonical messages pass through unchanged (OpenAI natively supports
      # `role: 'system'|'user'|'assistant'|'tool'`). Only the assistant-with-
      # tool_calls form needs rewrapping into OpenAI's function-call envelope
      # (each call wrapped in {id, type:'function', function: {name, arguments: <JSON-string>}}).
      #
      # We do NOT compact away `content: nil` — OpenAI's API expects the
      # `content` key to be present (nullable) on every assistant turn, and
      # the plan §5.2 explicitly specifies `content: nil` for tool-call turns.
      # Stripping the key risks rejection by stricter API validators.
      def translate_messages(messages)
        messages.map do |m|
          next m unless m[:role].to_s == 'assistant' && m[:tool_calls].present?

          {
            role: 'assistant',
            content: m[:content],
            tool_calls: m[:tool_calls].map { |tc| openai_tool_call_envelope(tc) }
          }
        end
      end

      def openai_tool_schema(tool)
        {
          type: 'function',
          function: {
            name: tool[:name],
            description: tool[:description],
            parameters: tool[:input_schema]
          }
        }
      end

      def openai_tool_call_envelope(tool_call)
        {
          id: tool_call[:id],
          type: 'function',
          function: {
            name: tool_call[:name],
            arguments: JSON.generate(tool_call[:args] || {})
          }
        }
      end

      # M1-parity with AnthropicProvider: missing id or name is fail-fast.
      # Without this, a nil id reaches the Runner, comes back as
      # tool_call_id: nil, and 400s on the next round-trip far from the
      # actual cause.
      def parse_tool_call(raw_tc)
        id   = raw_tc['id']
        name = raw_tc.dig('function', 'name')
        if id.to_s.empty? || name.to_s.empty?
          raise Error,
                "OpenAI returned malformed tool_call (id=#{id.inspect}, name=#{name.inspect})"
        end

        # Defensive parse: OpenAI guarantees `function.arguments` is a JSON-encoded
        # string, but the model occasionally emits malformed JSON. Swallow the
        # parse error and surface empty args — the tool's own validation then
        # reports "missing required arg" via the normal Result#error path.
        args_str = raw_tc.dig('function', 'arguments').to_s
        args = begin
          JSON.parse(args_str)
        rescue JSON::ParserError
          {}
        end
        { id: id.to_s, name: name.to_s, args: args }
      end
    end
  end
end
