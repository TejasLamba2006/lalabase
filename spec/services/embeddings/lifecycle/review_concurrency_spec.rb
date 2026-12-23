# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

# What: two confirmations of a change of the search model at the same moment.
# Type: Service spec on two connections, with real commits.
# Contract: whoever comes second waits for the organisation and then gets the
#   order that stands: the same one for the same target, a refusal for another.
RSpec.describe Embeddings::Lifecycle::Review, :chat_wire, :ci_guard, :real_transactions do
  let(:described_class) { Embeddings::Lifecycle }
  let(:review) { Embeddings::Lifecycle::Review.new(organisation_id: org.id, authority:) }
  let(:second) { publish('second') }

  include_context 'generation lifecycle'

  before { activate }

  def shown(package, user: admin)
    next_operation
    review.check(organisation: org, user:, package:).token
  end

  # A request reads its rows itself: neither run may share an object with the other.
  def confirmation(package, token, user: admin)
    lambda do
      organisation = Organisation.find(org.id)
      Embeddings::Lifecycle::Review.new(organisation_id: org.id, authority:)
                                   .decide(organisation:, user: User.find(user.id), package: AiPackage.find(package.id), token:)
    end
  end

  # The first run stands inside its transaction, the second one waits for the row.
  def at_once(first, second)
    held = Queue.new
    release = Queue.new
    hold(authority, :authorize!, :first, held, release)
    leader, leader_pid = in_thread(:first, tenant: org, &first)
    Timeout.timeout(10) { held.pop }
    contender, contender_pid = in_thread(:second, tenant: org, &second)
    expect(waiting_statement(contender_pid)).to start_with('SELECT "organisations".')
    release << true
    values_of(leader, contender).map(&:to_h)
  ensure
    stop([leader, contender], [leader_pid, contender_pid], release)
  end

  it 'rechecks the retention period of the whole package inside the approval transaction' do
    terms = second.referenced_credentials.map do |access|
      create(:ai_credential_contract, ai_credential: access, retention_policy: 'limited', retention_days: 7)
    end
    token = shown(second)
    held = Queue.new
    release = Queue.new
    hold(authority, :authorize!, :approval, held, release)
    approving, pid = in_thread(:approval, tenant: org, &confirmation(second, token))
    Timeout.timeout(10) { held.pop }
    terms.find { |term| term.ai_credential_id != second.embedding_credential_id }.update!(retention_days: 90)
    release << true

    expect(values_of(approving).sole.to_h).to eq(state: :refused, reason: :changed)
    expect(counts).to eq([1, 1])
  ensure
    stop([approving], [pid], release)
  end

  it 'never confirms a standard comparison assembled from two different states of the catalogue' do
    terms = (package.referenced_credentials | second.referenced_credentials).index_with do |access|
      create(:ai_credential_contract, ai_credential: access, retention_policy: 'limited', retention_days: 7)
    end
    source = terms.fetch(package.default_selection_tier.chat_credential)
    destination = terms.fetch(second.default_selection_tier.chat_credential)
    params = Actors::SelectAiPackage.selection_params(org.reload, package: AiPackage.with_customer_claims.find(second.id))
    actor = Actors::SelectAiPackage.new(organisation: Organisation.find(org.id), current_user: admin, params:)
    source.update!(retention_days: 90)
    held = Queue.new
    release = Queue.new
    hold(actor, :resolve_tier_key, :selection, held, release)
    selecting, pid = in_thread(:selection, tenant: org) { actor.call }
    Timeout.timeout(10) { held.pop }
    # At every instant since the click one of the packages said 90 days.
    AiCredentialContract.transaction do
      source.update!(retention_days: 7)
      destination.update!(retention_days: 90)
    end
    release << true

    expect(values_of(selecting).sole.code).to eq(:stale_selection)
    expect(org.reload.ai_package_id).to eq(package.id)
  ensure
    stop([selecting], [pid], release)
  end

  it 'rechecks the retention comparison with the active package while approving a different selection' do
    org.update!(ai_package: second, ai_package_tier_key: 'fast')
    terms = (package.referenced_credentials | second.referenced_credentials).index_with do |access|
      create(:ai_credential_contract, ai_credential: access, retention_policy: 'limited', retention_days: 7)
    end
    source = terms.fetch(package.default_selection_tier.chat_credential)
    source.update!(retention_days: 90)
    terms.fetch(second.default_selection_tier.chat_credential).update!(retention_days: 90)
    token = shown(second)
    held = Queue.new
    release = Queue.new
    hold(authority, :authorize!, :approval, held, release)
    approving, pid = in_thread(:approval, tenant: org, &confirmation(second, token))
    Timeout.timeout(10) { held.pop }
    source.update!(retention_days: 7)
    release << true

    expect(values_of(approving).sole.to_h).to eq(state: :refused, reason: :changed)
    expect(counts).to eq([1, 1])
    refreshed = review.check(organisation: org, user: admin, package: second)
    expect([refreshed.source, refreshed.destination].map(&:derived_retention)).to eq([['limited', 7], ['limited', 90]])
    expect(confirmation(second, refreshed.token).call.state).to eq(:approved)
  ensure
    stop([approving], [pid], release)
  end

  it 'rejects a stale tier when the selected package changes tier while confirmation waits for the organisation' do
    org.update!(ai_package: second, ai_package_tier_key: 'fast')
    token = shown(second)
    approving = pid = nil
    org.with_lock do
      approving, pid = in_thread(:approval, tenant: org, &confirmation(second, token))
      expect(waiting_statement(pid)).to start_with('SELECT "organisations".')
      org.update!(ai_package_tier_key: 'thorough')
    end
    expect(values_of(approving).sole.to_h).to eq(state: :refused, reason: :changed)
    expect(counts).to eq([1, 1])
  ensure
    stop([approving], [pid], nil)
  end

  it 'makes one order of two clicks on the same button' do
    token = shown(second)
    expect(at_once(confirmation(second, token), confirmation(second, token))).to eq([{ state: :approved, reason: nil }] * 2)
    expect(counts).to eq([2, 2])
    expect(lifecycle.resolve.order).to have_attributes(state: 'approved', attempt: 0, reserved_units: 0)
  end

  it 'makes one order of two people who confirm the same change, and shows it to the second one' do
    other = create(:user)
    create(:membership, organisation: org, user: other, role: membership.role)
    tokens = [shown(second), shown(second, user: other)]
    expect(at_once(confirmation(second, tokens.first), confirmation(second, tokens.last, user: other)))
      .to eq([{ state: :approved, reason: nil }, { state: :refused, reason: :changed }])
    expect(counts).to eq([2, 2])
    next_operation
    expect(review.check(organisation: org.reload, user: other, package: second).verdict).to eq(:ordered)
  end

  it 'keeps what was confirmed first when two different changes meet' do
    third = publish('third')
    tokens = [shown(second), shown(third)]
    expect(at_once(confirmation(second, tokens.first), confirmation(third, tokens.last)))
      .to eq([{ state: :approved, reason: nil }, { state: :refused, reason: :changed }])
    expect(lifecycle.resolve.approved.model).to eq('second')
    expect(counts).to eq([2, 2])
  end
end
