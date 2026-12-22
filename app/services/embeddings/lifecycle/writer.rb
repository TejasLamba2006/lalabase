# frozen_string_literal: true

# Embeds named inputs into the generation that is written now.
# Entry point: call
module Embeddings
  class Lifecycle
    # The ordinary way of a change: one generation, the one the lifecycle
    # names for writing, never two. While an order is being built that is its
    # target. A build itself goes the way of Build.
    class Writer
      # Nothing was sent, and the reason passes by itself.
      PASSING = %i[drifted conflict unsettled].freeze

      def self.call(**) = new(**).call

      # place: what the work was meant for. It is done there or not at all.
      # hashes: input id => hash of the text it was meant for.
      # before_sending: called in front of a request, outside of any transaction.
      def initialize(organisation_id:, authority:, type:, ids:, place: nil, hashes: nil, before_sending: nil)
        @lifecycle = Lifecycle.new(organisation_id:, authority:)
        @type = type
        @ids = ids.uniq.sort
        @place = place
        @hashes = hashes
        @before_sending = before_sending
        @pending = false
      end

      # @return [Array<String>] the inputs that have the vector of their current text
      def call
        written = @ids.each_slice(OrganisationReindexer::BATCH_SIZE).flat_map { |ids| write(ids) }
        raise Deferred, :pending if @pending

        written
      end

      private

      def write(ids)
        shipment = Shipment.new(lifecycle: @lifecycle, type: @type, ids:, hashes: @hashes)
        route = open_route
        Claims.hold(names: ids.map { |id| [route.generation_id, @type, id] }) do |claims|
          send_once(shipment, route, claims)
        end
        @pending ||= shipment.pending?
        shipment.done
      rescue Deferred
        raise
      rescue Refused => e
        raise if shipment.nil? || shipment.sent? || PASSING.exclude?(e.reason)

        raise Deferred.new(e.reason), cause: nil
      end

      def open_route
        route = @lifecycle.resolve.writer
        raise Refused, route.reason if route.reason
        raise Refused, :stale if @place && @place != Place.of(route)

        route
      end

      # An input that changed before anything left is read again.
      def send_once(shipment, route, claims)
        tries = 0
        begin
          return unless shipment.pack(route)

          @before_sending&.call
          shipment.deliver(route) { claims.held! }
        rescue Refused => e
          raise if e.reason != :drifted || shipment.sent? || (tries += 1) >= Shipment::ATTEMPTS

          retry
        end
        Shipment.persist { @lifecycle.commit(route) { |store| shipment.store(store.org, route) } }
      end
    end
  end
end
