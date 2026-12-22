# frozen_string_literal: true

# Turns what one commit changed into messages for later.
# Entry point: call
module Embeddings
  class Lifecycle
    # The place is the one that is written at this moment, also while the way
    # there is closed: whether anything may be sent is asked when the work is
    # done. A record is worked on without a place as well, its words are
    # searched in any case. An input of its own is not.
    #
    # While a generation is being built, nearly everything is missing in it. That
    # belongs to its order, which was approved for it and has one worker. What
    # changed goes there beside the order, and what stayed the same does not.
    class Dispatch
      # Inputs of their own that are read at once. What is open among them goes
      # out together, so a few gaps in many symbols are one request.
      SLICE = 1000
      ROOM = OrganisationReindexer::BATCH_SIZE

      def self.call(**) = new(**).call

      # sources: type => ids that changed. again: those that only may have a gap.
      def initialize(organisation_id:, authority:, jobs:, sources:, again: {})
        @organisation_id = organisation_id
        @lifecycle = Lifecycle.new(organisation_id:, authority:)
        @jobs = jobs
        @sources = sources
        @again = again
      end

      def call
        @place = @lifecycle.place
        @sources = @sources.merge(@again) { |_, changed, same| changed | same } unless @place&.order_id
        ActsAsTenant.with_tenant(Organisation.find(@organisation_id)) do
          @sources.sort.each do |type, ids|
            next unless @place || owner?(type)

            ids.sort.each_slice(owner?(type) ? ROOM : SLICE) { |slice| @jobs.enqueue_all(messages(type, slice)) }
          end
        end
      end

      private

      def messages(type, ids)
        inputs = texts(type, ids).map { |id, text| [id, ContentEmbedding.source_hash_for(text)] }
        inputs.reject! { |input| filed.include?([type, *input]) } unless owner?(type)
        inputs.each_slice(owner?(type) ? 1 : ROOM).map do |group|
          Message.new(organisation_id: @organisation_id, role: @place ? 'writer' : 'local', place: @place, work: 'content', type:, inputs: group)
        end
      end

      def owner?(type) = SourceChanges::Tree::OWNERS.include?(type)

      # What has its vector already, for instance a symbol that was only read again.
      # Asked for all kinds together, in parts.
      def filed
        @filed ||= @sources.slice(*SourceChanges::Tree::INPUTS).then do |inputs|
          vectors = Vector.of(organisation_id: @organisation_id, generation_id: @place.generation_id).where(embeddable_type: inputs.keys)
          inputs.values.flatten.each_slice(SLICE).flat_map { |ids| vectors.where(embeddable_id: ids).pluck(:embeddable_type, :embeddable_id, :source_hash) }.to_set
        end
      end

      # What is gone meanwhile needs no message.
      def texts(type, ids)
        rows = type.constantize.where(organisation_id: @organisation_id, id: ids).order(:id)
        source = OrganisationReindexer::TARGETS.find { |target| target.fetch(:model) == type }
        return rows.pluck(:id, source.fetch(:text)) if source

        rows = rows.preload(:rich_text_content) if type == 'Ticket'
        with_work(type, rows.map { |row| [row.id, row.plain_text_version] })
      end

      # A record without a text has work only while fragments of an earlier one
      # are left. A file is read by a job of its own first.
      def with_work(type, texts)
        empty = texts.filter_map { |id, text| id if text.blank? }
        return texts if empty.empty?

        idle = empty - Fragment.where(organisation_id: @organisation_id, fragmentable_type: type, fragmentable_id: empty).distinct.pluck(:fragmentable_id)
        texts.reject { |id, _| idle.include?(id) }
      end
    end
  end
end
