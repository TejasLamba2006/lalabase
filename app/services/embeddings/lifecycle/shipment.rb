# frozen_string_literal: true

# One request: the inputs it carries and the vectors that come back for them.
# Entry point: pack, deliver, store
module Embeddings
  class Lifecycle
    # An input is judged three times by the same rules: when it is read, right
    # in front of the request, and at the commit, alone with the sources. Its
    # text, its place and its release have to be the same each time. What
    # changed in between is thrown away. The change brought its own work along.
    class Shipment
      ATTEMPTS = 3

      # Looked at again with the next run of their repository.
      PENDING = :revision_unverified

      # Nothing left this process, and trying again later may help: an input that
      # changed on the way, or a token that could not be had.
      UNSENT = %i[drifted not_sent].freeze

      # How many inputs go into one request to this target. A shipment is one
      # request, so its mark, its reservation and its settlement speak for all it carries.
      def self.room(target)
        [OrganisationReindexer::BATCH_SIZE, Lalabase::Llm::Factory.texts_per_embedding_request(target.provider)].compact.min
      end

      # The inputs that have the vector of their current text.
      attr_reader :done

      # An oversized group is repacked in smaller shipments, each with its own claims.
      attr_reader :parts

      # hashes: input id => the text the work was meant for, when it names one.
      # cuts: what earlier shipments of the same pass know of the texts. The look
      # at the commit, with every change waiting, cuts none that stood still.
      def initialize(lifecycle:, type:, ids:, hashes: nil, cuts: Preflight::Cuts.new)
        raise Refused, :invalid_input unless SourceChanges::Tree::INPUTS.include?(type) && ids.size <= OrganisationReindexer::BATCH_SIZE

        @lifecycle = lifecycle
        @type = type
        @ids = ids
        @hashes = hashes
        @cuts = cuts
        @sent = false
      end

      # The inputs that still need a vector, once they were packed.
      def open = @inputs.map(&:id)

      # The build can resume after this input once the request is settled.
      def last_input = @inputs.last

      # Whether anything may have left this process.
      def sent? = @sent

      # Whether an input was left out that a run under way may bring back.
      def pending? = @pending

      # True when these inputs can go out as one request.
      def pack(route, sent_ids: nil, partition: false)
        @lifecycle.read(route, before_send: true) do |store|
          inputs = judge(store.org, route, packing: true)
          inputs.select! { |id, input| @hashes[id] == input.source_hash } if @hashes
          kept = existing(store.org, route)
          @done, open = inputs.values.partition { |input| kept[input.id] == input.source_hash }
          @done.map!(&:id)
          # A discarded answer must neither be sent again by this retry nor
          # count as done. A different job may still have filled the gap.
          open.reject! { |input| sent_ids.include?(input.id) } if sent_ids
          # A build keeps the census order through every split so an automatic
          # retry can resume at the next input. Ordinary writes use id order.
          @inputs = route.role == :build ? open : open.sort_by(&:id)
          batches = RequestBatch.split(@inputs, provider: route.target.provider, &:bytes)
          if partition || batches.many?
            @parts = batches.map { |batch| batch.map(&:id) }
          else
            @parts = []
            @texts = texts(store.org)
          end
        end
        @inputs.any? && @parts.empty?
      rescue RequestBatch::InputTooLarge
        raise Refused.new(:invalid_input), cause: nil
      end

      # The block is asked last, in the same look at the database.
      def deliver(route, &)
        answer = @lifecycle.embed(route:, input: @texts) { |org| still_open!(org, route, &) }
        @vectors = answer.vectors
      end

      # Inside Lifecycle#commit. The caller counts these ids only when the
      # transaction commits. A rolled back attempt can have a different result.
      def store(org, route)
        now = judge(org, route)
        rows = @inputs.zip(@vectors).filter_map { |input, vector| row(route, input, vector) if now[input.id] == input }
        Vector.upsert_all(rows, update_only: %i[source_hash embedding embedded_at], record_timestamps: false) if rows.any?
        rows.pluck(:embeddable_id)
      end

      # Retry only the local write. A busy lock should neither lose a paid
      # answer nor strand the reservation of an unsent request.
      def self.persist
        tries = 0
        begin
          yield
        rescue Refused => e
          raise if e.reason != :conflict || (tries += 1) >= ATTEMPTS

          retry
        end
      end

      private

      def still_open!(org, route)
        now = judge(org, route)
        kept = existing(org, route)
        raise Refused, :drifted unless @inputs.all? { |input| now[input.id] == input && kept[input.id] != input.source_hash }

        yield if block_given?
        @sent = true
      end

      def judge(org, route, packing: false)
        inputs = Preflight::Sources.new(organisation: org, target: route.target, only: { @type => @ids }, cuts: @cuts).each_batch.to_a.flatten
        # Only the packing decision says what was left out. A repository
        # may start or finish indexing while the other texts are away.
        @pending = inputs.any? { |input| input.reason == PENDING } if packing
        inputs.select { |input| input.status == :ready }.index_by(&:id)
      end

      def existing(org, route)
        Vector.of(organisation_id: org.id, generation_id: route.generation_id)
              .where(embeddable_type: @type, embeddable_id: @ids).pluck(:embeddable_id, :source_hash).to_h
      end

      # Read in the same snapshot as the verdict, which carries no text.
      def texts(org)
        found = @type.constantize.where(organisation_id: org.id, id: @inputs.map(&:id)).pluck(:id, SourceChanges::Tree::TEXTS.fetch(@type)).to_h
        @inputs.map do |input|
          found[input.id].tap { |text| raise Refused, :drifted unless ContentEmbedding.source_hash_for(text) == input.source_hash }
        end
      end

      def row(route, input, vector)
        { organisation_id: route.organisation_id, generation_id: route.generation_id, embeddable_type: input.type, embeddable_id: input.id,
          source_hash: input.source_hash, embedding_dims: route.target.dims, embedding: vector, embedded_at: Time.current }
      end
    end
  end
end
