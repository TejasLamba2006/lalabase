# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# What the AI settings are told about the search, and what a click there does.
RSpec.describe Embeddings::Lifecycle::Review, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation data'

  before { scan_batches_apart }

  let(:review) { described_class::Review.new(organisation_id: org.id, authority:) }
  let(:second) { publish('second') }

  def overview(of = review)
    next_operation
    of.overview(organisation: org.reload)
  end

  def check(chosen = org.ai_package, by: admin, with: review)
    next_operation
    org.reload
    with.check(organisation: org, user: by, package: chosen && AiPackage.find(chosen.id))
  end

  def decide(token, chosen = second, by: admin, with: review)
    next_operation
    org.reload
    with.decide(organisation: org, user: by, package: chosen && AiPackage.find(chosen.id), token:)
  end

  # The choice as it is stored, without what the ordinary way does beside it.
  def choose(package, tier: package && 'fast')
    org.update_columns(ai_package_id: package&.id, ai_package_tier_key: tier)
    org.reload
  end

  def closed(reason) = have_attributes(package_id: nil, reason:)

  def open_through(package) = have_attributes(package_id: package&.id, reason: nil)

  # Every table a click could leave a trace in.
  def traces
    tables = %w[organisations embedding_generations embedding_transitions embedding_vectors content_embeddings embedding_spaces
                solid_queue_jobs ai_usages activities outbox_events]
    db.select_rows("SELECT #{tables.map { |table| "(SELECT md5(string_agg(t::text, ',' ORDER BY t::text)) FROM #{table} t)" }.join(', ')}").sole
  end

  def order_row = db.select_one('SELECT * FROM embedding_transitions WHERE superseded_by_id IS NULL AND state <> \'completed\'')

  describe 'where the search stands' do
    it 'says that nothing was set up yet, and offers nothing to approve' do
      expect(overview).to have_attributes(state: :setup, reason: nil, active: nil, approved: nil, search: closed(:setup), indexing: closed(:setup), later: false)
      expect(overview.proposed.to_h).to eq(provider: 'openai_compatible', model: 'first', dims: 1536, profile: 'v1:native')
      expect(check).to have_attributes(verdict: :setup, token: nil, price: nil, estimate: nil)
    end

    it 'names the model that answers and whether the choice names another one' do
      activate
      expect(overview).to have_attributes(state: :current, reason: nil, active: overview.proposed, approved: nil, search: open_through(package), indexing: open_through(package), gap: false)
      choose(second)
      expect(overview).to have_attributes(state: :changed, active: have_attributes(model: 'first'), proposed: have_attributes(model: 'second'), changes: %i[model])
    end

    it 'keeps what was approved apart from what was chosen after it' do
      activate
      order = approve(kind: 'selection', package_id: second.id)
      # Neither the package that was approved nor the one that answers is a third model.
      [package, second].each do |chosen|
        choose(chosen)
        expect(overview).to have_attributes(state: :approved, reason: nil, later: false, changes: [], active: have_attributes(model: 'first'),
                                            approved: have_attributes(model: 'second'))
      end
      silent = create(:ai_package, :with_tiers, active: true)
      silent.update_columns(embedding_credential_id: nil)
      choose(silent)
      expect(overview).to have_attributes(state: :approved, later: false, proposed: nil)
      choose(publish('third'))
      expect(overview).to have_attributes(state: :approved, later: true, active: have_attributes(model: 'first'),
                                          approved: have_attributes(model: 'second'), proposed: have_attributes(model: 'third'))
      order = start(order)
      expect(overview).to have_attributes(state: :building, reason: nil, search: open_through(package), indexing: open_through(second))
      ready(order)
      expect(overview).to have_attributes(state: :ready, reason: nil, search: open_through(package))
    end

    it 'tells each reason a build was paused for, and an answer that is still open' do
      activate
      order = start(approve(kind: 'selection', package_id: second.id))
      described_class::Commands::REASONS.each do |reason|
        order = step(:pause, order, reason:)
        expect(overview).to have_attributes(state: :paused, reason: :"paused_#{reason}", gap: true)
        order = step(:resume, order)
      end
      authority.price_record = authority.price_record.with(estimated_units: 1, limit_units: 2)
      step(:abort, order, reason: 'operator')
      order = start(approve(kind: 'selection', package_id: second.id))
      order = step(:reserve, order, units: 1)
      step(:pause, order, reason: 'interrupted')
      expect(overview).to have_attributes(state: :paused, reason: :unsettled)
    end

    it 'tells why the search does not answer, and why a choice names no model' do
      activate
      org.update_columns(ai_enabled: false)
      expect(overview).to have_attributes(state: :current, search: closed(:ai_disabled))
      org.update_columns(ai_enabled: true)
      credential.update_columns(enabled: false)
      expect(overview).to have_attributes(state: :unavailable, reason: :access, search: closed(:access), proposed: nil, active: have_attributes(model: 'first'))
    end

    # A way that is open is not enough for an answer: in front of each request it is
    # asked once more whether anything may be sent, and whether it would cost something.
    it 'says that nothing answers while nothing may be sent, although every way is open' do
      activate
      refused = lambda do |reason|
        route = lifecycle.resolve.reader
        expect(route.reason).to be_nil
        next_operation
        expect { lifecycle.embed(route:, input: 'question') }.to raise_error(Embeddings::Lifecycle::Refused, reason)
      end
      authority.allow_delivery = false
      refused.call('transport_disabled')
      expect(overview).to have_attributes(state: :current, search: closed(:delivery), indexing: closed(:delivery), next_step: :operator)
      authority.allow_delivery = true
      { embedding_cost_per_1m_cents: 13, included_in_quota: true }.each do |column, value|
        former = credential[column]
        credential.update_columns(column => value)
        authority.attest(package, credential.access_token, account:)
        refused.call('billable')
        expect(overview).to have_attributes(state: :current, search: closed(:delivery), indexing: closed(:delivery), next_step: :operator)
        credential.update_columns(column => former)
        authority.attest(package, credential.access_token, account:)
      end
      expect(overview).to have_attributes(search: open_through(package), indexing: open_through(package), next_step: :current)

      # A build with a price, while nothing that costs something is sent.
      authority.price_record = authority.price_record.with(estimated_units: 5, limit_units: 9)
      order = start(approve(kind: 'selection', package_id: second.id))
      expect(overview).to have_attributes(state: :building, reason: :delivery, search: open_through(package), indexing: closed(:delivery), next_step: :held)

      # Handing over what is built sends nothing.
      ready(order)
      expect(overview).to have_attributes(state: :ready, reason: nil, indexing: closed(:delivery), next_step: :ready)
      expect(wire.calls).to be_empty
    end

    # Whether there is anything to do follows from every way of the search, not from the choice alone.
    it 'names the next step by what is open, closed or missing' do
      activate
      expect(overview).to have_attributes(state: :current, next_step: :current)
      authority.denied << :writer
      expect(overview).to have_attributes(state: :current, search: open_through(package), indexing: closed(:permission), next_step: :operator)
      authority.denied.replace(%i[reader writer])
      expect(overview).to have_attributes(state: :current, next_step: :operator)
      authority.denied.clear

      order = approve(kind: 'selection', package_id: second.id)
      expect(overview).to have_attributes(state: :approved, gap: false, next_step: :approved)
      order = start(order)
      expect(overview).to have_attributes(state: :building, next_step: :building)
      order = step(:pause, order, reason: 'operator')
      expect(overview).to have_attributes(state: :paused, gap: true, next_step: :paused)
      step(:abort, order, reason: 'operator')
      expect(overview).to have_attributes(state: :current, gap: true, search: open_through(package), indexing: open_through(package), next_step: :gap)
      choose(second)
      expect(overview).to have_attributes(state: :changed, gap: true, indexing: closed(:gap), next_step: :changed)
      org.update_columns(ai_enabled: false)
      expect(overview).to have_attributes(state: :changed, gap: true, next_step: :ai_disabled)
    end

    # A build spends most of its time waiting for an answer. Its reservation closes the ordinary
    # way for that long, which is no fault and nothing a person has to do something about.
    it 'takes a request that is under way for a part of the build, and names what holds it up besides' do
      activate
      order = step(:reserve, start(approve(kind: 'selection', package_id: second.id)), units: 0)
      expect(lifecycle.resolve).to have_attributes(writer: have_attributes(reason: :unsettled), build: have_attributes(reason: :unsettled))
      expect(overview).to have_attributes(state: :building, reason: :in_flight, search: open_through(package), indexing: open_through(second), next_step: :building)
      authority.denied << :writer
      expect(overview).to have_attributes(reason: :in_flight, indexing: closed(:permission))
      authority.denied.replace(%i[build])
      expect(overview).to have_attributes(state: :building, reason: :permission, next_step: :held)
      authority.denied.clear
      org.update_columns(ai_enabled: false)
      expect(overview).to have_attributes(reason: :ai_disabled, indexing: closed(:ai_disabled), next_step: :ai_disabled)
      org.update_columns(ai_enabled: true)

      step(:pause, order, reason: 'interrupted')
      expect(overview).to have_attributes(state: :paused, reason: :unsettled, next_step: :paused)
    end

    it 'uses the permission to hand over a ready index even when no further build is allowed' do
      activate
      finished = ready(start(approve(kind: 'selection', package_id: second.id)))
      authority.denied << :build
      expect(overview).to have_attributes(state: :ready, reason: nil, next_step: :ready)
      authority.denied << :complete
      expect(overview).to have_attributes(state: :ready, reason: :held, next_step: :held)
      authority.denied.delete(:complete)
      expect(complete(finished).state).to eq('completed')
    end

    it 'tells that an approved build is not cleared any more' do
      activate
      approve(kind: 'selection', package_id: second.id)
      authority.price_record = authority.price_record.with(price_basis: SecureRandom.uuid)
      expect(overview).to have_attributes(state: :approved, reason: :held)
    end

    it 'says that it is unclear where it cannot be told, and still answers' do
      allow_any_instance_of(described_class::Resolution).to receive(:decision).and_raise(ActiveRecord::StatementInvalid)
      expect(overview).to have_attributes(state: :unclear, reason: :changed, search: closed(:changed), active: nil)
      expect(check).to have_attributes(state: :unclear, verdict: :refused, reason: :changed, token: nil, changes: [])
      expect(decide(nil).to_h).to eq(state: :unreviewed, reason: nil)
    end

    it 'names refusals of the lifecycle alone, calls every other one unclear and is closed for another organisation' do
      raised = Rails.root.glob('app/services/{embeddings/lifecycle{,/**/*}.rb,lalabase/llm/factory.rb}').flat_map do |file|
        file.read.scan(/Refused(?:,|\.new\()\s*:(\w+)/).flatten
      end
      shown = described_class::Review::REASONS.keys.map(&:to_s)
      expect(shown - raised - %w[different unknown gap local no_activation]).to be_empty

      activate
      step(:pause, start(approve(kind: 'selection', package_id: second.id)), reason: 'operator')
      expect(described_class::Review::REASONS).not_to include(:paused)
      expect(lifecycle.resolve.writer.reason).to eq(:paused)
      expect(overview).to have_attributes(reason: :paused_operator, search: open_through(package), indexing: closed(:unclear))
      expect { review.overview(organisation: create(:organisation)) }.to raise_error(ArgumentError)
    end
  end

  describe 'what a choice would mean' do
    before { activate }

    it 'measures the choice that was asked about, not the one that is stored' do
      texts = [note_text('a' * 400), note_text('b' * 400)]
      wide = publish('second', dims: 768)
      authority.price_record = described_class::Authority::Price.new('micro_eur', 1_200_000, 2_500_000, SecureRandom.uuid)

      checked = check(wide)
      expect(checked).to have_attributes(state: :current, verdict: :approvable, reason: nil, changes: %i[model dims], progress: nil,
                                         missing: 2, price: authority.price_record, today: have_attributes(package_id: package.id, known: true))
      expect(checked.candidate.to_h).to eq(provider: 'openai_compatible', model: 'second', dims: 768, profile: 'v1:native')
      expect(checked.estimate).to have_attributes(records: texts.size, credits: 1, basis: :zero_rate, quota: :not_counted, remaining: nil, short: false,
                                                  incomplete: false)
      expect(org.reload.ai_package_id).to eq(package.id)
    end

    it 'names a change of the length, the request or the recipient under the same model name' do
      expect(check(publish('first', dims: 768))).to have_attributes(verdict: :approvable, changes: %i[dims])
      expect(check(publish('first', binding: SecureRandom.uuid))).to have_attributes(verdict: :approvable, changes: %i[recipient])
      expect(check(publish('first', binding: nil))).to have_attributes(verdict: :refused, reason: :recipient, changes: %i[recipient_unknown], token: nil)
      expect(check).to have_attributes(state: :current, verdict: :unchanged, changes: [], token: nil)
      credential.update!(additional_config: { 'send_dimensions' => true })
      expect(check).to have_attributes(state: :changed, verdict: :approvable, changes: %i[profile], token: be_present)
    end

    it 'flags an unresolved input even when every owner was counted successfully' do
      ProjectLayer4Vision.insert_all!([{ organisation_id: org.id, project_id: project.id, content: '', created_at: Time.current, updated_at: Time.current }])
      expect(check(second).estimate).to have_attributes(records: 0, incomplete: true)
      expect_refusal(:unverified) { ready(start(approve(kind: 'selection', package_id: second.id))) }
    end

    it 'measures against the quota of the access that was asked about' do
      metered = create(:ai_credential, :openai_compatible, :eu_company, region: 'eu', access_token: wire.key('metered'), included_in_quota: true,
                                                                        embedding_cost_per_1m_cents: 2, api_base: 'https://metered.example.com/v1')
      note_text('a' * 4000)
      allow_any_instance_of(Lalabase::Llm::QuotaLedger).to receive_messages(budget: 10, used: 9)
      expect(check(publish('second', access: metered)).estimate).to have_attributes(basis: :credential, quota: :within, remaining: 1, short: true)
      expect(check(second).estimate).to have_attributes(quota: :not_counted, short: false)
    end

    it 'says when the access behind the current search is not the approved one any more' do
      expect(check(second).today).to have_attributes(package_id: package.id, known: true)
      org.update_columns(ai_enabled: false)
      authority.attest(package, credential.access_token, account: SecureRandom.uuid)
      expect(check(second).today).to have_attributes(package_id: package.id, known: false)
      credential.update_columns(enabled: false)
      expect(check(second).today).to have_attributes(package_id: package.id, known: false)
    end

    it 'gives no offer without a binding price, a permission, a tier or a published package' do
      note_text('Words.')
      expect(check(second)).to have_attributes(verdict: :approvable)
      authority.price_record = nil
      expect(check(second)).to have_attributes(verdict: :refused, reason: :price, token: nil, price: nil, estimate: be_present)
      authority.price_record = described_class::Authority::Price.new('credits', 0, 0, SecureRandom.uuid)
      authority.denied << :preview
      expect(check(second)).to have_attributes(verdict: :refused, reason: :permission, token: nil)
      authority.denied.clear
      choose(second, tier: 'gone')
      expect(check(second)).to have_attributes(verdict: :refused, reason: :tier, token: nil)
      choose(second)
      second.update_columns(active: false)
      expect(check(second)).to have_attributes(verdict: :refused, reason: :package, token: nil)
      second.update_columns(active: true)
      org.update_columns(ai_enabled: false)
      expect(check(second)).to have_attributes(verdict: :refused, reason: :ai_disabled, token: nil, estimate: nil)
    end

    it 'shows an order that is open instead of making a second offer' do
      parts = %w[one two].map { |text| note_text(text) }
      order = start(approve(kind: 'selection', package_id: second.id))
      store_vector(parts.first, direction(0), generation_id: order.target_generation_id)
      choose(second)
      expect(check).to have_attributes(state: :building, verdict: :ordered, token: nil, progress: have_attributes(held: 1, expected: 2))
      expect(check(publish('third'))).to have_attributes(verdict: :occupied, token: nil, approved: have_attributes(model: 'second'),
                                                         candidate: have_attributes(model: 'third'))
      # Only what would be built is measured. The progress is the order's on every page.
      expect(check(publish('third')).estimate).to have_attributes(records: 2)
      choose(package)
      expect(check).to have_attributes(verdict: :unchanged, token: nil, estimate: nil, progress: have_attributes(held: 1, expected: 2))
    end

    it 'leaves a package that moves nothing to the ordinary choice, and no other one' do
      same = publish('first')
      expect(check(same)).to have_attributes(verdict: :choosable, changes: [], token: nil, estimate: nil)
      expect(decide(nil, same)).to be_nil

      silent = create(:ai_package, :with_tiers, active: true)
      silent.update_columns(embedding_credential_id: nil)
      expect(check(silent)).to have_attributes(verdict: :choosable, reason: :access, candidate: nil, token: nil)
      expect(decide(nil, silent)).to be_nil
      expect(decide(nil, package)).to be_nil

      expect(check(second)).to have_attributes(verdict: :approvable)
      expect(decide(nil, second).to_h).to eq(state: :unreviewed, reason: nil)
      # The standard index stands on the first package and would be rebuilt.
      activate(kind: 'selection', package_id: second.id)
      expect(check(second)).to have_attributes(verdict: :separate, token: nil, candidate: have_attributes(model: 'second'))
      expect(decide(nil, second).to_h).to eq(state: :unreviewed, reason: nil)
    end

    it 'decides whether the ordinary choice is available from the package as it stood during the check' do
      stale = AiPackage.find(second.id)
      second.update!(embedding_model: 'first')
      next_operation
      result = review.check(organisation: org, user: admin, package: stale)
      expect(result).to have_attributes(candidate: have_attributes(model: 'first'), verdict: :choosable, token: nil)
    end

    it 'refreshes the ordinary choice if a change on the current side turns equal training terms into a downgrade' do
      same = publish('first')
      terms = (package.referenced_credentials | same.referenced_credentials).index_with do |access|
        create(:ai_credential_contract, ai_credential: access, training_usage: 'excluded')
      end
      terms.fetch(package.default_selection_tier.chat_credential).update!(training_usage: 'used')
      terms.fetch(same.default_selection_tier.chat_credential).update!(training_usage: 'used')
      displayed = check(same)
      expect([displayed.source, displayed.destination].map(&:derived_training_usage)).to eq(%w[used used])
      terms.fetch(package.default_selection_tier.chat_credential).update!(training_usage: 'excluded')

      result = Actors::SelectAiPackage.call(organisation: org, params: displayed.choice.params, current_user: admin, review:)
      expect(result).not_to be_success
      expect(org.reload.ai_package_id).to eq(package.id)
      expect(Activity.where(action: AiProtocolActions::PACKAGE_SELECTED)).to be_empty
      refreshed = check(same)
      expect([refreshed.source, refreshed.destination].map(&:derived_training_usage)).to eq(%w[excluded used])
      expect(Actors::SelectAiPackage.call(organisation: org, params: refreshed.choice.params, current_user: admin, review:)).to be_success
    end

    it 'checks the own configuration the way it checks a package' do
      org.update!(embedding_provider: 'openai_compatible', embedding_access_token: wire.key('own'), embedding_api_base: 'https://own.example.com/v1',
                  embedding_model: 'own-model', embedding_dims: 1536)
      authority.attest(nil, wire.key('own'), account: SecureRandom.uuid)
      checked = check(nil)
      expect(checked).to have_attributes(verdict: :approvable, candidate: have_attributes(model: 'own-model'), changes: %i[model recipient])
      expect(decide(checked.token, nil).to_h).to eq(state: :approved, reason: nil)
      choose(nil)
      expect(check(nil)).to have_attributes(state: :approved, verdict: :ordered)
    end

    it 'leaves no trace, sends nothing and queues nothing, however often it is asked' do
      note_text('Words.')
      before = traces
      3.times { [overview, check(second), check(nil), check] }
      expect(traces).to eq(before)
      expect(wire.calls).to be_empty
    end
  end

  describe 'an approval' do
    let!(:activation) { activate }
    let!(:text) { note_text('Words.') }

    it 'approves the very offer that was shown and does nothing else' do
      token = check(second).token
      before = traces
      expect(decide(token).to_h).to eq(state: :approved, reason: nil)
      after = traces
      expect(after.values_at(0, 3, 4, 5, 6, 7, 8, 9)).to eq(before.values_at(0, 3, 4, 5, 6, 7, 8, 9))
      expect(order_row).to include('state' => 'approved', 'attempt' => 0, 'reserved_units' => 0, 'inflight_batch' => nil, 'kind' => 'selection',
                                   'approver_kind' => 'user', 'approved_by_id' => admin.id, 'from_activation_id' => activation.id)
      expect(JSON.parse(order_row.fetch('approval'))).to include('scope' => 'full', 'keep_source' => true, 'package_id' => second.id)
      expect(org.reload).to have_attributes(ai_package_id: package.id, ai_package_tier_key: 'fast')
      expect(wire.calls).to be_empty

      expect(decide(token).to_h).to eq(state: :approved, reason: nil)
      expect(traces).to eq(after)
      expect(counts).to eq([2, 2])
    end

    it 'keeps the price, the address, the account and the key out of what travels' do
      token = check(second).token
      expect(token).to match(/\A[\w-]+\z/)
      plain = Base64.urlsafe_decode64(token[0, token.size / 8 * 4])
      deployment = authority.accounts.fetch(second.id).last
      [token, plain].each do |text|
        [account, deployment.deployment.fetch('endpoint'), wire.key('original'), 'second', 'vectors.example.com', admin.id, second.id].each do |secret|
          expect(text).not_to include(secret)
        end
      end
      expect(review.inspect).not_to include(account)
    end

    it 'accepts it from the person, for the organisation and with the package it was shown for' do
      token = check(second).token
      colleague = create(:user)
      create(:membership, organisation: org, user: colleague, role: membership.role)
      other = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
      elsewhere = described_class::Review.new(organisation_id: other.id, authority: GenerationGrants.new(other))
      refused = { state: :refused, reason: :changed }
      expect(decide(token, by: colleague).to_h).to eq(refused)
      expect(decide(token, publish('second')).to_h).to eq(refused)
      expect(decide(token, nil).to_h).to eq(refused)
      ['', 'x', token.reverse, token.chop, { 'token' => token }, [token], 5].each { |forged| expect(decide(forged).to_h).to eq(refused) }
      next_operation
      expect(elsewhere.decide(organisation: other, user: admin, package: second, token:).to_h).to eq(refused)
      expect(counts).to eq([1, 1])
    end

    it 'refuses what is not the same any more' do
      changes = {
        price: -> { authority.price_record = authority.price_record.with(estimated_units: 0, price_basis: SecureRandom.uuid) },
        role: -> { membership.update_columns(active: false) },
        model: -> { second.update_columns(embedding_model: 'fourth') },
        length: -> { second.update_columns(embedding_dims: 768) },
        choice: -> { choose(publish('third')) },
        opt_in: -> { org.update_columns(ai_enabled: false) },
        package: -> { second.update_columns(active: false) },
        tier: -> { second.tiers.find_by(key: second.default_selection_tier.key).destroy! }
      }
      reasons = changes.to_h do |name, change|
        token = check(second).token
        change.call
        answer = decide(token).reason
        authority.price_record = authority.price_record.with(estimated_units: 0)
        membership.update_columns(active: true)
        second.update_columns(embedding_model: 'second', embedding_dims: 1536, active: true)
        org.update_columns(ai_enabled: true)
        choose(package)
        [name, answer]
      end
      expect(reasons).to eq(price: :changed, role: :permission, model: :changed, length: :changed, choice: :changed, opt_in: :ai_disabled,
                            package: :package, tier: :changed)
      expect(counts).to eq([1, 1])
    end

    it 'does not approve the same offer twice, also not after it was cancelled or carried out' do
      token = check(second).token
      decide(token)
      order = lifecycle.resolve.order
      step(:abort, order, reason: 'operator')
      expect(decide(token).to_h).to eq(state: :refused, reason: :changed)

      token = check(second).token
      decide(token)
      next_operation
      order = start(lifecycle.resolve.order)
      store_vector(text, direction(0), generation_id: order.target_generation_id)
      complete(ready(order))
      expect(decide(token).to_h).to eq(state: :refused, reason: :changed)
      expect(counts.last).to eq(3)
    end

    it 'does not confirm an unused offer against a replacement order after a cancellation' do
      unused = check(second).token
      decide(check(second).token)
      step(:abort, lifecycle.resolve.order, reason: 'operator')
      current = check(second).token
      expect(decide(current).state).to eq(:approved)

      expect(decide(unused).to_h).to eq(state: :refused, reason: :changed)
      expect(decide(current).state).to eq(:approved)
      expect(counts).to eq([3, 3])
    end

    it 'takes two looks at the same choice for one order' do
      first_look, second_look = Array.new(2) { check(second).token }
      expect(decide(first_look).state).to eq(:approved)
      expect(decide(second_look).state).to eq(:approved)
      expect(counts).to eq([2, 2])
    end

    it 'does not present a different package with the same model and access as the confirmed order' do
      sibling = publish('second')
      second.referenced_credentials.each { |access| create(:ai_credential_contract, ai_credential: access, training_usage: 'excluded') }
      create(:ai_credential_contract, ai_credential: sibling.default_selection_tier.chat_credential, training_usage: 'used')
      original = check(second)
      other = check(sibling)
      expect(original.candidate).to eq(other.candidate)
      expect(original.destination.derived_training_usage).not_to eq(other.destination.derived_training_usage)

      expect(decide(original.token).state).to eq(:approved)
      expect(decide(other.token, sibling).to_h).to eq(state: :refused, reason: :changed)
      expect(check(sibling).verdict).to eq(:occupied)
      expect(check(second).verdict).to eq(:ordered)
      expect(JSON.parse(order_row.fetch('approval'))).to include('package_id' => second.id)
      expect(counts).to eq([2, 2])
    end
  end
end
