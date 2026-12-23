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
