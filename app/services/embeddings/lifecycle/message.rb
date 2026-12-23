# frozen_string_literal: true

# What a piece of work carries through the queue: names, checksums and the place it was meant for.
# Entry point: parse, payload
module Embeddings
  class Lifecycle
    # No text, no address, no access and no permission. Whoever takes a message
    # out of the queue asks for all of that again, so a message can be too old
    # and never too powerful. One that is not exactly of this form is dropped:
    # no reading of it is safe to guess.
    #
    # inputs: [id, checksum of the text it was meant for]. A repository has the
    # commit in its place, or nothing for the newest one.
    class Message < Data.define(:organisation_id, :role, :place, :work, :type, :inputs, :options)
      VERSION = 1
      ADDRESS = Place.members.map(&:to_s).freeze
      KEYS = ['v', *ADDRESS, *(members - [:place]).map(&:to_s)].sort.freeze
      CHECKSUM = /\A[0-9a-f]{64}\z/

      def self.parse(payload)
        raise Refused, :unknown_message unless payload.is_a?(Hash) && payload['v'] == VERSION && payload.keys.sort == KEYS

        place = Place.new(**payload.slice(*ADDRESS).symbolize_keys)
        message = new(place: (place if place.to_h.values.any?), **payload.except('v', *ADDRESS).symbolize_keys)
        raise Refused, :unknown_message unless message.known?

        message
      end

      def initialize(organisation_id:, role:, work:, place: nil, type: nil, inputs: [], options: {}) = super

      # A record with a text of its own, which is cut into fragments first.
      def owner? = SourceChanges::Tree::OWNERS.include?(type)

      def ids = inputs.map(&:first)

      def payload
        address = place ? place.to_h.stringify_keys : ADDRESS.index_with(nil)
        { 'v' => VERSION, **address, **to_h.except(:place).stringify_keys }
      end

      def known?
        return false unless Lifecycle.uuid?(organisation_id) && address? && inputs.is_a?(Array) && options.is_a?(Hash)

        case work
        when 'content' then content?
        when 'build' then build?
        when 'index', 'reindex' then repository?
        end
      end

      private

      # An order comes with its attempt, and what serves already without both.
      def address?
        return true unless place
        return false unless Lifecycle.uuid?(place.generation_id) && [place.activation_id, place.order_id].compact.all? { |id| Lifecycle.uuid?(id) }

        place.order_id ? place.attempt.is_a?(Integer) && place.attempt.positive? : place.attempt.nil? && place.activation_id
      end

      # A retry carries a single position in the census, even for a large build.
      def build?
        return false unless role == 'build' && type.nil? && inputs.empty? && place&.order_id
        return true if options.empty?
        return false unless options.keys == ['after'] && options['after'].is_a?(Array)

        source, *ids = options['after']
        return false unless SourceChanges::Tree::INPUTS.include?(source)
        return ids.size == 1 && Lifecycle.uuid?(ids.first) unless source == 'Fragment'

        ids.size == 3 && SourceChanges::Tree::OWNERS.include?(ids.first) && ids.drop(1).all? { |id| Lifecycle.uuid?(id) }
      end

      def content?
        return false unless role == (place ? 'writer' : 'local') && options.empty?

        room = owner? ? 1 : OrganisationReindexer::BATCH_SIZE
        (owner? || (place && SourceChanges::Tree::INPUTS.include?(type))) && inputs.size.between?(1, room) &&
          named? { |checksum| checksum.is_a?(String) && CHECKSUM.match?(checksum) }
      end

      # Reading a repository is the same work wherever its vectors go.
      def repository?
        [role, place, type, inputs.size] == ['local', nil, 'ProjectRepository', 1] &&
          named? { |commit| commit.nil? || (work == 'reindex' && commit.is_a?(String) && RepoReindexJob::COMMIT_SHA_PATTERN.match?(commit)) } &&
          options.keys.sort == %w[trigger user_id] && ProjectIndexRun::TRIGGERS.include?(options['trigger']) &&
          (options['user_id'].nil? || Lifecycle.uuid?(options['user_id']))
      end

      def named?
        inputs.all? { |input| input.is_a?(Array) && input.size == 2 && Lifecycle.uuid?(input.first) && yield(input.last) }
      end
    end
  end
end
