# frozen_string_literal: true

require 'json'
require 'timeout'

module Lalabase
  module Llm
    # Provider interface for LLM calls. Concrete implementations (OpenAiProvider,
    # AnthropicProvider, OpenAiCompatibleProvider) wrap their respective vendor SDKs
    # and translate to/from the provider-neutral message format (OpenAI-style: array
    # of {role, content} hashes).
    #
    # Embeddings are supported by OpenAiProvider and OpenAiCompatibleProvider (a
    # custom-base-URL backend: Azure / LiteLLM / self-hosted). Anthropic raises
    # NotSupportedError for #embed (no embedding model).
    class Provider
      class Error < StandardError
        # The HTTP status of the answer this error was made from
        # (#http_status_error), nil for an error that came another way.
        attr_reader :http_status

        def initialize(message = nil, http_status: nil)
          super(message)
          @http_status = http_status
        end
      end

      class NotSupportedError < Error; end
      class AuthError       < Error; end
      class RateLimitError  < Error; end
      # The auth backend could not be reached, so nobody judged the key (Google's token
      # mint timed out or refused the connection). Still an AuthError for every caller
      # that rescues one; Lalabase::Llm::ConnectionCheck does not call it a rejected key.
      class AuthTransportError < AuthError; end
      # The provider UNDERSTOOD the request and refused it: an exhausted prepaid
      # balance, a model the key has no access to, a parameter the endpoint rejects.
      # Its own class because the two error properties a caller acts on differ from
      # every other failure here: retrying unchanged cannot help (unlike
      # RateLimitError), and the fix lives in the configured access rather than in the
      # key itself (unlike AuthError).
      #
      # ⚠️ It does NOT assert whose fault it is. A malformed request of OURS reaches the
      # endpoint as the same 400, so user-facing copy may name where to look and must
      # not claim the customer misconfigured anything.
      class RequestRefusedError < Error; end

      # A successful request can be billed even when its answer is unusable.
      class EmbeddingResponseError < Error
        attr_reader :total_tokens

        def initialize(message = nil, total_tokens: nil, **)
          super(message, **)
          # A failed request with no reported spend must not trigger the
          # minimum credit that applies to a completed search or indexing run.
          @total_tokens = total_tokens if total_tokens&.positive?
        end
      end

      # An embedding endpoint returned a vector whose dimension does not match the
      # space's expected dimension — raised by #guard_dimensions (see there).
      class DimensionMismatchError < EmbeddingResponseError; end

      # The response does not represent the input in the approved model.
      class InvalidEmbeddingError < EmbeddingResponseError; end

      # The answer hit max_tokens before a single word of it was written: a thinking
      # model can spend the whole limit on its thoughts. Still an Error, so every
      # caller that rescues Error behaves as before. It carries the result hash of
      # #chat (empty content, stop_reason 'length', token_usage) because the call
      # was billed: Meetings::BaseLlmService meters it and reports 'truncated'.
      class TruncatedError < Error
        attr_reader :result

        def initialize(message = nil, result: {})
          super(message)
          @result = result || {}
        end
      end

      # What an answer with an HTTP error status means for a caller: ONE table for
      # every provider that reads the status itself (the OpenAI family from the
      # errors of its HTTP client, Vertex from its raw answers), read through
      # #http_status_error. AnthropicProvider maps the classes its SDK raises.
      #
      # The rule: a 4xx is the provider refusing what was asked
      # (RequestRefusedError: a model the key does not reach, a region that is not
      # served, a used-up balance, a parameter the model does not take; waiting
      # changes nothing). Anything else is the provider failing (Error: later may
      # work). Listed here is what the rule gets wrong: the key itself, and the 4xx
      # that the vendors' own clients ask again (408 and 409, beside 429).
      #
      # Until 2026-12-12 OpenAiProvider knew 400, 401 and 429, in six rescues with
      # two different lists, and every other status left as an error of the HTTP
      # client: a chat on a model the key may not use (404) was told "an unexpected
      # error occurred" where the same mistake on Anthropic read "refused".
      #
      # A caller's copy hangs on each class (key rejected, try again later, look at
      # the access). Guards: provider_spec.rb (one example per status) and
      # open_ai_provider_http_errors_spec.rb (every call of the client, every status).
      HTTP_STATUS_ERRORS = {
        401 => AuthError,
        408 => Error,
        409 => Error,
        429 => RateLimitError
      }.freeze

      # How much of a provider's own words an error carries: the sentence that says
      # what to change, never a page of them.
      HTTP_ERROR_WORDS_LIMIT = 300

      # Fallback embedding dimension when none is configured on the provider
      # (embedding_dims: nil). Historically the hard "1536-lane" invariant
      # (doc/embedding_provider_abstraction_plan.md); with v2 the dimension is a
      # first-class, configurable part of the vector-space triple
      # (doc/embedding_v2_multidim_plan.md §3.2), and this constant is only the
      # default. #guard_dimensions checks against the CONFIGURED dim when set,
      # otherwise this default — so nil still means 1536, exactly as before.
      DEFAULT_EMBEDDING_DIMS = 1536

      attr_reader :api_key, :organisation_id_param, :organisation, :api_base,
                  :configured_embedding_model, :configured_chat_model,
                  :configured_embedding_dims, :additional_config, :billing_credential

      # @param api_key [String]
      # @param organisation_id_param [String, nil] Optional OpenAI org-id header.
      # @param organisation [Organisation, nil] For usage tracking.
      # @param uri_base [String, nil] Custom base URL for OpenAI-compatible endpoints
      #   (ignored by OpenAiProvider, which always talks to api.openai.com).
      # @param embedding_model [String, nil] Model selected by the factory for
      #   embedding requests. A chat adapter needs none.
      # @param chat_model [String, nil] The model selected by the organisation or
      #   supplied by its package tier. Without it only a model list may be requested.
      # @param chat_guard [Proc, nil] Factory check for an organisation's chat access.
      #   Called before each send, including retries, tools, streams and token exchange.
      # @param embedding_guard [Proc, nil] Recheck the selected destination, opt-in and quota
      #   before embedding requests, including any token exchange.
      # @param embedding_space [Symbol, nil] Identifies a configured writer, active reader or rollback.
      # @param search_key [String, nil] Identifies the active reader and its organisation
      #   so a query vector cannot be reused after a change of destination.
      # @param provider_name [String, nil] Effective/display provider name for
      #   ATTRIBUTION + provenance (#effective_provider_name), e.g. "Mistral EU".
      #   Distinct from the routing key #provider_name.
      # @param additional_config [Hash, nil] Non-secret routing extras from the
      #   credential's additional_config JSON column (GoogleVertexProvider:
      #   project_id + location). NEVER secrets — the column is plaintext.
      # @param embedding_dims [Integer, nil] Configured embedding dimension of the
      #   vector space (doc/embedding_v2_multidim_plan.md §3.2). nil = unset →
      #   #guard_dimensions falls back to DEFAULT_EMBEDDING_DIMS and providers do
      #   NOT send an explicit dimension request param (byte-identical to pre-v2).
      # @param billing_credential [AiCredential, nil] The system credential this
      #   call actually runs on, resolved ONCE by the Factory (nil = BYOK, the org
      #   pays its provider directly). Quota gate and UsageTracking attribution read
      #   THIS object instead of re-resolving by provider name, so metering can
      #   never land on a different credential than the one that served the call
      #   (KI-Pakete P0, doc/ki_pakete_plan.md §4.1 — with packages, several
      #   credentials of the same provider are in service at once and a name-based
      #   second resolution would be ambiguous).
      # @param embedding_dispatch [Proc, nil] The last question of a caller that has to
      #   know whether a text may have left: asked directly in front of the one request
      #   that carries it (#verify_embedding_dispatch!), never for the exchange of a
      #   token. nil = the embedding_guard answers there as well.
      # @param embedding_profile [String, nil] The request profile this adapter is bound
      #   to, together with its model and its dimensions. nil = not bound: a caller may
      #   name another model, and the adapter works out the dimensions field as ever.
      # @param operator_endpoint [Boolean] true only when uri_base is the endpoint an
      #   operator put on an AiCredential (Factory#operator_endpoint?). Anything else,
      #   above all an endpoint a customer typed, is judged again for every connection
      #   (PublicEndpointAdapter). Defaults to false, so a construction path that
      #   forgets to say is guarded rather than trusted.
      def initialize(api_key:, organisation_id_param: nil, organisation: nil, uri_base: nil,
                     embedding_model: nil, chat_model: nil, provider_name: nil, additional_config: nil,
                     embedding_dims: nil, billing_credential: nil, operator_endpoint: false, chat_guard: nil,
                     embedding_guard: nil, embedding_space: nil, search_key: nil, embedding_dispatch: nil, embedding_profile: nil)
        @chat_guard = chat_guard
        @embedding_guard = embedding_guard
        @embedding_dispatch = embedding_dispatch
        @embedding_profile = embedding_profile
        @embedding_space = embedding_space
        @search_key = search_key
        @api_key = api_key
        @organisation_id_param = organisation_id_param
        @organisation = organisation
        @api_base = uri_base
        @configured_embedding_model = embedding_model
        @configured_chat_model = chat_model
        @configured_provider_name = provider_name
        @additional_config = additional_config
        @configured_embedding_dims = embedding_dims
        @billing_credential = billing_credential
        @operator_endpoint = operator_endpoint
      end

      def operator_endpoint?
        @operator_endpoint == true
      end

      # Did a customer type the address this provider talks to? Only then may the
      # words of a failure not be shown: they tell an open port from a closed one, and
      # with an endpoint somebody typed that is a scan of whatever it reaches
      # (AiConnectionCheckable). No endpoint means the vendor's own one; an endpoint
      # the operator put on an AiCredential is the operator's (Factory#operator_endpoint?).
      def customer_endpoint?
        api_base.present? && !operator_endpoint?
      end

      # Non-streaming chat completion.
      #
      # @param messages [Array<Hash>] Canonical (provider-neutral) message form:
      #   [{role: 'system'|'user'|'assistant'|'tool', content: String, tool_calls: [...]?, tool_call_id: String?}]
      #   Concrete providers translate this into their wire format. A system-only
      #   list is VALID input: dialects that require at least one conversation
      #   turn (Anthropic, Gemini) fold it into a single user turn (#split_system).
      # @param tools [Array<Hash>, nil] Optional tool schemas in provider-neutral form:
      #   [{name:, description:, input_schema: <JSON-Schema hash>}]. nil disables tool-use.
      # @param model [String, nil] Provider-specific model id. Falls back to #default_chat_model.
      # @param max_tokens [Integer] Budget of the ANSWER. A provider whose model
      #   thinks first puts its own reserve on top (GoogleVertexProvider::THINKING_BUDGET,
      #   OpenAiProvider::REASONING_RESERVE); callers never add one themselves. An
      #   answer that hit the limit before any text raises TruncatedError (with the
      #   result and its usage) in #chat of the OpenAI, Anthropic and Vertex
      #   providers, where they would otherwise raise "empty content".
      # @param temperature [Float]
      # @return [Hash] {content:, tool_calls: nil | Array, stop_reason: String,
      #                 model_used:, token_usage: {...}}.
      #   tool_calls elements: {id: String, name: String, args: Hash}.
      #   stop_reason canonical vocabulary (concrete providers map their dialect):
      #     'stop'          — normal end of response
      #     'length'        — hit max_tokens
      #     'tool_calls'    — model wants the Runner to execute tool calls
      #     'content_filter'— provider-side content filter triggered
      #   Unknown values pass through unchanged so the Runner can log them.
      # @param provider_options [Hash] Provider-specific extras merged into the
      #   vendor request (e.g. presence_penalty, reasoning_effort for OpenAI).
      #   Ignored by providers that don't support the given keys.
      def chat(messages:, tools: nil, model: nil, max_tokens: 1500, temperature: 0.7, provider_options: {})
        raise NotImplementedError
      end

      # Streaming chat. Calls block with each text delta as it arrives.
      #
      # @yield [String] text delta
      # @return [Hash] same shape as #chat
      def stream_chat(messages:, model: nil, max_tokens: 1500, temperature: 0.7, provider_options: {}, &on_chunk)
        raise NotImplementedError
      end

      # Project indexing uses the vector-only calls. Do not silently take
      # the first of several answers or a vector for a different text.
      def embed(text:, model: nil)
        embed_with_usage(text:, model:) { |positions| verify_embedding_positions!(positions, 1) }.fetch(:embedding)
      end

      # Embeddings WITH token usage — the metering entry point (S3). Returns
      # { embedding: Array<Float>, total_tokens: Integer } so the caller can book
      # credits for the run/search. #embed is the vector-only convenience wrapper
      # over this. Only embedding-capable providers implement it; Anthropic raises.
      #
      # @yieldparam positions [Array] the place each returned vector names, for a
      #   caller that has to know that the text got exactly one.
      def embed_with_usage(text:, model: nil) # rubocop:disable Lint/UnusedMethodArgument
        raise NotSupportedError, "Embeddings not supported by #{self.class.provider_name}"
      end

      # Validate each single-text response before sending the next input.
      # Providers supporting a batch still receive one request for all texts.
      def embed_batch(texts:, model: nil)
        return texts.map { |text| embed(text:, model:) } if self.class.texts_per_embedding_request == 1

        positions = nil
        vectors = embed_batch_with_usage(texts:, model:) { |reported| positions = reported }.fetch(:embeddings)
        # SymbolPersistence checks the count against the inputs. Also check
        # that each returned vector belongs at its place in that list.
        verify_embedding_positions!(positions, vectors.size) if positions.present?
        vectors
      end

      # Batch embeddings WITH token usage — the metering twin of #embed_batch
      # (KI-Pakete P4a+, doc/ki_pakete_p4_plan.md E6). Returns
      # { embeddings: Array<Array<Float>>, total_tokens: Integer } so a bulk run
      # can sum tokens across its batches and book ONE AiUsage row at the end.
      #
      # The default is the per-text fallback, and it is not a placeholder: the
      # Vertex :predict endpoint accepts a single instance per call and stays on
      # this path on purpose (GoogleVertexProvider, "the sovereign embedding
      # path"). Summing there is exactly as correct as reading a batch usage
      # block — the bill hangs on the token count, not on how many HTTP calls
      # carried it.
      #
      # @yieldparam positions [Array] the place in +texts+ of each vector that came
      #   back. An answer without a vector or with two of them shows there.
      def embed_batch_with_usage(texts:, model: nil)
        positions = []
        results = texts.each_with_index.map do |text, index|
          embed_with_usage(text: text, model: model) { |own| positions.concat(own.map { |position| index + position }) }
        end
        yield positions if block_given?
        { embeddings: results.map { |r| r[:embedding] },
          total_tokens: results.sum { |r| r[:total_tokens].to_i } }
      end

      # After adapter sorting every position must occur once. Some endpoints
      # return ordered results without any index fields. Generation batches
      # require explicit positions even for an otherwise ordered response.
      def self.embedding_positions_match?(positions, count:, allow_missing: false)
        return false unless positions.size == count
        return true if allow_missing && positions.all?(&:nil?)

        positions.each_with_index.all? { |position, index| position.eql?(index) }
      end

      # Lightweight probe for the settings "test connection" button. MUST NOT spend
      # tokens (it is not usage-tracked). Returns true on a successful round-trip;
      # may raise a mapped AuthError/RateLimitError so the caller can surface why.
      def connectivity_check
        raise NotImplementedError
      end

      # The fixed text of #answer_check: no tenant content, so the probe may run while
      # AI is still switched off for the organisation (Factory#chat_probe).
      ANSWER_CHECK_MESSAGES = [{ role: 'user', content: 'Reply with OK.' }].freeze
      ANSWER_CHECK_MAX_TOKENS = 16
      # The chat timeouts of the SDKs are minutes; this runs inside a page request.
      ANSWER_CHECK_TIMEOUT_SECONDS = 20

      # The second half of the "test connection" button: one tiny chat request with
      # the model a real request would use. #connectivity_check lists models or mints
      # a token and so cannot see what only a chat request meets: a model name the key
      # cannot use, a parameter the endpoint refuses, a key that may list models but
      # not send messages. It once reported green while every chat answer failed.
      #
      # It spends a handful of tokens on the configured access and is not metered: a
      # diagnostic an admin starts by hand, like the models probe, counted per person
      # instead (Rack::Attack `ai_connection_checks/user`). An answer cut at the limit
      # before any text (a thinking model) still proves the request was accepted.
      #
      # @return [true] or raises like #chat
      def answer_check
        Timeout.timeout(ANSWER_CHECK_TIMEOUT_SECONDS) do
          chat(messages: ANSWER_CHECK_MESSAGES, max_tokens: ANSWER_CHECK_MAX_TOKENS)
        end
        true
      rescue TruncatedError
        true
      end

      # What a caller logs that must not log the words of an error (the request it
      # answers carries somebody's text, and a provider can repeat parts of it): the
      # class, and the HTTP status where the error was made from an answer. Any
      # error may be asked, also one that is no provider's.
      def self.error_kind(error)
        status = error.http_status if error.respond_to?(:http_status)
        status ? "#{error.class.name} (HTTP #{status})" : error.class.name
      end

      # What a page that every member reads says about an error of a provider: a
      # sentence of our own, with the HTTP status where the error was made from an
      # answer. THE ONE OWNER for a column or a text that is shown (the tooltip of a
      # failed indexing, the status of a repository index with its history and its
      # mail). Never the message: it holds the provider's own sentence, which can
      # name the account of an access the reader knows nothing of, the answer of a
      # token endpoint, a response printed whole, or the id of a credential. Whose
      # words a message holds is not asked, the class decides: every Provider::Error,
      # also one this code worded. The message is for the log.
      #
      # @return [String, nil] nil for an error that is none of a provider: the
      #   caller keeps its own text for it
      def self.error_for_readers(error)
        return unless error.is_a?(Error)

        status = error.http_status
        return I18n.t('services.llm.error_for_readers.answered', status: status) if status

        I18n.t('services.llm.error_for_readers.failed')
      end

      # @return [String] the ROUTING key, e.g. "openai", "anthropic",
      #   "openai_compatible". This keys PROVIDER_CLASSES and AiCredential lookup
      #   and must never drift — do NOT overload it with a display name.
      def self.provider_name
        name.demodulize.sub(/Provider\z/, '').underscore
      end

      delegate :provider_name, to: :class

      # Capability declaration: can this provider serve embeddings? Drives the
      # purpose validation in AiCredentialProviderRules (a chat-only provider
      # must not carry purpose embedding/both). Embedding-capable providers
      # override to true (OpenAiProvider, inherited by OpenAiCompatibleProvider).
      def self.supports_embeddings?
        false
      end

      # How many texts one request for vectors may carry. nil: a batch is one
      # request. A caller that keeps track of each request cuts its work by this.
      def self.texts_per_embedding_request
        nil
      end

      # The name for ATTRIBUTION / provenance / Art. 13 transparency, which may be a
      # configured display name (e.g. "Mistral EU") set by the Factory from the
      # credential. Falls back to the routing key when nothing is configured, so an
      # unconfigured openai_compatible endpoint still stamps "openai_compatible"
      # rather than a misleading "openai".
      def effective_provider_name
        @configured_provider_name.presence || self.class.provider_name
      end

      def default_chat_model
        configured_chat_model.presence || raise(Error, I18n.t('shared.ai.unavailable.missing_model'))
      end

      # Passing an adapter to a search must not bypass selection, switch
      # direction or tenant isolation. Freshness is checked at transmission.
      def verify_search_access!(owner)
        return @search_key if @embedding_guard && @search_key && organisation.id == owner.id

        raise Factory::MissingCredentialError.new(reason: :access_changed)
      end

      def verify_indexing_access!(owner)
        raise Factory::MissingCredentialError.new(reason: :access_changed) unless @embedding_guard && @embedding_space == :configured && organisation.id == owner.id

        verify_embedding_access!
      end

      def verify_embedding_access!
        raise Factory::MissingCredentialError.new(reason: :invalid_embedding_access) if @chat_guard

        @embedding_guard&.call
      end

      # Directly in front of a request that carries a text, and of no other.
      def verify_embedding_dispatch!
        @embedding_dispatch ? @embedding_dispatch.call : verify_embedding_access!
      end

      # Builds what a bound adapter sends with, before the last look at its
      # permission. Nothing leaves the process here. Raises for a profile this
      # adapter cannot put into a request.
      def prepare_embedding_transport!
        raise NotSupportedError, "Embeddings not supported by #{self.class.provider_name}"
      end

      def verify_chat_access!
        raise Factory::MissingCredentialError.new(reason: :invalid_embedding_access) if @embedding_guard

        @chat_guard&.call
      end

      # One model a chat can name: `id` goes into the request, `label` is what a
      # person reads in a list.
      ChatModel = Struct.new(:id, :label, keyword_init: true)

      # The chat models this access can name, the newest first where the provider
      # says so, for the model choice of an organisation's own access
      # (Lalabase::Llm::ModelCatalogue). Like #connectivity_check it spends no tokens
      # and sends no tenant content.
      #
      # @return [Array<ChatModel>, nil] nil where the provider offers no list
      def chat_models
        nil
      end

      # The model this adapter was built with, for its requests and for the stamp of
      # their vectors. Subclasses that support embeddings override this and raise
      # without one: no adapter fills in a name of its own. What the standard way of
      # an organisation has always sent is resolved in front of the adapter
      # (Factory::STANDARD_EMBEDDING_MODELS). Default raises.
      def default_embedding_model
        raise NotSupportedError, "Embeddings not supported by #{self.class.provider_name}"
      end

      # The dimension this provider's vectors must have: the CONFIGURED
      # embedding_dims when set (doc/embedding_v2_multidim_plan.md §3.2),
      # otherwise DEFAULT_EMBEDDING_DIMS. Single resolver so the guard and any
      # request-parameter passthrough agree on the expectation.
      #
      # PUBLIC since embedding v2 PR 2: the provenance stamp
      # (Lalabase::Indexer::EmbeddingColumns) and later the backfill/delta-reindex
      # read the effective dim from OUTSIDE the provider to build the sidecar
      # triple. instance_double(Provider) only exposes the public interface, so
      # the spec story stays honest (no new stubbing).
      def expected_embedding_dims
        configured_embedding_dims || DEFAULT_EMBEDDING_DIMS
      end

      protected

      def verify_embedding_positions!(positions, count)
        return if Provider.embedding_positions_match?(positions, count:, allow_missing: true)

        raise InvalidEmbeddingError, 'Embedding positions do not match the returned vectors'
      end

      # A caller override is valid only on an already configured chat access.
      # In particular, an embedding adapter cannot be used for chat by passing model:.
      def chat_model_for(override)
        selected = default_chat_model
        override.presence || selected
      end

      attr_reader :embedding_profile

      # The model a request for vectors names. Asked before the access, the token and
      # the request, so a missing name never costs one of them.
      def embedding_model_for(override)
        model = override.nil? ? default_embedding_model : override
        raise missing_embedding_model if model.blank?
        raise Error, 'This access is bound to another embedding model' if embedding_profile && model != default_embedding_model

        model
      end

      def missing_embedding_model
        Factory::MissingCredentialError.new(reason: :missing_embedding_model)
      end

      # Normalize OpenAI-style messages into (system_prompt, conversation_messages) for
      # providers (like Anthropic) that split system from the message thread.
      #
      # A system-only request IS the request: turn-based APIs (Anthropic messages,
      # Gemini contents) reject a payload with no conversation turn at all, so the
      # joined instruction becomes the single user turn and the system slot stays
      # empty. An entirely empty/blank list is NOT repaired here — there is no
      # intent to carry, and rejecting it is the caller's bug to surface.
      def split_system(messages)
        system_parts, conversation = messages.partition { |m| m[:role].to_s == 'system' }
        system_prompt = system_parts.map { |m| m[:content] }.join("\n\n").presence
        return [nil, [{ role: 'user', content: system_prompt }]] if conversation.empty? && system_prompt

        [system_prompt, conversation]
      end

      # Maps a provider's raw stop/finish reason onto the canonical vocabulary
      # documented on #chat, via the concrete provider's STOP_REASON_MAP. Unknown
      # values pass through unchanged so the Runner can log them. Shared here
      # because only the MAP and how `raw` is read differ between providers — the
      # fetch-with-passthrough itself is identical.
      def normalise_stop_reason(raw)
        self.class::STOP_REASON_MAP.fetch(raw.to_s, raw.to_s)
      end

      # Some endpoints omit usage or encode counts as strings or JSON floats.
      def embedding_token_count(usage, key)
        return 0 if usage.nil?

        raise InvalidEmbeddingError, 'Invalid embedding usage' unless usage.is_a?(Hash)

        count = usage[key]
        return 0 if count.nil?
        return count.to_i if count.is_a?(String) && count.match?(/\A\d+\z/)
        return count.to_i if count.is_a?(Numeric) && count.finite? && count >= 0 && count == count.to_i

        raise InvalidEmbeddingError, 'Invalid embedding token count'
      end

      # Dimension guard: a vector whose length ≠ #expected_embedding_dims must fail
      # loudly HERE instead of as a pgvector 22000 on INSERT, far from the cause.
      # The expectation is the configured dim when set (so a 1024-space accepts
      # 1024 and rejects 1536), else the default. Called on the base OpenAiProvider
      # embed path (#embed_with_usage / #embed_batch), so EVERY vector that reaches a
      # store is checked — OpenAiCompatibleProvider inherits that path, and
      # GoogleVertexProvider (native 3072, truncated via outputDimensionality) guards
      # its own vectors the same way.
      def guard_dimensions(vector, total_tokens: nil)
        expected = expected_embedding_dims
        dims = vector.respond_to?(:length) ? vector.length : nil
        unless dims == expected
          message = "Embedding endpoint returned #{dims.inspect} dimensions, expected #{expected}"
          raise DimensionMismatchError.new(message, total_tokens:)
        end

        # A writer can silently coerce a null or a string to zero.
        return vector if vector.is_a?(Array) && vector.all? { |value| value.is_a?(Numeric) && value.real? && value.finite? }

        raise InvalidEmbeddingError.new('Invalid embedding values', total_tokens:)
      end

      # The error for an answer with an HTTP error status: the class by
      # HTTP_STATUS_ERRORS, the message "<provider> HTTP <status>: <its own words>".
      #
      # ⚠️ The message reaches pages (the flash of "ask the AI" prints it on the
      # organisation's own access, the connection check quotes it) and callers log
      # it, so it holds the answer and nothing of the request: no key, no address.
      # Two answers are not quoted either, and their error says its status alone
      # (#http_error_quoted?). A page every member reads takes no word of it.
      def http_status_error(status, body)
        status = status.to_i
        words = http_error_words(body) if http_error_quoted?(status)
        http_error_class(status).new(["#{http_error_label} HTTP #{status}", words.presence].compact.join(': '),
                                     http_status: status)
      end

      # Whose words an error carries. Not those of an endpoint a customer typed
      # (#customer_endpoint?): what it writes is anybody's text. And not those of a
      # 401: what a provider writes about a key can quote the key (OpenAI names its
      # first and last characters), and what a 401 means needs no sentence.
      def http_error_quoted?(status)
        status != 401 && !customer_endpoint?
      end

      # A provider whose status means something else overrides this, and says why
      # (GoogleVertexProvider: a 403 is its key).
      def http_error_class(status)
        HTTP_STATUS_ERRORS.fetch(status) { (400..499).cover?(status) ? RequestRefusedError : Error }
      end

      def http_error_label
        effective_provider_name
      end

      # The sentence a provider wrote into its answer, in the shapes that are in
      # use: an `error` object with a `message` (OpenAI, Google), an `error` that is
      # the sentence, a `message` or a `detail` at the top (Mistral, vLLM, FastAPI),
      # each also as the first entry of a list (a stream of Google), and the list of a
      # validation in the place of the sentence (#validation_words). A body that is
      # no JSON is quoted itself (the page of a gateway). The body is whatever a
      # server sent: a Hash the client parsed, text, bytes, nothing.
      def http_error_words(body)
        answer = body.is_a?(String) ? http_error_text(body) : body
        answer = answer.first if answer.is_a?(Array)
        words = answer.is_a?(Hash) ? http_error_sentence(answer) : answer
        one_line(words) if words.is_a?(String)
      end

      # What a message may hold of a provider's words: one line without control
      # characters, cut. The message is a line of a log, the value of a column, where
      # PostgreSQL refuses a NUL, and text of a flash, which lives in the session
      # cookie. Characters that only steer the display (an override of the writing
      # direction, a zero-width space) are left out: they draw nothing and change how
      # the line reads.
      def one_line(words)
        words.dup.force_encoding(Encoding::UTF_8).scrub
             .gsub(/\p{Cf}/, '').gsub(/[[:cntrl:]]/, ' ').squish[0, HTTP_ERROR_WORDS_LIMIT]
      end

      # A body that came as text: the answer in it where it is JSON, else the text
      # itself (the page of a gateway). Text that opens like JSON and does not parse
      # is neither: a stream hands over the first piece of an answer only, and half
      # an object is no sentence. Asked of the bytes, whatever encoding they claim.
      def http_error_text(body)
        parsed_json(body) || (body unless body.b.lstrip.start_with?('{', '['))
      end

      def http_error_sentence(answer)
        error = answer['error']
        candidates = [(error['message'] if error.is_a?(Hash)), error, answer['message'], answer['detail']]
        candidates.find { |candidate| candidate.is_a?(String) } ||
          candidates.lazy.filter_map { |candidate| validation_words(candidate) }.first
      end

      # The list of a validation (422): the `detail` of FastAPI, or the same one level
      # down (Mistral wraps it in `message`). Each entry names the field (`loc`) and
      # what is wrong with it (`msg`). Nothing else of an entry is read: its `input`
      # is the value that was sent, somebody's text, and the message is logged.
      def validation_words(value)
        value = value['detail'] if value.is_a?(Hash)
        return unless value.is_a?(Array)

        value.filter_map do |entry|
          next unless entry.is_a?(Hash) && entry['msg'].is_a?(String)

          [Array(entry['loc']).join('.').presence, entry['msg']].compact.join(': ')
        end.join('; ').presence
      end

      def parsed_json(text)
        JSON.parse(text)
      rescue JSON::ParserError, EncodingError
        nil
      end

      # True for a canonical assistant turn that carries tool calls. tool_calls: []
      # (empty Array) is treated identically to nil — both mean "no tool-calls on
      # this turn"; a canonical caller serialising from JSON can produce either
      # form. Shared by the Anthropic and Gemini message translators.
      def assistant_with_tool_calls?(msg)
        msg[:role].to_s == 'assistant' &&
          msg[:tool_calls].is_a?(Array) &&
          msg[:tool_calls].any?
      end

      # Generic text-serialisation for message translators (tool_result content,
      # assistant text-block wraps). When a caller passes a Hash/Array, JSON-encode
      # so the wire sees structured data instead of Ruby's #inspect output
      # (e.g. "{:rows=>...}").
      def coerce_to_text(content)
        return content if content.is_a?(String)
        return content.to_s if content.nil? || content.is_a?(Numeric) || content.is_a?(Symbol)

        JSON.generate(content)
      rescue JSON::GeneratorError
        content.to_s
      end
    end
  end
end
