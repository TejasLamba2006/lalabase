# frozen_string_literal: true

# Check live permissions, approval terms and the expected state before each write.
# Entry point: preview, approve, execute, rehearse
module Embeddings
  class Lifecycle
    class Commands
      REASONS = %w[operator budget quota access source provider interrupted].freeze
      STATES = { start: %w[approved], resume: %w[paused ready], pause: %w[building], reserve: %w[building],
                 ready: %w[building], complete: %w[ready], abort: %w[approved building paused ready],
                 settle: %w[building paused aborted] }.freeze
      FINAL = %i[ready complete].freeze

      # cuts: what the rehearsal of a final step knows of the texts.
      def initialize(store:, cuts: nil)
        @store = store
        @cuts = cuts
        @org = store.org
        @authority = store.authority
      end

      def preview(actor:, kind:, package_id:, tier_key:, scope:, keep_source:, restore_activation_id: nil, restore_generation_id: nil)
        role, id = principal(actor)
        subject = Subject.new(organisation_id: @org.id, from_activation_id: @store.active&.id, kind:, approver_kind: role,
                              approved_by_id: id, package_id:, target: @store.target(package_id), tariff: @store.tariff(package_id), scope:, keep_source:,
                              restore_activation_id:, restore_generation_id:)
        price = review!(subject, tier_key, :preview)
        offer = Offer.new(SecureRandom.uuid, subject, tier_key, @org.ai_package_id, @store.history_size, price, nil)
        offer.with(seal: verifier.generate(offer.to_json))
      end

      def approve(offer:, actor:, disclosure: nil)
        raise Refused, :invalid_offer unless offer.is_a?(Offer) && offer.seal.is_a?(String) &&
                                             verifier.verified(offer.seal) == offer.with(seal: nil).to_json

        subject = offer.subject
        raise Refused, :stale unless subject.organisation_id == @org.id && offer.selection == @org.ai_package_id &&
                                     subject.from_activation_id == @store.active&.id
        raise Refused, :unauthorized unless principal(actor) == [subject.approver_kind, subject.approved_by_id]
        # A settings offer names the tier in force on the selected package.
        # It may have changed while the request waited for the organisation.
        raise Refused, :stale if disclosure && offer.tier_key != @store.selection_tier_key
        raise Refused, :stale unless review!(subject, offer.tier_key, :approve) == offer.price

        if disclosure
          comparison = { source: @store.active_disclosure.to_h, destination: @store.disclosure(subject.package_id, subject.target).to_h }
          raise Refused, :stale unless comparison.as_json == disclosure
        end
        raise Refused, :consumed if @store.history.where.not(id: @store.pending&.id).exists?(id: offer.id)

        if @store.pending
          # Two looks may name the same order. A replacement after an
          # intervening cancellation is a different confirmation.
          raise Refused, :stale if @store.history_size > offer.history_size + 1

          existing = validate_order!(@store.pending, action: :continue)
          # A settings confirmation describes one particular package, even
          # where an internal command could reuse an equivalent deployment.
          raise Refused, :conflict if disclosure && existing.package_id != subject.package_id

          equivalent = existing.with(package_id: subject.package_id) == subject && price_of(@store.pending) == offer.price
          raise Refused, :conflict unless equivalent && (@store.pending.id != offer.id || existing == subject)

          return @store.pending.receipt
        end
        raise Refused, :stale unless offer.history_size == @store.history_size
        return :unchanged if subject.kind == 'selection' && @store.generation(@store.active) == subject.target

        @store.create_order(offer)
      end

      # Everything a final step asks, without its effect.
      def rehearse(action, actor:, order:)
        verify!(permitted_row(action, actor:, order:), order, action)
      end

      def execute(action, actor:, order:, reason: nil, units: nil, batch_id: nil)
        row = permitted_row(action, actor:, order:, reason:, units:, batch_id:)
        case action
        when :start, :resume
          raise Refused, :budget if row.reserved_units.positive? && row.reserved_units == row.limit_units

          row.update!(state: 'building', attempt: row.attempt + 1, reason: nil)
        when :pause, :abort
          raise Refused, :invalid_reason unless REASONS.include?(reason)

          row.update!(state: action == :pause ? 'paused' : 'aborted', reason:, finished_at: (Time.current if action == :abort))
        when :reserve
          reserve!(row, units)
        when :settle
          raise Refused, :wrong_batch unless batch_id && row.inflight_batch&.fetch('id') == batch_id

          row.update!(inflight_batch: nil)
        when *FINAL
          verify!(row, order, action)
          action == :ready ? row.update!(state: 'ready') : hand_over!(row)
        end
        row.receipt
      end

      # Advertise a command for the original approver. Any operator override
      # and the live inventory are checked separately at execution time.
      def next_action(row)
        action = if row.inflight_batch
                   :settle
                 elsif row.state == 'paused' && row.reserved_units.positive? && row.reserved_units == row.limit_units
                   :abort
                 else
                   { 'approved' => :start, 'building' => :ready, 'ready' => :complete, 'paused' => :resume }.fetch(row.state)
                 end
        reason = 'budget' if action == :abort
        command = Command.new(row.receipt, row.approver_kind, row.approved_by_id, reason, nil, row.inflight_batch&.fetch('id'))
        authorize_command!(row, action, command)
        action
      rescue Refused
        :blocked
      end

      def validate_order!(row, action:)
        subject = Subject.new(**row.attributes.symbolize_keys.slice(:organisation_id, :kind, :approver_kind, :approved_by_id,
                                                                    :from_activation_id, :restore_activation_id),
                              **row.approval.symbolize_keys.slice(:package_id, :scope, :keep_source),
                              target: @store.generation(row), tariff: @store.tariff(row.approval.fetch('package_id')),
                              restore_generation_id: (row.target_generation_id if row.kind == 'rollback'))
        raise Refused, :stale unless subject.from_activation_id == @store.active&.id
        raise Refused, :price_changed unless validate!(subject, action:) == price_of(row)

        subject
      end

      private

      def permitted_row(action, actor:, order:, reason: nil, units: nil, batch_id: nil)
        raise Refused, :stale unless order.is_a?(Order) && order.organisation_id == @org.id

        row = action == :settle ? @store.settleable(order.id) : @store.pending
        raise Refused, :stale unless row && STATES.fetch(action, []).include?(row.state)

        current = row.receipt
        raise Refused, :stale unless order == current || halted_reservation?(action, current, order)

        role, id = principal(actor)
        raise Refused, :unauthorized unless role == 'operator' || [role, id] == [row.approver_kind, row.approved_by_id]

        authorize_command!(row, action, Command.new(current, role, id, reason, units, batch_id))
        raise Refused, :unsettled if row.inflight_batch && %i[ready complete start resume reserve].include?(action)

        row
      end

      def verify!(row, order, action)
        expected = @authority.inventory(order, action:)
        Completeness.new(org: @org, order:, target: @store.generation(row), cuts: @cuts).verify!(expected, action:)
      end

      # The predecessor first: it frees the one place of the current
      # activation, and the check at the commit asks for the successor.
      def hand_over!(row)
        @store.active&.update!(superseded_by_id: row.id)
        row.update!(state: 'completed', finished_at: Time.current)
      end

      # An independent pause or cancellation may have committed without the sender
      # receiving its receipt. Only reconcile the very same outstanding batch.
      def halted_reservation?(action, current, order)
        action == :settle && %w[paused aborted].include?(current.state) && current.inflight_batch &&
          %w[building paused].include?(order.state) && current == order.with(state: current.state, reason: current.reason)
      end

      def authorize_command!(row, action, command)
        @store.authorize_actor!(command.actor_kind, command.actor_id)
        @authority.authorize!(command, action:)
        validate_order!(row, action:) unless %i[abort pause settle].include?(action)
      end

      def verifier
        Rails.application.message_verifier('embedding-generation-offer')
      end

      def principal(actor)
        role = case actor
               when User then 'user'
               when Beuser then 'operator'
               end
        raise Refused, :unauthorized unless role && actor.persisted? && Lifecycle.uuid?(actor.id)

        [role, actor.id]
      end

      def review!(subject, tier_key, action)
        @store.validate_tier!(subject.package_id, tier_key)
        validate!(subject, action:)
      end

      def validate!(subject, action:)
        @store.authorize_actor!(subject.approver_kind, subject.approved_by_id)
        @store.check_access!(subject.package_id, subject.target)
        raise Refused, :stale unless @store.target(subject.package_id) == subject.target && @store.tariff(subject.package_id) == subject.tariff

        validate_kind!(subject)
        @authority.authorize!(subject, action:)
        price = @authority.price(subject, action:)
        raise Refused, :unpriced unless price.is_a?(Authority::Price) && Lifecycle.uuid?(price.price_basis) &&
                                        %w[credits micro_eur].include?(price.unit) && amount?(price.estimated_units) &&
                                        amount?(price.limit_units) && price.estimated_units <= price.limit_units

        price
      end

      def validate_kind!(subject)
        kinds = subject.from_activation_id ? %w[selection operator rollback] : %w[initial cutover]
        raise Refused, :invalid_order unless kinds.include?(subject.kind) && [true, false].include?(subject.keep_source)
        raise Refused, :unauthorized if %w[operator cutover].include?(subject.kind) && subject.approver_kind != 'operator'
        raise Refused, :unauthorized if subject.kind == 'selection' && subject.approver_kind != 'user'

        if subject.kind == 'rollback'
          raise Refused, :invalid_restore unless %w[activate delta].include?(subject.scope) &&
                                                 Lifecycle.uuid?(subject.restore_activation_id) && Lifecycle.uuid?(subject.restore_generation_id)

          row = @store.restored_activation(subject.restore_activation_id)
          raise Refused, :invalid_restore unless row && row.target_generation_id == subject.restore_generation_id &&
                                                 @store.generation(row) == subject.target
        elsif subject.restore_activation_id || subject.restore_generation_id || subject.scope != 'full'
          raise Refused, :invalid_order
        end
      end

      def price_of(row)
        Authority::Price.new(**row.approval.symbolize_keys.slice(:unit, :estimated_units, :price_basis), limit_units: row.limit_units)
      end

      def amount?(number)
        number.is_a?(Integer) && number.between?(0, 2**63 - 1)
      end

      def reserve!(row, units)
        raise Refused, :invalid_reservation unless amount?(units) && row.approval.fetch('scope') != 'activate'
        raise Refused, :budget unless units <= row.limit_units - row.reserved_units
        raise Refused, :invalid_reservation if units.zero? && row.limit_units.positive?

        marker = { 'id' => SecureRandom.uuid, 'attempt' => row.attempt, 'units' => units, 'reference' => SecureRandom.uuid }
        row.update!(reserved_units: row.reserved_units + units, inflight_batch: marker)
      end
    end
  end
end
