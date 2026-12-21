# frozen_string_literal: true

# Streams one decision per physical input, including rows outside today's scope.
# Entry point: each_batch
module Embeddings
  module Preflight
    class Sources
      Entry = Data.define(:organisation_id, :type, :id, :assignment, :status, :reason,
                          :source_hash, :characters, :bytes, :dims, :profile)
      BATCH_SIZE = OrganisationReindexer::BATCH_SIZE

      attr_reader :owners, :findings

      def initialize(organisation:, target:)
        @organisation = organisation
        @target = target
      end

      def each_batch(&block)
        return enum_for(:each_batch) unless block_given?

        @owners = ContentTypes.entries.to_h { |entry| [entry.model_name, {}] }
        @findings = Hash.new(0)
        ActsAsTenant.with_tenant(@organisation) do
          OrganisationReindexer::TARGETS.each do |source|
            if source[:model] == 'Fragment'
              enum_for(:each_fragment).each_slice(BATCH_SIZE, &block)
            else
              each_project_batch(source, &block)
            end
          end
        end
      end

      private

      def each_project_batch(source)
        inputs = ProjectSources.new(organisation: @organisation, findings:)
        inputs.relation(source.fetch(:model).constantize).find_in_batches(batch_size: BATCH_SIZE) do |batch|
          yield batch.map { |row|
            text = row.public_send(source.fetch(:text))
            entry(row, text, *inputs.check(row, text))
          }
        end
      end

      # A missing fragment is an owner finding. Only existing fragments have
      # an identity against which a vector can be checked.
      def each_fragment
        Owners.new(organisation: @organisation, findings:).each do |owner, assignment, status, reason|
          counts = owners.fetch(owner.class.name)
          (counts[status] ||= Hash.new(0))[reason] += 1
          owner.fragments.sort_by(&:id).each do |part|
            binding = assignment.merge(owner_type: owner.class.name, owner_id: owner.id, version_token: part.version_token)
            yield entry(part, part.plain_text_content, binding, status, reason)
          end
        end

        orphan_fragments.find_each(batch_size: BATCH_SIZE) do |part|
          reason = owners.key?(part.fragmentable_type) ? :orphan_fragment : :unknown_owner
          yield entry(part, nil, {}, :unknown, reason)
        end
      end

      # Also catches a fragment pointing at a foreign owner. Never constantize
      # a polymorphic name read from storage.
      def orphan_fragments
        known = ContentTypes.entries.map do |type|
          owner = type.model.where(organisation_id: @organisation.id)
                      .where(type.model.arel_table[:id].eq(Fragment.arel_table[:fragmentable_id]))
          Fragment.arel_table[:fragmentable_type].eq(type.model_name).and(owner.arel.exists)
        end
        Fragment.where(organisation_id: @organisation.id).where.not(known.reduce(&:or))
                .select(:id, :organisation_id, :fragmentable_type)
      end

      def entry(row, text, assignment, status, reason)
        input = text if status == :ready
        Entry.new(organisation_id: row.organisation_id, type: row.class.name, id: row.id,
                  assignment: assignment.freeze, status:, reason:,
                  source_hash: input && ContentEmbedding.source_hash_for(input),
                  characters: input&.length.to_i, bytes: input&.bytesize.to_i,
                  dims: @target&.dims, profile: @target&.profile)
      end
    end
  end
end
