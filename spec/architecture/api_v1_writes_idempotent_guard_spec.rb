# frozen_string_literal: true

require 'rails_helper'

# What: every write route of /api/v1 honours the Idempotency-Key header
#   (`idempotent :action` in its controller, Api::V1::Idempotent).
# Why: /api/v1/me promises the `idempotency` capability for every write. A new
#   POST or PATCH that forgets `idempotent` would ignore the header silently, and
#   a client that trusts the promise would write twice on a retry. A promise a
#   new endpoint has to remember is not kept, so this guard keeps it.
#
# It reads the callback chain Rails runs, not `idempotent_actions`: that list
# is only what was declared. Until API 1.30.1 a second declaration in
# Api::V1::ConversationsController replaced the callback of the first with its
# own `only`, the list still named both actions, and this guard stayed green
# while `conversations.read` ignored its key.
RSpec.describe 'API V1 writes are idempotent', :ci_guard do
  # [controller, action, "VERB path"] of every /api/v1 route, the writes or the reads.
  def api_v1_routes(writes:)
    Rails.application.routes.routes.filter_map do |route|
      controller = route.defaults[:controller].to_s
      next unless controller.start_with?('api/v1/')
      next if route.verb.blank?
      next if %w[GET HEAD].include?(route.verb) == writes

      [controller, route.defaults[:action].to_s, "#{route.verb} #{route.path.spec}"]
    end
  end

  let(:write_routes) { api_v1_routes(writes: true) }
  let(:read_routes) { api_v1_routes(writes: false) }

  # Whether the around_action of Api::V1::Idempotent runs for `action`: its
  # conditions (the `only` of the declaration) asked of a controller that
  # serves that action, as Rails asks them before the action.
  def key_handled?(controller_class, action)
    controller = controller_class.new
    controller.action_name = action
    controller_class._process_action_callbacks.any? do |callback|
      callback.kind == :around && callback.filter == :with_idempotency_key &&
        callback.send(:conditions_lambdas).all? { |condition| condition.call(controller, nil) }
    end
  end

  it 'finds the write routes it is meant to cover' do
    expect(write_routes.map(&:first).uniq).to include('api/v1/tickets', 'api/v1/posts', 'api/v1/notifications')
  end

  it 'runs the key handling for every write action' do
    missing = write_routes.reject do |controller, action, _|
      key_handled?("#{controller.camelize}Controller".constantize, action)
    end
    expect(missing.map(&:last)).to be_empty
  end

  # The counterpart, so the question above is not answered yes for anything: a
  # read parses no body for a key and stores no answer.
  it 'runs the key handling for no read action' do
    expect(read_routes.map(&:first).uniq).to include('api/v1/conversations', 'api/v1/tickets')
    handled = read_routes.select do |controller, action, _|
      key_handled?("#{controller.camelize}Controller".constantize, action)
    end
    expect(handled.map(&:last)).to be_empty
  end
end
