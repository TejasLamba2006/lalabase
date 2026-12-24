# frozen_string_literal: true

# What it would mean to approve one choice, measured for that very target.
# Entry point: report, moves?, selection_params
module Embeddings
  class Lifecycle
    # Everything a person is shown in front of an approval comes from one look,
    # so the state, the numbers and the offer belong together. The estimate is
    # counted for the target in question and never for what is stored as chosen.
    # It says how much there is to do. What may be spent is the price of the
    # offer, which only the authority can name.
    class Appraisal
      Report = Data.define(:decision, :candidate, :chosen, :ordered, :refusal, :offer, :today, :estimate, :progress, :missing, :unresolved,
                           :source_kept, :source, :destination, :choice)
      Choice = Data.define(:params, :chat, :ends_indexing)
      # The target the way the estimate reads one.
      Priced = Data.define(:provider, :model, :dims, :profile, :kind, :credential)
      Progress = Data.define(:held, :expected, :incomplete)

      def initialize(store:)
        @store = store
        @org = store.org
      end

      def report(actor:, package_id:)
        read_choice(package_id)
        moves = moves_to?(@candidate)
        offer = offer(actor:, package_id:, tier_key: @store.selection_tier_key) if moves && @decision.order.nil?
        # Two packages can share a deployment but make different promises.
        # Only the package named in the order is approved for this target.
        ordered = @decision.order && @candidate == @decision.approved && package_id == @store.pending.approval.fetch('package_id')
        # One pass over the texts covers both progress and the estimate.
        restoring = ordered && @decision.order_scope != 'full'
        measure(package_id, estimated: moves && !restoring) if @org.ai_enabled? && (moves || @decision.order)
        active = @store.active_disclosure
        current = { package_id: @store.active.approval.fetch('package_id'), known: active.recipient != :unknown, recipient: active.recipient } if active
        destination = @store.disclosure(package_id, @candidate)
        chosen = @store.selected_package_id == package_id
        choice = ordinary_choice(package_id, destination) unless moves || chosen
        # A package change compares the chosen packages. A model change
        # compares the accesses behind the search, which can be different.
        source = active && !choice ? active : selected_terms
        Report.new(decision: @decision, candidate: @candidate, chosen:, ordered:, refusal: @refusal, offer:, today: current,
                   source:, destination:, choice:,
                   estimate: @estimate&.report, progress: @progress, missing: @missing, unresolved: @unresolved,
                   source_kept: @store.pending&.approval&.fetch('keep_source'))
      end

      # Whether a choice names another target than the one that answers. One
      # that names none leaves the search where it is, and so does a first one.
      def moves?(package_id)
        moves_to?(candidate(package_id))
      end

      # Under the organisation lock, check the terms and the effect on new
      # content again. This needs no estimate or new generation.
      def selection_params(package_id)
        read_choice(package_id)
        return if @store.selected_package_id == package_id || moves_to?(@candidate)

        ordinary_choice(package_id, @store.disclosure(package_id, @candidate))&.params
      end

      private

      def read_choice(package_id)
        @decision = Resolution.new(store: @store).decision(outlook: true)
        @candidate = candidate(package_id)
      end

      def candidate(package_id)
        @store.target(package_id).tap { |target| @store.check_model!(package_id, target) }
      rescue Refused => e
        @refusal = e.reason
        nil
      end

      def moves_to?(target)
        target.present? && @store.active.present? && target != @store.generation(@store.active)
      end

      def selected_terms
        @selected_terms ||= @store.disclosure(@store.selected_package_id, nil)
      end

      def ordinary_choice(package_id, destination)
        package = @store.package(package_id)
        return if package && (!package.published? || package.selection_tier_unusable?)
        return if Lalabase::Llm::Factory.embedding_switch?(@org, package:)

        # The controller may have loaded a different chat tier before this
        # transaction. Bind the public hint to the choice it describes.
        chat = if package
                 tier = package.default_selection_tier
                 { tier: tier.label, recipient: Lalabase::Llm::Factory.tier_recipient_label(tier), model: tier.effective_chat_model }
               else
                 { recipient: Lalabase::Llm::Factory.own_chat_recipient_label(@org) }
               end
        # A cancelled build can leave a gap without changing the activation.
        # Bind the same warning the page shows to the choice.
        writer = @decision.outlook.fetch(:writer)
        ends_indexing = @decision.gap && @candidate.nil? && writer.reason.nil? && %w[building ready].exclude?(writer.state)
        review_context = [@decision.activation_id, @decision.gap, ends_indexing, selected_terms.to_h, destination.to_h, chat]
        params = Actors::SelectAiPackage.selection_params(@org, package:, review_context:)
        Choice.new(params:, chat:, ends_indexing:)
      end

      # An order that is under way takes no second one beside it, and the first
      # index of an organisation is not set up from here.
      def offer(**choice)
        Commands.new(store: @store).preview(**choice, kind: 'selection', scope: 'full', keep_source: true)
      rescue Refused => e
        @refusal = e.reason
        nil
      end

      def measure(package_id, estimated:)
        @estimate = Preflight::Estimate.new(organisation: @org, target: priced(package_id)) if estimated
        census = Census.new(org: @org, target: @candidate, generation_ids: [@store.active, @store.pending].compact.map(&:target_generation_id).uniq)
        counted = census.count do |_type, inputs|
          inputs.each do |input|
            @unresolved = true if Census::UNRESOLVED.include?(input.status)
            @estimate&.add(input) if input.status == :ready
          end
        end
        @unresolved ||= census.unresolved?
        @missing = lacking(counted, @store.active)&.then { |held, expected| expected - held }
        @progress = lacking(counted, @store.pending)&.then { |held, expected| Progress.new(held:, expected:, incomplete: @unresolved) }
      end

      # What a generation holds of the texts as they stand, and how many there are.
      def lacking(counted, row)
        stock = counted.fetch(row.target_generation_id).values if row
        [stock.sum { |counts| counts[:matching] }, stock.sum { |counts| counts[:expected] }] if stock
      end

      def priced(package_id)
        credential = @store.package(package_id)&.embedding_credential
        Priced.new(**@candidate.to_h.slice(:provider, :model, :dims, :profile), kind: credential ? 'system' : 'own', credential:)
      end
    end
  end
end
