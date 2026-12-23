# frozen_string_literal: true

# Who sends which input: one sender per generation and input at a time.
# Entry point: hold, alone
module Embeddings
  class Lifecycle
    # A unique key keeps a second row out, not a second request. So a sender
    # claims its inputs before it looks whether they need a vector, and keeps
    # them until the vector is stored. Whoever waited then finds it.
    #
    # The claims are locks of the session: a request may take minutes, and no
    # transaction may stay open for that long. They live on one connection, so
    # that connection is kept until they are given back, on every way out. A
    # connection that broke has lost them, which #held! notices.
    class Claims
      # How long a second sender waits for the first one.
      PATIENCE = '10s'

      # names: what is claimed, for instance a generation with one input.
      # within: claims of the same run, which have to live on this connection.
      def self.hold(names:, within: nil, &)
        ApplicationRecord.with_connection { |connection| new(connection:, names:).hold(within:, &) }
      end

      # Does not wait. Whoever holds the name does the work.
      def self.alone(name:, &)
        ApplicationRecord.with_connection { |connection| new(connection:, names: [name]).hold(wait: false, &) }
      end

      def initialize(connection:, names:)
        @connection = connection
        # Always in the same order, so two senders never wait for each other.
        @keys = names.map { |name| Digest::SHA256.digest(name.join(':')).unpack1('q>') }.uniq.sort
      end

      attr_reader :session

      def hold(wait: true, within: nil)
        raise Refused, :transaction_open if @connection.transaction_open?

        @session = live_session
        raise Refused, :conflict if within && within.session != @session

        begin
          wait ? take : try
          yield self
        ensure
          give_back
        end
      end

      def held!
        raise Refused, :conflict unless live_session == @session
      end

      private

      def live_session = ApplicationRecord.uncached { @connection.select_value('SELECT pg_backend_pid()') }

      def take
        patience = @connection.select_value('SHOW lock_timeout')
        @connection.execute("SET lock_timeout = #{@connection.quote(PATIENCE)}")
        call('pg_advisory_lock')
      rescue ActiveRecord::LockWaitTimeout
        raise Deferred.new(:busy), cause: nil
      ensure
        @connection.execute("SET lock_timeout = #{@connection.quote(patience)}") if patience
      end

      def try
        acquired = call('pg_try_advisory_lock')
        return if acquired.all?

        @keys = @keys.zip(acquired).filter_map { |key, held| key if held }
        raise Deferred, :busy
      end

      def call(function)
        list = @keys.map { |key| Integer(key) }.join(', ')
        # These SELECTs change the session. A cached success on a second
        # pass would let two workers believe they both hold the same lock.
        ApplicationRecord.uncached do
          @connection.select_values("SELECT #{function}(key) FROM unnest(ARRAY[#{list}]::bigint[]) AS key")
        end
      end

      # What cannot be given back goes with the connection.
      def give_back
        return if @keys.empty?

        # A reconnect just before acquisition can leave the replacement
        # session holding our locks. Do not return it to the pool in doubt.
        return @connection.disconnect! if live_session != @session

        call('pg_advisory_unlock')
      rescue ActiveRecord::ActiveRecordError
        @connection.disconnect!
      end
    end
  end
end
