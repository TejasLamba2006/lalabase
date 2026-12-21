# frozen_string_literal: true

require 'rails_helper'

# What: `idempotent` may be declared more than once in a controller, with
#   another around_action between two declarations (Api::V1::ConversationsController:
#   `idempotent :read`, the lock of a start, `idempotent :create`).
# Why: Rails keeps one callback per method name, and a second declaration
#   replaces the first with its own `only`. Until API 1.30.1 that took the key
#   handling away from `conversations.read` while `idempotent_actions` still named
#   it. The request specs of the conversations hold that one controller; this
#   holds the promise of the concern, whatever a controller declares today.
RSpec.describe Api::V1::Idempotent, :ci_guard, type: :controller do
  controller(Api::V1::BaseController) do
    # The actions authorize nothing; the tripwire is covered by the request specs
    # of the concrete controllers (as in token_authenticatable_spec.rb).
    skip_after_action :verify_authorized

    idempotent :first
    around_action :between, only: :second
    idempotent :second

    def self.log = (@log ||= [])

    def first = run_action(:first)

    def second = run_action(:second)

    def third = run_action(:third)

    private

    def run_action(name)
      self.class.log << name
      render json: { action: name, run: self.class.log.count(name) }, status: :created
    end

    def between
      self.class.log << :between_in
      yield
      self.class.log << :between_out
    end
  end

  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let(:pat) do
    build(:personal_access_token, user: user, organisations: [organisation], read_only: false).tap do |pat|
      pat.token_hash = nil
      pat.token_prefix = nil
      pat.generate_token!
    end
  end
  let(:log) { controller.class.log }

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation),
                          active: true)
    end
    routes.draw do
      post '/first' => 'api/v1/base#first'
      post '/second' => 'api/v1/base#second'
      post '/third' => 'api/v1/base#third'
    end
    request.headers['Authorization'] = "Bearer #{pat.token}"
    # The anonymous class lives as long as the group: every example starts with
    # an empty log.
    log.clear
  end

  def send_with_key(action, key, params = {})
    request.headers['Idempotency-Key'] = key
    post action, params: params
    [response.status, response.parsed_body]
  end

  it 'names every action it was given, across the declarations' do
    expect(controller.class.idempotent_actions).to eq(%i[first second])
  end

  it 'keeps the list of each controller its own' do
    expect(Api::V1::BaseController.idempotent_actions).to eq([])
    expect(Api::V1::TimeSessionsController.idempotent_actions).to eq([:create])
  end

  # The first declaration is the one the second replaced.
  it 'replays the action of the first declaration instead of running it again' do
    first_answer = send_with_key(:first, 'first-key')
    expect(send_with_key(:first, 'first-key')).to eq(first_answer)
    expect(log.count(:first)).to eq(1)
  end

  it 'refuses the key of the first declaration with other parameters, running nothing' do
    send_with_key(:first, 'first-mismatch', note: 'a')
    status, body = send_with_key(:first, 'first-mismatch', note: 'b')

    expect(status).to eq(422)
    expect(body).to include('error' => described_class::MISMATCH)
    expect(log.count(:first)).to eq(1)
  end

  it 'replays the action of the last declaration' do
    first_answer = send_with_key(:second, 'second-key')
    expect(send_with_key(:second, 'second-key')).to eq(first_answer)
    expect(log.count(:second)).to eq(1)
  end

  # The callback stands where the last declaration put it: behind the
  # around_action declared before it, which therefore wraps the replay too (the
  # lock of a start wraps the lookup of its key).
  it 'runs the replay inside an around_action declared before the last declaration' do
    send_with_key(:second, 'wrapped-key')
    log.clear
    send_with_key(:second, 'wrapped-key')

    expect(log).to eq(%i[between_in between_out])
  end

  # The counterpart: an action nobody declared runs every time, key or not.
  it 'leaves an action it was not given alone' do
    send_with_key(:third, 'third-key')
    send_with_key(:third, 'third-key')

    expect(log.count(:third)).to eq(2)
  end
end
