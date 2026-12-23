# frozen_string_literal: true

# Fills the target of a started order with what is missing in it.
# Entry point: call
module Embeddings
  class Lifecycle
    # One pass over the inputs that are missing when it begins, one build per
    # organisation at a time. A later change comes the ordinary way, and a gap
    # that is left is shown and stops the handover: so are the symbols of a
    # repository that was being read just then. Nothing starts a second pass by
    # itself, whoever runs the order gives it again.
    #
    # Every request takes a reservation first, and the vectors commit together
    # with its settlement. A request whose outcome is unknown or useless keeps
    # the reservation: then nothing is sent until somebody settled it.
    class Build
      def self.call(**) = new(**).call

      # place: the order and the attempt this pass was meant for.
      def initialize(organisation_id:, authority:, place:)
        @organisation_id = organisation_id
        @lifecycle = Lifecycle.new(organisation_id:, authority:)
        @place = place
        @cuts = Preflight::Cuts.new
      end

      # @return [Lifecycle::Order] the order as the pass left it
      def call
        Claims.alone(name: ['build', @organisation_id]) do |worker|
          @worker = worker
          open_route
          missing.each { |type, ids| ids.each_slice(Shipment.room(@route.target)) { |slice| fill(type, slice) } }
        end
        @order
      end

      private

      def open_route
        decision = @lifecycle.resolve
        @route = decision.build
        raise Refused, @route.reason if @route.reason
        raise Refused, :stale unless Place.of(@route) == @place && @route.state == 'building'

        @order = decision.order
      end

      # The ids alone, so the size of the stock does not matter much. They keep
      # the order of the pass: by type, owner and id. A fragment is judged with its
      # whole owner, so the parts of one text belong together, in one request where the
      # provider takes several texts.
      def missing
        ids = Hash.new { |hash, type| hash[type] = [] }
        @lifecycle.read(@route) do |store|
          @approver = store.approver
          Census.new(org: store.org, target: @route.target, generation_ids: [@route.generation_id], cuts: @cuts).each_group do |type, inputs, kept|
            hashes = kept.fetch(@route.generation_id)
            ids[type].concat(inputs.select { |input| input.status == :ready && hashes[input.id] != input.source_hash }.map(&:id))
          end
        end
        ids
      end

      def fill(type, ids)
        shipment = Shipment.new(lifecycle: @lifecycle, type:, ids:, cuts: @cuts)
        Claims.hold(names: ids.map { |id| [@route.generation_id, type, id] }, within: @worker) do |claims|
          tries = 0
          while shipment.pack(@route)
            command(:reserve, units: 0)
            break if delivered?(shipment, claims)
            raise Deferred, :drifted if (tries += 1) >= Shipment::ATTEMPTS
          end
        end
      end

      # False when an input changed before anything was sent. That much is
      # known, so the reservation is given back and the inputs are read again.
      # Without a token nothing was sent either, but reading again brings none.
      def delivered?(shipment, claims)
        reserved = @lifecycle.reserved_route(@order)
        shipment.deliver(reserved) { claims.held! }
        @order = Shipment.persist { @lifecycle.commit(reserved) { |store| conclude(store, shipment, reserved) } }
        true
      rescue Refused => e
        raise if shipment.sent? || Shipment::UNSENT.exclude?(e.reason)

        command(:settle, batch_id: @order.inflight_batch.fetch('id'))
        raise Deferred.new(e.reason), cause: nil if e.reason == :not_sent

        false
      end

      def conclude(store, shipment, reserved)
        shipment.store(store.org, reserved)
        Commands.new(store:).execute(:settle, actor: @approver, order: @order, batch_id: reserved.batch_id)
      end

      def command(action, **)
        @order = @lifecycle.execute(action, actor: @approver, order: @order, **)
      end
    end
  end
end
