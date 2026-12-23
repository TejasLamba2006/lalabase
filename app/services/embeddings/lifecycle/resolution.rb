# frozen_string_literal: true

# Keep the proposed configuration separate from active and approved generation routes.
# Entry point: decision, route, place
module Embeddings
  class Lifecycle
    class Resolution
      def initialize(store:)
        @store = store
        @org = store.org
        @active = store.active
        @pending = store.pending
        @source = store.generation(@active)
        @target = store.generation(@pending)
        @gap = store.history.where(state: 'aborted', from_activation_id: @active&.id).where('attempt > 0').exists?
        @commands = Commands.new(store:)
        @proposal = proposal
      end

      def decision(outlook: false)
        reader = route(:reader)
        writer = route(:writer)
        build = route(:build)
        routes = ROLES.index_with { |role| route(role, outlook: true) } if outlook
        recipients = routes&.slice(:reader, :writer)&.transform_values { |way| @store.recipient(way.package_id, way.target) }
        Decision.new(activation_id: @active&.id, active: @source, proposal: @proposal, proposal_error: @proposal_error,
                     recipient_change: @source&.compare(@proposal), order: @pending&.receipt, approved: @target,
                     reader:, writer:, build:, action: action, gap: @gap || @pending&.state == 'paused',
                     order_scope: @pending&.approval&.fetch('scope'), outlook: routes, recipients:,
                     selected_package_id: @org.ai_package_id, ai_enabled: @org.ai_enabled?)
      end

      def place
        row = started? ? @pending : @active
        return unless row

        order = { order_id: @pending.id, attempt: @pending.attempt } if started?
        Place.new(activation_id: @active&.id, generation_id: row.target_generation_id, order_id: nil, attempt: nil).with(**order.to_h)
      end

      # An outstanding reservation closes the ordinary way. It opens only to
      # the transfer that names this very batch, in the attempt that took it.
      # outlook: see Decision.
      def route(role, batch: nil, outlook: false)
        route = Route.new(organisation_id: @org.id, role:, activation_id: @active&.id, generation_id: nil, target: nil,
                          package_id: nil, order_id: @pending&.id, attempt: @pending&.attempt, state: @pending&.state,
                          history_size: @store.history_size, batch_id: batch, reason: nil)
        row, target = destination(role, batch, outlook:)
        package_id = row.approval.fetch('package_id')
        @store.check_access!(package_id, target)
        permitted = route.with(generation_id: row.target_generation_id, target:, package_id:)
        @store.authority.authorize!(permitted, action: role)
        @store.check_delivery!(permitted) if outlook
        permitted
      rescue Refused => e
        route.with(reason: e.reason)
      end

      private

      def proposal
        id = @store.selected_package_id
        @store.target(id).tap { |target| @store.check_model!(id, target) }
      rescue Refused => e
        @proposal_error = e.reason
        nil
      end

      def action
        return @commands.next_action(@pending) if @pending
        return :initial unless @active
        return :none if @source == @proposal

        :review
      end

      def destination(role, batch, outlook:)
        raise Refused, :wrong_batch if batch && !reserved?(role, batch)

        if role == :reader
          raise Refused, :local unless @active
          raise Refused, :source_withdrawn if started? && !@pending.approval.fetch('keep_source')
        elsif started?
          raise Refused, :paused if @pending.state == 'paused'
          raise Refused, :unsettled if @pending.inflight_batch && batch.nil? && !outlook

          @commands.validate_order!(@pending, action: role)
          raise Refused, :activation_only if @pending.approval.fetch('scope') == 'activate'
          raise Refused, :budget if batch.nil? && @pending.reserved_units.positive? && @pending.reserved_units >= @pending.limit_units

          return [@pending, @target]
        else
          raise Refused, :not_started if role == :build
          raise Refused, :no_activation unless @active
          raise Refused, :gap if @gap && @source != @proposal
        end
        [@active, @source]
      end

      def started? = @pending.present? && @pending.state != 'approved'

      def reserved?(role, batch)
        role == :build && @pending&.inflight_batch&.values_at('id', 'attempt') == [batch, @pending&.attempt]
      end
    end
  end
end
