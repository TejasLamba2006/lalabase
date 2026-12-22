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

      # Looked at again with the next run that has read their repository.
      PENDING = :revision_unverified

      # The inputs that have the vector of their current text.
      attr_reader :done

      # hashes: input id => the text the work was meant for, when it names one.
      # cuts: what earlier shipments of the same pass know of the texts. The look
      # at the commit, with every change waiting, cuts none that stood still.
      def initialize(lifecycle:, type:, ids:, hashes: nil, cuts: Preflight::Cuts.new)
        raise Refused, :invalid_input unless Preflight::Coverage::TYPES.include?(type) && ids.size <= OrganisationReindexer::BATCH_SIZE

        @lifecycle = lifecycle
        @type = type
        @ids = ids
        @hashes = hashes
        @cuts = cuts
        @sent = false
      end

      # Whether anything may have left this process.
      def sent? = @sent

      # Whether an input was left out that a run under way may bring back.
      def pending? = @pending

      # True when something has to be sent.
      def pack(route)
        @lifecycle.read(route) do |store|
          inputs = judge(store.org, route)
          inputs.select! { |id, input| @hashes[id] == input.source_hash } if @hashes
          kept = existing(store.org, route)
          @done, open = inputs.values.partition { |input| kept[input.id] == input.source_hash }
          @done.map!(&:id)
          @inputs = open.sort_by(&:id)
          @texts = texts(store.org)
        end
        @inputs.any?
      end

      # The block is asked last, in the same look at the database.
      def deliver(route, &)
        answer = @lifecycle.embed(route:, input: @texts) { |org| still_open!(org, route, &) }
        @vectors = Answer.vectors!(answer, inputs: @inputs.size, dims: route.target.dims)
      end

      # Inside Lifecycle#commit.
      def store(org, route)
        now = judge(org, route)
        rows = @inputs.zip(@vectors).filter_map { |input, vector| row(route, input, vector) if now[input.id] == input }
        Vector.upsert_all(rows, update_only: %i[source_hash embedding embedded_at], record_timestamps: false) if rows.any?
        @done += rows.pluck(:embeddable_id)
      end

      # The answer is here and was paid for. A lock that is taken for the
      # moment is no reason to lose it, and never one to ask again.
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

      def judge(org, route)
        inputs = Preflight::Sources.new(organisation: org, target: route.target, only: { @type => @ids }, cuts: @cuts).each_batch.to_a.flatten
        @pending = inputs.any? { |input| input.reason == PENDING }
        inputs.select { |input| input.status == :ready }.index_by(&:id)
      end

      def existing(org, route)
        Vector.of(organisation_id: org.id, generation_id: route.generation_id)
              .where(embeddable_type: @type, embeddable_id: @ids).pluck(:embeddable_id, :source_hash).to_h
      end

      # Read in the same snapshot as the verdict, which carries no text.
      def texts(org)
        source = OrganisationReindexer::TARGETS.find { |target| target.fetch(:model) == @type }
        found = @type.constantize.where(organisation_id: org.id, id: @inputs.map(&:id)).pluck(:id, source.fetch(:text)).to_h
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
