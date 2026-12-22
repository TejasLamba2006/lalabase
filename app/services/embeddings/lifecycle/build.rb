# frozen_string_literal: true

# Fills the target of a started order with what is missing in it.
# Entry point: call
module Embeddings
  class Lifecycle
    # One pass over the inputs that are missing when it begins, one build per
    # organisation at a time. A later change comes the ordinary way, and a gap
    # that is left is shown and stops the handover. Nothing starts a second
    # pass by itself.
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
      end

      # @return [Lifecycle::Order] the order as the pass left it
      def call
        Claims.alone(name: ['build', @organisation_id]) do |worker|
          @worker = worker
          open_route
          missing.each { |type, ids| ids.each_slice(OrganisationReindexer::BATCH_SIZE) { |slice| fill(type, slice) } }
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

      # The ids alone, so the size of the stock does not matter much.
      def missing
        ids = Hash.new { |hash, type| hash[type] = [] }
        @lifecycle.read(@route) do |store|
          @approver = store.approver
          vectors = Vector.of(organisation_id: @organisation_id, generation_id: @route.generation_id)
          Preflight::Sources.new(organisation: store.org, target: @route.target).each_batch do |batch|
            batch.select { |input| input.status == :ready }.group_by(&:type).each do |type, inputs|
              kept = vectors.where(embeddable_type: type, embeddable_id: inputs.map(&:id)).pluck(:embeddable_id, :source_hash).to_h
              ids[type].concat(inputs.reject { |input| kept[input.id] == input.source_hash }.map(&:id))
            end
          end
        end
        ids.transform_values(&:sort)
      end

      def fill(type, ids)
        shipment = Shipment.new(lifecycle: @lifecycle, type:, ids:)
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
      def delivered?(shipment, claims)
        reserved = @lifecycle.reserved_route(@order)
        shipment.deliver(reserved) { claims.held! }
        @order = Shipment.persist { @lifecycle.commit(reserved) { |store| conclude(store, shipment, reserved) } }
        true
      rescue Refused => e
        raise if e.reason != :drifted || shipment.sent?

        command(:settle, batch_id: @order.inflight_batch.fetch('id'))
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
