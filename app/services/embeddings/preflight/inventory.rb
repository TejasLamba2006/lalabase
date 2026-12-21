# frozen_string_literal: true

# The legacy key is a triple within a tenant. The new key is a generation
# within a tenant, even for two identical model and recipient snapshots.
# Entry point: compare, report
module Embeddings
  module Preflight
    class Inventory
      TRIPLE = %i[embedding_provider embedding_model embedding_dims].freeze

      # Private mappings for scoped read queries on the three new tables.
      class Generation < ApplicationRecord
        self.table_name = 'embedding_generations'
        acts_as_tenant :organisation
      end

      class Transition < ApplicationRecord
        self.table_name = 'embedding_transitions'
        acts_as_tenant :organisation
      end

      class Vector < ApplicationRecord
        self.table_name = 'embedding_vectors'
        acts_as_tenant :organisation
      end

      private_constant :Generation, :Transition, :Vector

      attr_reader :uncertainties

      def initialize(organisation:, target:)
        @org = organisation
        @target = target
        @uncertainties = []
        @expected = Hash.new(0)
        @held = { legacy: 0, generations: 0 }
        @legacy = {}
        @generations = {}
        @bindings = Hash.new { |hash, key| hash[key] = [] }
        read_spaces
        read_generations
        count_physical
      end

      def compare(batch)
        batch.group_by(&:type).each do |type, entries|
          sources = entries.index_by(&:id)
          @expected[type] += entries.count { |entry| entry.status == :ready }
          scope = { embeddable_type: type, embeddable_id: sources.keys }
          unless @legacy.empty?
            local(ContentEmbedding).where(scope).pluck(:embeddable_id, :source_hash, :indexed, *TRIPLE).each do |id, hash, indexed, *key|
              @legacy.fetch(key).fetch(:coverage).compare(sources.fetch(id), hash, indexed)
            end
          end
          next if @generations.empty?

          local(Vector).where(scope).pluck(:embeddable_id, :source_hash, :generation_id).each do |id, hash, generation_id|
            @generations.fetch(generation_id).fetch(:coverage).compare(sources.fetch(id), hash, true)
          end
        end
      end

      def report
        {
          pointer: @pointer, legacy: summaries(@legacy), generations: summaries(@generations),
          same_stamp_recipients: comparisons, held_raw_bytes: @held, legacy_reuse: false,
          assignment_evidence: :current_only
        }
      end

      private

      def local(model)
        model.where(organisation_id: @org.id).readonly
      end

      def read_spaces
        pointer = @org.active_embedding_space_id
        @pointer = pointer ? :invalid : :unset
        local(EmbeddingSpace).order(:id).each do |space|
          active = pointer == space.id
          @pointer = :resolved if active
          @uncertainties << :retired_pointer if active && space.retired_at
          key = space.triple.values_at(*TRIPLE)
          @legacy[key] = group(key, Recipient.legacy(space:)).merge(id: space.id, active:, retired: space.retired_at.present?)
        end
        @uncertainties << :invalid_pointer if @pointer == :invalid
      end

      def read_generations
        history = local(Transition).select(:target_generation_id, :kind, :state, :superseded_by_id,
                                           'inflight_batch IS NOT NULL AS unsettled').group_by(&:target_generation_id)
        local(Generation).order(:id).each do |row|
          key = TRIPLE.map { |attribute| row[attribute] }
          recipient = row.recipient.merge('provider' => row.embedding_provider)
          events = history.fetch(row.id, [])
          active = events.find { |event| event.state == 'completed' && event.superseded_by_id.nil? }
          @generations[row.id] = group(key, recipient, row.request_profile).merge(
            id: row.id, kind: recipient['kind'], active_kind: active&.kind, transitions: states(events)
          )
        end
      end

      def states(transitions)
        transitions.map do |event|
          @uncertainties << :unsettled_request if event.unsettled
          if event.state == 'completed'
            event.superseded_by_id ? :superseded : :active
          else
            @uncertainties << :open_transition unless event.state == 'aborted'
            event.state.to_sym
          end
        end.tally.sort.to_h
      end

      def group(key, binding, profile = nil)
        @bindings[key] << binding
        provider, model, dims = key
        { stamp: Destination.stamp(provider:, model:, dims:, profile:),
          recipient_comparison: Recipient.compare(left: binding, right: @target.recipient),
          coverage: Coverage.new }
      end

      def comparisons
        totals = Hash.new(0)
        @bindings.each_value do |bindings|
          bindings.combination(2) { |left, right| totals[Recipient.compare(left:, right:)] += 1 }
        end
        totals.sort.to_h
      end

      # Both tables check vector_dims(embedding) = embedding_dims. The composite
      # FK also binds that dimension to this tenant and generation.
      def count_physical
        local(ContentEmbedding).group(*TRIPLE, :embeddable_type, :indexed).order(*TRIPLE).count.each do |parts, count|
          key = parts.first(3)
          type, indexed = parts.last(2)
          @legacy[key] ||= group(key, { 'provider' => key.first }).merge(unregistered: true)
          @legacy.fetch(key).fetch(:coverage).physical(type, count, indexed ? count : 0)
          @held[:legacy] += 4 * key.last * count
        end
        @uncertainties << :missing_pointer if @pointer == :unset && @legacy.any?
        local(Vector).group(:generation_id, :embedding_dims, :embeddable_type).count.each do |(id, dims, type), count|
          @generations.fetch(id).fetch(:coverage).physical(type, count, nil)
          @held[:generations] += 4 * dims * count
        end
      end

      def summaries(groups)
        groups.values.map do |details|
          coverage = details.fetch(:coverage).report(@expected)
          @uncertainties << :source_loss if coverage.values.any? do |counts|
            counts.values_at(:orphan, :unknown, :empty, :repair).sum(&:to_i).positive?
          end
          details.merge(coverage:)
        end
      end
    end
  end
end
