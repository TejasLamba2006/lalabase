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
      PASSING = [*Shipment::UNSENT, :conflict, :unsettled].freeze

      def self.call(**) = new(**).call

      # A later part can be deferred even when an earlier answer was
      # discarded at commit. Those texts must stay out of the retry.
      attr_reader :sent_ids

      # place: what the work was meant for. It is done there or not at all.
      # hashes: input id => hash of the text it was meant for.
      # before_sending: called in front of a request, outside of any transaction.
      # sent_ids: shared with a queued record across its attempts.
      def initialize(organisation_id:, authority:, type:, ids:, place: nil, hashes: nil, before_sending: nil, sent_ids: nil)
        @lifecycle = Lifecycle.new(organisation_id:, authority:)
        @type = type
        @ids = ids.uniq.sort
        @place = place
        @hashes = hashes
        @before_sending = before_sending
        @cuts = Preflight::Cuts.new
        @pending = false
        @sent_ids = sent_ids || Set.new
      end

      # @return [Array<String>] the inputs that have the vector of their current text
      def call
        written = @ids.each_slice(OrganisationReindexer::BATCH_SIZE).flat_map { |ids| write(ids) }
        raise Deferred, :pending if @pending

        written
      end

      private

      def write(ids)
        shipment = Shipment.new(lifecycle: @lifecycle, type: @type, ids:, hashes: @hashes, cuts: @cuts)
        parts = send_or_part(shipment, ids)
        @pending ||= shipment.pending?
        shipment.done + parts.flat_map { |part| write(part) }
      end

      # Where one request takes fewer texts than these, nothing is sent yet: one
      # look finds out for all of them which still need a vector, and they go out
      # in parts, each a shipment of its own.
      # @return [Array<Array<String>>] the parts that are left to send
      def send_or_part(shipment, ids)
        route = open_route
        room = Shipment.room(route.target)
        return shipment.pack(route, sent_ids:) ? shipment.open.each_slice(room).to_a : [] if ids.size > room

        Claims.hold(names: ids.map { |id| [route.generation_id, @type, id] }) { |claims| send_once(shipment, route, claims) }
        []
      rescue Deferred
        raise
      rescue Refused => e
        raise if shipment.sent? || PASSING.exclude?(e.reason)

        raise Deferred.new(e.reason), cause: nil
      end

      def open_route
        route = @lifecycle.resolve.writer
        raise Refused, route.reason if route.reason

        # A direct call has no queued place. The first look binds all its
        # remaining shipments to the same generation and attempt.
        place = Place.of(route)
        @place ||= place
        raise Refused, :stale if @place != place

        route
      end

      # An input that changed before anything left is read again.
      def send_once(shipment, route, claims)
        tries = 0
        begin
          return unless shipment.pack(route, sent_ids:)

          @before_sending&.call
          shipment.deliver(route) { claims.held! }
          @sent_ids.merge(shipment.open)
        rescue Refused => e
          raise if e.reason != :drifted || shipment.sent? || (tries += 1) >= Shipment::ATTEMPTS

          retry
        end
        committed = Shipment.persist { @lifecycle.commit(route) { |store| shipment.store(store.org, route) } }
        shipment.done.concat(committed)
      end
    end
  end
end
