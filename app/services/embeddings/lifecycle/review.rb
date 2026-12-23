# frozen_string_literal: true

# The review of the AI settings over the generations of one organisation.
# Entry point: overview, check, decide
module Embeddings
  class Lifecycle
    # Built by trusted code for one organisation, together with the authority
    # that vouches for its access, and handed to the settings by that code. Pages
    # get plain values: names of models and providers, numbers and words of the
    # lists below. Nothing of an address, an account, a key or a purchase price.
    class Review
      Stamp = Data.define(:provider, :model, :dims, :profile)
      # For which model and through whose access a text goes, nil for the own
      # one, or why none does.
      Way = Data.define(:stamp, :package_id, :reason)
      # changes: how the choice differs from the active model, while nothing is approved.
      # later: the choice names a third model beside the approval, which stays as it is.
      Overview = Data.define(:state, :reason, :active, :proposed, :approved, :changes, :search, :indexing, :gap, :later, :next_step)
      # today: the access the current search was approved for, and whether that
      # one is still the recipient it was then.
      Today = Data.define(:package_id, :known)
      # source_kept: whether an open order lets the active model answer during its build.
      Check = Data.define(:overview, :verdict, :reason, :candidate, :changes, :today, :estimate, :progress, :missing, :source_kept, :price, :token) do
        delegate :state, :active, :approved, :search, :indexing, :gap, :next_step, to: :overview
      end
      Estimate = Data.define(:records, :credits, :basis, :quota, :remaining, :short, :incomplete)
      Outcome = Data.define(:state, :reason)

      # What a person is told, and the refusals of the lifecycle it stands for.
      # Whatever has no line here is said to be unclear, never left out.
      REASONS = {
        ai_disabled: %i[ai_disabled], quota: %i[quota], budget: %i[budget], price: %i[unpriced price_changed],
        access: %i[invalid_access invalid_endpoint invalid_recipient], package: %i[unavailable_package], tier: %i[invalid_tier],
        model: %i[invalid_model invalid_profile], recipient: %i[different unknown], permission: %i[unauthorized],
        changed: %i[stale consumed invalid_offer conflict], setup: %i[local no_activation], unsettled: %i[unsettled],
        withdrawn: %i[source_withdrawn], gap: %i[gap], delivery: %i[transport_disabled billable unsupported_adapter]
      }.flat_map { |word, refusals| refusals.map { |refusal| [refusal, word] } }.to_h.freeze
      # Why an order was paused, in the words it was paused with.
      PAUSED = Commands::REASONS.index_with { |reason| :"paused_#{reason}" }.freeze
      # The routes of a build that is not held up by anything.
      OPEN = [nil, :not_started, :activation_only].freeze
      PURPOSE = 'embedding-model-review'

      def initialize(organisation_id:, authority:)
        @organisation_id = organisation_id
        @lifecycle = Lifecycle.new(organisation_id:, authority:)
      end

      # A page that cannot be told where the search stands says so and opens.
      def overview(organisation:)
        own!(organisation)
        summary(@lifecycle.resolve(outlook: true))
      rescue Refused => e
        unread(e)
      end

      # A tier belongs to the choice: the one in force for the package the
      # organisation has, else the one a card would choose.
      def check(organisation:, user:, package:)
        own!(organisation)
        report = @lifecycle.appraise(actor: user, package_id: package&.id, tier_key: tier_key(organisation, package))
        Check.new(overview: summary(report.decision), verdict: verdict(organisation, package, report),
                  reason: report.refusal && word(report.refusal), candidate: stamp(report.candidate), changes: changes(report.decision.active, report.candidate),
                  today: report.today && Today.new(**report.today), estimate: estimate(report), progress: report.progress,
                  missing: report.missing, source_kept: report.source_kept, price: report.offer&.price, token: report.offer && seal(report.offer, user))
      rescue Refused => e
        Check.new(overview: unread(e), verdict: :refused, reason: word(e.reason), changes: [],
                  **%i[candidate today estimate progress missing source_kept price token].index_with(nil))
      end

      # nil hands the choice on to the ordinary way. Only two choices take it:
      # another tier of the same package, which never touches the search, and a
      # package that leaves the search where it is. Everything else needs the
      # offer that was shown.
      def decide(organisation:, user:, package:, token:)
        own!(organisation)
        return approve(organisation, user, package, token) unless token.nil?
        return if chosen?(organisation, package) || (!@lifecycle.moves?(package_id: package&.id) && at_rest?(organisation, package))

        Outcome.new(state: :unreviewed, reason: nil)
      rescue Refused => e
        Outcome.new(state: :refused, reason: word(e.reason))
      end

      private

      def own!(organisation)
        raise ArgumentError, 'This review was built for another organisation' unless organisation.id == @organisation_id
      end

      def approve(organisation, user, package, token)
        offer = unseal(token, user)
        raise Refused, :invalid_offer unless offer
        raise Refused, :stale unless [offer.subject.package_id, offer.tier_key] == [package&.id, tier_key(organisation, package)]

        receipt = @lifecycle.approve(offer:, actor: user)
        Outcome.new(state: receipt == :unchanged ? :unchanged : :approved, reason: nil)
      end

      # An assigned row that is no curated package stands for the own configuration.
      def chosen?(organisation, package)
        package&.id == (organisation.ai_package_id if organisation.ai_package&.curated?)
      end

      # Choosing a package starts the jobs of the standard index when that one
      # moves. Beside generations nothing may start them.
      def at_rest?(organisation, package)
        !Lalabase::Llm::Factory.embedding_switch?(organisation, package:)
      end

      def tier_key(organisation, package)
        return unless package

        chosen?(organisation, package) ? organisation.ai_package_tier_key : package.default_selection_tier&.key
      end

      def summary(decision)
        state = state(decision)
        search, indexing = decision.outlook.values_at(:reader, :writer).map { |route| way(route) }
        reason = held_up(state, decision)
        third = decision.proposal unless [decision.active, decision.approved].include?(decision.proposal)
        Overview.new(state:, reason:, active: stamp(decision.active), proposed: stamp(decision.proposal),
                     approved: stamp(decision.approved), changes: decision.order ? [] : changes(decision.active, decision.proposal),
                     search:, indexing:, gap: decision.gap, later: decision.order.present? && third.present?,
                     next_step: next_step(state, reason, closed: search.reason || indexing.reason, gap: decision.gap))
      end

      # Where the search stands and whether it answers are two things: a model
      # that is the chosen one can still be closed to the search or to new
      # contents, or lack some since a cancelled build, and an order can be held up.
      def next_step(state, reason, closed:, gap:)
        return :ai_disabled if closed == :ai_disabled
        return :held if reason && reason != :in_flight && %i[approved building ready].include?(state)
        return state unless state == :current && (closed || gap)
        return :gap if gap

        closed == :quota ? :quota : :operator
      end

      def way(route)
        Way.new(stamp: stamp(route.target), package_id: route.package_id, reason: route.reason && word(route.reason))
      end

      def unread(refusal)
        reason = word(refusal.reason)
        closed = Way.new(stamp: nil, package_id: nil, reason:)
        Overview.new(state: :unclear, reason:, active: nil, proposed: nil, approved: nil, changes: [], search: closed, indexing: closed,
                     gap: false, later: false, next_step: :unclear)
      end

      def state(decision)
        return decision.order.state.to_sym if decision.order
        return :setup unless decision.activation_id
        return :unavailable unless decision.proposal

        decision.action == :none ? :current : :changed
      end

      # What keeps the next step from happening, as far as it is known here.
      def held_up(state, decision)
        case state
        when :unavailable then word(decision.proposal_error)
        when :paused then decision.order.inflight_batch ? :unsettled : PAUSED.fetch(decision.order.reason, :unclear)
        when :approved, :building, :ready
          # Only a build sends something. Nothing leaves when it is started or handed over.
          build = state == :building ? decision.outlook.fetch(:build) : decision.build
          return word(build.reason) unless OPEN.include?(build.reason)
          return :in_flight if decision.order.inflight_batch

          :held if decision.action == :blocked
        end
      end

      def verdict(organisation, package, report)
        decision = report.decision
        chosen = chosen?(organisation, package)
        return :choosable if !chosen && !report.moves && at_rest?(organisation, package)
        return :unavailable unless report.candidate
        return chosen ? :unchanged : :separate if report.candidate == decision.active
        return report.candidate == decision.approved ? :ordered : :occupied if decision.order
        return :setup unless decision.activation_id

        report.offer ? :approvable : :refused
      end

      # What differs for the person who decides. The same name can stand for
      # another length, another form of the request or another recipient.
      def changes(active, candidate)
        return [] unless active && candidate

        named = { model: %i[provider model], dims: %i[dims], profile: %i[profile] }
        differing = named.select { |_, parts| parts.any? { |part| active.public_send(part) != candidate.public_send(part) } }.keys
        differing + { same: [], different: %i[recipient], unknown: %i[recipient_unknown] }.fetch(active.compare(candidate))
      end

      def estimate(report)
        return unless (counted = report.estimate)

        pricing, quota = counted.values_at(:pricing, :quota)
        remaining = [quota[:budget] - quota[:used], 0].max if quota[:budget]
        planned = (pricing[:quota_credits] * SwitchEstimate::SAFETY_MARGIN).ceil if pricing[:quota_credits]
        Estimate.new(records: counted.dig(:total, :records), credits: pricing[:credits], basis: pricing[:basis], quota: quota[:state],
                     remaining:, short: remaining && planned ? planned > remaining : false, incomplete: report.unresolved)
      end

      def stamp(target)
        target && Stamp.new(**target.to_h.slice(*Stamp.members))
      end

      def word(reason)
        REASONS.fetch(reason, :unclear)
      end

      # The offer goes to the browser and comes back as it was shown. Its own
      # seal keeps it from being changed. It can still be read, and it names an
      # account and a digest of the address: it travels encrypted, for this
      # person in this organisation.
      def seal(offer, user)
        vault.encrypt_and_sign(offer.to_json, purpose: purpose(user))
      end

      def unseal(token, user)
        plain = vault.decrypt_and_verify(token, purpose: purpose(user)) if token.is_a?(String)
        plain && Offer.from_json(plain)
      rescue ActiveSupport::MessageEncryptor::InvalidMessage
        nil
      end

      def purpose(user)
        [PURPOSE, @organisation_id, user.id].join('/')
      end

      def vault
        key = Rails.application.key_generator.generate_key(PURPOSE, ActiveSupport::MessageEncryptor.key_len)
        ActiveSupport::MessageEncryptor.new(key, serializer: JSON, url_safe: true)
      end
    end
  end
end
