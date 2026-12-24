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
    # the reservation: then nothing is sent until somebody settled it. One that
    # was refused before it left gives it back.
    #
    # A reservation closes the ordinary way for as long as its request takes, and
    # one request may carry a single text. A change that is put off more often than
    # its job tries again, or whose own answer arrives while a reservation stands,
    # is left out. That gap is one of those above: the next pass fills it.
    class Build
      def self.call(**) = new(**).call

      # Last settled request, including answers that could not be stored.
      # Only an automatic retry resumes here. A new pass starts at the beginning.
      attr_reader :after

      # place: the order and the attempt this pass was meant for.
      def initialize(organisation_id:, authority:, place:, after: nil)
        @organisation_id = organisation_id
        @lifecycle = Lifecycle.new(organisation_id:, authority:)
        @place = place
        @after = after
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
        previous = sort_key(@after) if @after
        ids = Hash.new { |hash, type| hash[type] = [] }
        @lifecycle.read(@route) do |store|
          @approver = store.approver
          Census.new(org: store.org, target: @route.target, generation_ids: [@route.generation_id], cuts: @cuts).each_group do |type, inputs, kept|
            hashes = kept.fetch(@route.generation_id)
            inputs.each do |input|
              next unless input.status == :ready && hashes[input.id] != input.source_hash
              next if previous && (sort_key(position(input)) <=> previous) <= 0

              ids[type] << input.id
            end
          end
        end
        ids
      end

      # Preflight::Sources visits the input types in registry order. Within
      # fragments it visits each kind of owner, then each owner and its parts
      # in UUID order. A position survives deletion of the last row it names.
      def position(input)
        return [input.type, input.id] unless input.type == 'Fragment'

        [input.type, input.assignment.fetch(:owner_type), input.assignment.fetch(:owner_id), input.id]
      end

      def sort_key(position)
        type, *ids = position
        ids[0] = SourceChanges::Tree::OWNERS.index(ids.first) if type == 'Fragment'
        [SourceChanges::Tree::INPUTS.index(type), *ids]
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
        shipment.parts.each { |part| fill(type, part) }
      end

      # False when an input changed before anything was sent: the inputs are read
      # again. Without a token reading again brings none, and every other refusal
      # stands. What is known in each case is that nothing left this process.
      def delivered?(shipment, claims)
        reserved = @lifecycle.reserved_route(@order)
        shipment.deliver(reserved) { claims.held! }
        @order = Shipment.persist { @lifecycle.commit(reserved) { |store| conclude(store, shipment, reserved) } }
        @after = position(shipment.last_input)
        true
      rescue Refused => e
        raise if shipment.sent?

        give_back
        raise Deferred.new(e.reason), cause: nil if e.reason == :not_sent
        raise if e.reason != :drifted

        false
      end

      # Where it may not be settled from here any more, that is left to a command.
      def give_back
        Shipment.persist { command(:settle, batch_id: @order.inflight_batch.fetch('id')) }
      rescue Refused
        nil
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
