# frozen_string_literal: true

# What it would mean to approve one choice, measured for that very target.
# Entry point: report, moves?
module Embeddings
  class Lifecycle
    # Everything a person is shown in front of an approval comes from one look,
    # so the state, the numbers and the offer belong together. The estimate is
    # counted for the target in question and never for what is stored as chosen.
    # It says how much there is to do. What may be spent is the price of the
    # offer, which only the authority can name.
    class Appraisal
      Report = Data.define(:decision, :candidate, :moves, :refusal, :offer, :today, :estimate, :progress, :missing, :unresolved, :source_kept)
      # The target the way the estimate reads one.
      Priced = Data.define(:provider, :model, :dims, :profile, :kind, :credential)
      Progress = Data.define(:held, :expected)

      def initialize(store:)
        @store = store
        @org = store.org
      end

      def report(actor:, package_id:, tier_key:)
        @decision = Resolution.new(store: @store).decision(outlook: true)
        @candidate = candidate(package_id)
        moves = moves_to?(@candidate)
        offer = offer(actor:, package_id:, tier_key:) if moves && @decision.order.nil?
        # The one costly step, a pass over every text. Nothing asks for it while
        # nothing would be built. Beside an order it counts the progress of that
        # one, and estimates no choice that stays with what is there.
        measure(package_id, estimated: moves) if @org.ai_enabled? && (moves || @decision.order)
        Report.new(decision: @decision, candidate: @candidate, moves:, refusal: @refusal, offer:, today:,
                   estimate: @estimate&.report, progress: @progress, missing: @missing, unresolved: @unresolved,
                   source_kept: @store.pending&.approval&.fetch('keep_source'))
      end

      # Whether a choice names another target than the one that answers. One
      # that names none leaves the search where it is, and so does a first one.
      def moves?(package_id)
        moves_to?(candidate(package_id))
      end

      private

      def moves_to?(target)
        target.present? && @store.active.present? && target != @store.generation(@store.active)
      end

      def candidate(package_id)
        @store.target(package_id).tap { |target| @store.check_model!(package_id, target) }
      rescue Refused => e
        @refusal = e.reason
        nil
      end

      # An order that is under way takes no second one beside it, and the first
      # index of an organisation is not set up from here.
      def offer(**choice)
        Commands.new(store: @store).preview(**choice, kind: 'selection', scope: 'full', keep_source: true)
      rescue Refused => e
        @refusal = e.reason
        nil
      end

      # What is said about a package describes the access it has now. That is
      # today's recipient only while it is still the one that was approved.
      def today
        return unless @store.active

        package_id = @store.active.approval.fetch('package_id')
        known = begin
          @decision.active.compare(@store.target(package_id, retained: @decision.active)) == :same
        rescue Refused
          false
        end
        { package_id:, known: }
      end

      def measure(package_id, estimated:)
        @estimate = Preflight::Estimate.new(organisation: @org, target: priced(package_id)) if estimated
        census = Census.new(org: @org, target: @candidate, generation_ids: [@store.active, @store.pending].compact.map(&:target_generation_id).uniq)
        counted = census.count { |_type, inputs| inputs.each { |input| @estimate&.add(input) if input.status == :ready } }
        @unresolved = census.unresolved?
        @missing = lacking(counted, @store.active)&.then { |held, expected| expected - held }
        @progress = lacking(counted, @store.pending)&.then { |held, expected| Progress.new(held:, expected:) }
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
