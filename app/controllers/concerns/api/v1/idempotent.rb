# frozen_string_literal: true

module Api
  module V1
    # Idempotency-Key on /api/v1 writes (cli_rest_plan D7): a client retrying a
    # write after a timeout sends the same key and gets the first answer back,
    # status and body, instead of a second comment or a second booking.
    #
    # Same table and store as the MCP writes (Mcp::IdempotencyStore), so keys
    # are per token. The fingerprint is method + path + parameters, never only
    # the parameters: an MCP call stores its tool arguments, so a key reused
    # across the two surfaces is a mismatch on either side and never replays the
    # other surface's answer.
    #
    # Runs as an around_action declared by the controller (`idempotent :create`),
    # so it sits INSIDE authentication and the read-only gate of
    # Api::V1::BaseController: a read-only token is refused before any replay,
    # and a replay goes to the token that stored it. Only a 2xx answer is
    # remembered; a refused write leaves the key free for the corrected retry.
    #
    # A replay checks no rights, deliberately: it hands the token the answer that
    # same token already received, nothing it has not seen; a new key goes
    # through every check. Keys do not expire. A retry must send the same bytes:
    # the fingerprint sorts only the top-level keys, so another encoding of the
    # same request is a mismatch (safe: it writes nothing). With a key the body is
    # parsed even where the action ignores it, so malformed JSON answers 400 there.
    # PostUploads fingerprints the files of a multipart write by their
    # contents and metadata, independently of their temporary paths.
    module Idempotent
      extend ActiveSupport::Concern

      HEADER = 'Idempotency-Key'
      MISMATCH = 'idempotency_key_reused'
      INVALID_KEY = 'invalid_idempotency_key'

      included do
        # The actions this controller declared, across its declarations: the
        # `only` of the one callback (below). A list, not proof: whether a write
        # route runs the key handling, as /api/v1/me promises, is asked of the
        # callback chain by spec/architecture/api_v1_writes_idempotent_guard_spec.rb.
        class_attribute :idempotent_actions, instance_writer: false, default: [].freeze
      end

      class_methods do
        # A controller may declare more than once (the conversations: `read`, then
        # `create` behind the around_action that must wrap it). Rails keeps ONE
        # callback per method name and lets the last declaration replace the one
        # before, with its `only`: so every declaration names all the actions
        # declared so far, and the callback stands where the last one put it.
        # Named with `only: actions`, the second declaration took the key handling
        # away from `read` while idempotent_actions still listed it. Guards:
        # spec/requests/api/v1/conversations_spec.rb ("with its key") and
        # spec/architecture/api_v1_writes_idempotent_guard_spec.rb, which reads
        # the callback chain, not idempotent_actions.
        def idempotent(*actions)
          self.idempotent_actions = (idempotent_actions + actions).uniq.freeze
          around_action :with_idempotency_key, only: idempotent_actions
        end
      end

      private

      # A key the store cannot hold (Mcp::IdempotencyStore.storable_key?, the rule
      # the MCP writes ask too) is refused before anything runs: the key is stored
      # only AFTER the write, so a key too long for the index wrote, failed to be
      # stored with a 500, and wrote again on every retry.
      def with_idempotency_key
        key = Mcp::IdempotencyStore.client_key(request.headers[HEADER])
        return yield unless key
        return render_invalid_idempotency_key unless Mcp::IdempotencyStore.storable_key?(key)

        store = Mcp::IdempotencyStore.new(token: current_token, tool_name: "rest:#{controller_path}##{action_name}",
                                          key: key, args: idempotency_fingerprint_args)
        stored = store.lookup
        return render_idempotency_mismatch if stored == :mismatch
        return replay_idempotent_answer(stored) if stored

        yield
        store.remember({ status: response.status, body: response.body }.to_json) if response.successful?
      end

      def idempotency_fingerprint_args
        { 'method' => request.request_method, 'path' => request.path,
          'params' => request.query_parameters.merge(request.request_parameters) }
      end

      # The stored body is the JSON string the first answer sent; rendered as is.
      # Nothing was authorized for this request, by design: the write it answers
      # for was, when it ran.
      def replay_idempotent_answer(record)
        answer = JSON.parse(record.response_content)
        skip_authorization
        render json: answer.fetch('body'), status: answer.fetch('status')
      end

      def render_invalid_idempotency_key
        skip_authorization
        render_error(error: INVALID_KEY, code: 'invalid_input',
                     message: Mcp::IdempotencyStore.unstorable_key_message(HEADER),
                     status: :unprocessable_entity)
      end

      def render_idempotency_mismatch
        skip_authorization
        render_error(error: MISMATCH, code: 'invalid_input', message: Mcp::IdempotencyStore::MISMATCH_ERROR,
                     status: :unprocessable_entity)
      end
    end
  end
end
