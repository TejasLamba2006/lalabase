# frozen_string_literal: true

# Keep the proposed configuration separate from active and approved generation routes.
# Entry point: decision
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
        @proposal = proposal
      end

      def decision
        reader = route(:reader)
        writer = route(:writer)
        build = route(:build)
        Decision.new(activation_id: @active&.id, active: @source, proposal: @proposal, proposal_error: @proposal_error,
                     recipient_change: @source&.compare(@proposal), order: @pending&.receipt, approved: @target,
                     reader:, writer:, build:, action: action(writer), gap: @gap || @pending&.state == 'paused')
      end

      private

      def proposal
        id = @org.ai_package_id
        id = nil if id && @org.ai_package&.kind == 'custom'
        @store.target(id)
      rescue Refused => e
        @proposal_error = e.reason
        nil
      end

      def action(writer)
        return :settle if @pending&.inflight_batch
        return :abort if @pending&.state == 'paused' && @pending.reserved_units.positive? && @pending.reserved_units == @pending.limit_units
        return :blocked if @pending && %w[building ready].include?(@pending.state) && writer.reason && writer.reason != :budget

        if @pending
          action = { 'approved' => :start, 'building' => :verify, 'ready' => :complete, 'paused' => :resume }.fetch(@pending.state)
          Commands.new(store: @store).validate_order!(@pending, action:) if %i[start resume].include?(action)
          return action
        end
        return :initial unless @active
        return :none if @source == @proposal

        :review
      rescue Refused
        :blocked
      end

      def route(role)
        route = Route.new(organisation_id: @org.id, role:, activation_id: @active&.id, generation_id: nil, target: nil,
                          package_id: nil, order_id: @pending&.id, attempt: @pending&.attempt, state: @pending&.state,
                          history_size: @store.history_size, reason: nil)
        row, target = destination(role)
        package_id = row.approval.fetch('package_id')
        @store.check_access!(package_id, target)
        permitted = route.with(generation_id: row.target_generation_id, target:, package_id:)
        @store.authority.authorize!(permitted, action: role)
        permitted
      rescue Refused => e
        route.with(reason: e.reason)
      end

      def destination(role)
        started = @pending && @pending.state != 'approved'
        if role == :reader
          raise Refused, :local unless @active
          raise Refused, :source_withdrawn if started && !@pending.approval.fetch('keep_source')
        elsif started
          raise Refused, :paused if @pending.state == 'paused'
          raise Refused, :unsettled if @pending.inflight_batch
          raise Refused, :activation_only if role == :build && @pending.approval.fetch('scope') == 'activate'
          raise Refused, :budget if @pending.reserved_units.positive? && @pending.reserved_units >= @pending.limit_units

          Commands.new(store: @store).validate_order!(@pending, action: role)
          return [@pending, @target]
        else
          raise Refused, :not_started if role == :build
          raise Refused, :no_activation unless @active
          raise Refused, :gap if @gap && @source != @proposal
        end
        [@active, @source]
      end
    end
  end
end
