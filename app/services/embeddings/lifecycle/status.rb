# frozen_string_literal: true

# Shows what stands and what would answer, one generation at a time.
# Entry point: report
module Embeddings
  class Lifecycle
    # For an internal view, and never a permission: what may be handed over is
    # decided by Completeness, under its lock and against an independent count.
    #
    # Three numbers that are easily taken for one: `held` rows stand in the
    # generation. `permitted` ones belong to a source that may be searched and
    # still says the same. `readable` ones are what a search gets right now,
    # which is nothing at all while its way is closed.
    class Status
      Report = Data.define(:activation_id, :current, :approved, :proposal, :proposal_error, :recipient_change, :order, :action, :gap,
                           :blocked, :unresolved, :findings, :retained)
      Held = Data.define(:id, :provider, :model, :dims, :profile, :stock)
      Stock = Data.define(:expected, :held, :permitted, :readable, :stale, :missing, :surplus)
      Retained = Data.define(:id, :rows, :disposable)

      def initialize(store:)
        @store = store
        @org = store.org
      end

      def report
        @decision = Resolution.new(store: @store).decision
        census = Census.new(org: @org, target: @decision.active, generation_ids: shown.keys)
        @unresolved = Hash.new { |all, type| all[type] = Hash.new(0) }
        counted = census.count { |type, inputs| note(type, inputs) }
        current, approved = [@store.active, @store.pending].map { |row| held(row.target_generation_id, counted) if row }
        Report.new(**@decision.to_h.slice(*Report.members), current:, approved:, proposal: stamp(@decision.proposal),
                                                            blocked: Lifecycle::ROLES.index_with { |role| @decision.public_send(role).reason },
                                                            unresolved: unresolved(census), retained:,
                                                            findings: census.findings.slice(*Census::UNRESOLVED_FINDINGS))
      end

      private

      # Generation id => target of what is current and what was approved.
      def shown
        @shown ||= [@store.active, @store.pending].compact.to_h { |row| [row.target_generation_id, @store.generation(row)] }
      end

      def stamp(target)
        target&.to_h&.slice(:provider, :model, :dims, :profile)
      end

      def held(id, counted)
        stock = counted.fetch(id).to_h do |type, counts|
          valid, stale = counts.values_at(:matching, :stale).map(&:to_i)
          [type, Stock.new(held: counts[:physical], permitted: valid, readable: readable(id, type, counts[:physical]), stale:,
                           surplus: counts[:physical] - valid - stale, **counts.slice(:expected, :missing))]
        end
        Held.new(id:, stock:, **stamp(shown.fetch(id)))
      end

      # Asked like a search asks, not concluded from the count.
      def readable(id, type, rows)
        reader = @decision.reader
        return 0 if rows.zero? || reader.reason || reader.generation_id != id

        Readable.call(sources: type.constantize.all, org: @org, generation_id: id, dims: reader.target.dims).count
      end

      # A fragment shares the verdict of its owner, which is counted as such.
      def note(type, inputs)
        inputs.each do |input|
          @unresolved[type][input.reason] += 1 if Census::UNRESOLVED.include?(input.status) && !input.assignment.key?(:owner_type)
        end
      end

      def unresolved(census)
        census.owners.each do |type, counts|
          counts.slice(*Census::UNRESOLVED).each_value { |reasons| @unresolved[type].merge!(reasons) }
        end
        @unresolved.transform_values(&:to_h).reject { |_, reasons| reasons.empty? }
      end

      def retained
        rows = Vector.where(organisation_id: @org.id).where.not(generation_id: shown.keys).group(:generation_id).order(:generation_id).count
        disposable = Retention.new(store: @store).disposable(rows.keys)
        rows.map { |id, count| Retained.new(id, count, disposable.include?(id)) }
      end
    end
  end
end
