# frozen_string_literal: true

# What: the check of a change of the search model on the access page of the AI
#   settings: the notice, the page that checks one choice, and its confirmation.
# Type: Request spec, with real commits and every request to a provider caught.
# Contract: without a review that trusted code hands in, the pages and both
#   writes stay what they were. With one, a click approves the very offer that
#   was shown and nothing else, and no choice reaches the jobs of the standard index.

require 'rails_helper'
require_relative '../../services/embeddings/lifecycle/data_support'
require_relative '../../services/embeddings/lifecycle/native_support'

RSpec.describe 'Checking the search model in the AI settings', :aggregate_failures, :chat_wire, :ci_guard, :real_transactions, type: :request do
  include ActiveJob::TestHelper
  include_context 'generation data'

  around { |example| with_test_queue_adapter { example.run } }

  let(:review) { described_class::Review.new(organisation_id: org.id, authority:) }
  let(:second) { publish('second') }
  let(:page) { Capybara.string(response.body) }

  before do
    scan_batches_apart
    ActsAsTenant.current_tenant = org
    sign_in admin
  end

  # What trusted code does once it has approvals of its own to bring.
  def hand_in(reviewer = review)
    allow_any_instance_of(Organisations::AiSettingsController).to receive(:embedding_review).and_return(reviewer)
  end

  def open_settings(**)
    next_operation
    get organisation_ai_settings_path(org, provider_scope: 'any', processing_scope: 'any', **)
    expect(response).to have_http_status(:ok)
    Capybara.string(response.body)
  end

  def open_check(package, **)
    next_operation
    get confirm_package_organisation_ai_settings_path(org, ai_package_id: package&.id.to_s, **)
    Capybara.string(response.body)
  end

  def confirm(package, **)
    next_operation
    post select_package_organisation_ai_settings_path(org), params: { ai_package_id: package&.id.to_s, ** }
  end

  def offer_on(shown) = shown.find('input[name="offer_token"]', visible: :all).value

  # Each recipient of the access page with what it gets.
  def recipients(shown) = shown.all('ul.list-disc li').map { |line| line.text(normalize_ws: true) }

  # The row a rebuild of the standard index leaves behind: the same model in the
  # same length, through another access.
  def hold_elsewhere(model, access = nil)
    access ||= create(:ai_credential, :openai_compatible, :eu_company, :not_metered, region: 'eu', access_token: wire.key('earlier'),
                                                                                     embedding_cost_per_1m_cents: 0, api_base: 'https://earlier.example.com/v1')
    EmbeddingSpace.create!(organisation: org, embedding_provider: access.provider, embedding_model: model, embedding_dims: 1536, ai_credential_id: access.id)
  end

  def text(key, **) = I18n.t("views.organisations.ai_overview.model_change.#{key}", **)

  def choose(package, tier: package && 'fast')
    org.update_columns(ai_package_id: package&.id, ai_package_tier_key: tier)
  end

  def traces
    tables = %w[organisations embedding_generations embedding_transitions embedding_vectors content_embeddings embedding_spaces
                solid_queue_jobs ai_usages activities outbox_events notifications]
    db.select_rows("SELECT #{tables.map { |table| "(SELECT md5(string_agg(t::text, ',' ORDER BY t::text)) FROM #{table} t)" }.join(', ')}").sole
  end

  def statements_about_generations(&)
    seen = []
    watch = ->(*, payload) { seen << payload[:sql] if payload[:sql].match?(/embedding_(?:generations|transitions|vectors)/) }
    ActiveSupport::Notifications.subscribed(watch, 'sql.active_record', &)
    seen
  end

  describe 'without a review' do
    it 'shows and does what it did, whatever stands in the tables of the generations' do
      other = publish('second')
      ways = [-> { open_settings }, -> { open_check(other) }, -> { open_settings(package_mode: 'custom') }]
      pages = lambda do
        ways.map do |way|
          shown = way.call
          expect(response.body).not_to match(/data-model-(?:change|check)|offer_token|turbo-cache-control/)
          shown.find('main').text(normalize_ws: true)
        end
      end
      empty = pages.call
      activate
      approve(kind: 'selection', package_id: other.id)
      expect(statements_about_generations { expect(pages.call).to eq(empty) }).to be_empty
    end

    it 'takes no offer for a choice: the package is chosen and its rebuild starts as before' do
      activate
      token = review.check(organisation: org, user: admin, package: second).token
      history = counts
      confirm(second, ai_package_tier_key: 'fast', offer_token: token)
      expect(flash[:alert]).to eq(I18n.t('activerecord.errors.models.organisation.attributes.ai_package.stale_selection'))
      expect(org.reload.ai_package_id).to eq(package.id)

      confirm(second, offer_token: token, **Actors::SelectAiPackage.selection_params(org, package: second).except(:ai_package_id))
      expect(org.reload.ai_package_id).to eq(second.id)
      expect(enqueued_jobs.pluck(:job)).to include(Embeddings::ReindexOrganisationJob)
      expect(counts).to eq(history)
    end
  end

  describe 'with a review' do
    before { hand_in }

    %i[de en].each do |language|
      context "when reading #{language}" do
        around { |example| I18n.with_locale(language) { example.run } }

        before { admin.update!(language_preference: language.to_s) }

        it 'names what answers, what was confirmed and what is chosen, with the next step' do
          activate
          shown = open_settings
          expect(shown).to have_css('[data-model-change="current"]', text: text('states.current.title'))
          expect(shown).to have_no_link(text('check_link'))

          choose(second)
          shown = open_settings.find('[data-model-change="changed"]')
          expect(shown).to have_text(text('states.changed.body')).and have_css('[data-model-role="active"]', text: /first .*1536/)
          expect(shown).to have_css('[data-model-role="proposed"]', text: /second .*1536/).and have_link(text('check_link'))

          order = approve(kind: 'selection', package_id: second.id)
          choose(publish('third'))
          shown = open_settings.find('[data-model-change="approved"]')
          expect(shown.all('[data-model-role]').pluck('data-model-role')).to eq(%w[active approved proposed])
          expect(shown).to have_css('[data-model-role="approved"]', text: 'second').and have_css('[data-model-role="proposed"]', text: 'third')
          expect(shown).to have_text(text('later')).and have_text(text('next_step', step: text('next_steps.approved')))

          order = start(order)
          expect(open_settings).to have_css('[data-model-change="building"]', text: text('states.building.body'))
          order = step(:pause, order, reason: 'provider')
          shown = open_settings.find('[data-model-change="paused"]')
          expect(shown).to have_text(text('reasons.paused_provider')).and have_text(text('gap'))
          ready(step(:resume, order))
          expect(open_settings).to have_css('[data-model-change="ready"]', text: text('states.ready.title'))
        end

        it 'checks the very choice, with scope, estimate, quota, price and limit apart from each other' do
          activate
          note_text('a' * 8000)
          authority.price_record = described_class::Authority::Price.new('micro_eur', 0, 0, SecureRandom.uuid)
          nothing = language == :de ? '0,00 €' : '€0.00'
          expect(open_check(second).all('[data-model-price="micro_eur"] dd').map(&:text)[1, 2]).to eq([nothing, nothing])
          authority.price_record = authority.price_record.with(estimated_units: 1_250_000, limit_units: 2_000_500)
          shown = open_check(second)

          expect(shown.find('[data-model-side="today"]')).to have_text('first').and have_text('vectors.example.com')
          expect(shown.find('[data-model-side="candidate"]')).to have_text('second').and have_text('vectors.example.com')
          expect(shown.all('[data-model-difference]').pluck('data-model-difference')).to eq(%w[model])
          expect(shown).to have_text(text('check.records', count: 1, number: 1)).and have_text(text('check.credits', count: 2, number: 2))
          expect(shown).to have_css('[data-model-quota="not_counted"]', text: text('check.quota.not_counted'))
          amounts = language == :de ? ['1,25 €', '2,0005 €'] : ['€1.25', '€2.0005']
          expect(shown.find('[data-model-price="micro_eur"]')).to have_text(amounts.first).and have_text(amounts.last)
          expect(shown).to have_text(text('check.search_kept')).and have_text(text('check.search_during'))
          expect(shown.find('[data-model-check="approvable"]')).to have_text(text('check.verdicts.approvable')).and have_button(text('check.confirm_button'))

          confirm(second, offer_token: offer_on(shown), package_mode: 'packages')
          expect(response).to redirect_to(organisation_ai_settings_path(org, package_mode: 'packages'))
          expect(flash[:notice]).to eq(text('outcomes.approved'))
          expect(open_check(second)).to have_css('[data-model-check="ordered"]', text: text('check.verdicts.ordered')).and have_no_button(text('check.confirm_button'))
        end

        it 'is closed to a member, to a former one and to everybody else' do
          activate
          member = create(:user, language_preference: language.to_s)
          row = create(:membership, organisation: org, user: member)
          stranger = create(:user, language_preference: language.to_s)
          token = review.check(organisation: org, user: admin, package: second).token
          [member, member, stranger].each_with_index do |person, position|
            row.update_columns(active: false) if position == 1
            sign_in person
            open_check(second)
            expect(response).not_to have_http_status(:ok)
            confirm(second, offer_token: token)
            expect(response).not_to have_http_status(:ok)
            expect(response.body).not_to include('second', token)
          end
          expect(counts).to eq([1, 1])
        end
      end
    end

    it 'has the check at the package in force and at the own configuration, not only at another card' do
      activate
      credential.update!(additional_config: { 'send_dimensions' => true })
      settings = open_settings
      target = confirm_package_organisation_ai_settings_path(org, ai_package_id: package.id, package_mode: 'packages')
      expect(settings.find('[data-model-change]')).to have_link(href: target)
      expect(settings.find("[data-package-card='#{package.id}']")).to have_link(href: target)
      shown = open_check(package)
      expect(shown.all('[data-model-difference]').pluck('data-model-difference')).to eq(%w[profile])
      expect(shown).to have_text(text('check.same_name')).and have_css('[data-model-check="approvable"]')

      org.update!(embedding_provider: 'openai_compatible', embedding_access_token: wire.key('own'), embedding_api_base: 'https://own.example.com/v1',
                  embedding_model: 'own-model', embedding_dims: 1536)
      authority.attest(nil, wire.key('own'), account: SecureRandom.uuid)
      note_text('Words.')
      target = confirm_package_organisation_ai_settings_path(org, ai_package_id: '', package_mode: 'custom')
      expect(open_settings(package_mode: 'custom').find('#ai_package_custom')).to have_link(href: target)
      choose(nil)
      # The notice stands above both panes, and its way back is the pane it was read on.
      expect(open_settings.find('[data-model-change]')).to have_link(href: target.sub('=custom', '=packages'))
      shown = open_check(nil, package_mode: 'custom')
      expect(shown.find('[data-model-side="candidate"]')).to have_text('own-model').and have_text('own.example.com')
      expect(shown).to have_text(text('check.basis.external')).and have_no_text(text('check.credits', count: 0, number: 0))
      confirm(nil, offer_token: offer_on(shown), package_mode: 'custom')
      expect(response).to redirect_to(organisation_ai_settings_path(org, package_mode: 'custom'))
      expect(lifecycle.resolve.approved.model).to eq('own-model')
    end

    it 'names who gets the texts by the access they go through, not by what the standard index holds' do
      activate
      %w[first second].each { |model| hold_elsewhere(model) }
      tasks = %i[search indexing].map { |task| I18n.t("views.organisations.ai_overview.activation.tasks.#{task}") }
      expect(recipients(open_settings)).to include(include('vectors.example.com', *tasks))
      shown = open_check(second)
      %w[today candidate].each { |side| expect(shown.find("[data-model-side='#{side}']")).to have_text('vectors.example.com') }
      expect(shown.find('[aria-labelledby="model_check_search"]')).to have_text('vectors.example.com')

      # The package names no model any more. What is active keeps its own.
      package.update_columns(embedding_model: '')
      expect(recipients(open_settings)).to include(include('vectors.example.com', *tasks))
      expect(open_check(second).find('[data-model-side="today"]')).to have_text('first').and have_text('vectors.example.com')

      # A build writes to the approved recipient, and the search asks the one before.
      moved = create(:ai_credential, :openai_compatible, :eu_company, :not_metered, region: 'eu', access_token: wire.key('moved'),
                                                                                    embedding_cost_per_1m_cents: 0, api_base: 'https://moved.example.com/v1')
      third = publish('third', access: moved, binding: SecureRandom.uuid)
      hold_elsewhere('third')
      start(approve(kind: 'selection', package_id: third.id))
      expect(recipients(open_settings)).to include(/\A#{tasks.first} · .*vectors\.example\.com/, /\A#{tasks.last} · .*moved\.example\.com/)
    end

    it 'never says that the search answers while it does not, and names what is in the way' do
      activate
      closed = lambda do |state, reason, step, choice: package|
        choose(choice)
        shown = open_settings
        notice = shown.find("[data-model-change='#{state}']")
        expect(notice).to have_text("#{text('search_closed')} #{text("reasons.#{reason}")}").and have_no_text(text('search_open'))
        expect(notice).to have_text(text('next_step', step: text("next_steps.#{step}")))
        expect(shown.find('[data-model-route="search"]')).to have_text(text("reasons.#{reason}"))
        open_check(choice).find('main')
      end
      expect(open_settings.find('[data-model-change="current"]')).to have_text(text('search_open')).and have_text(text('next_steps.current'))
      expect(open_check(package).find('[aria-labelledby="model_check_search"]')).to have_text(text('search_open')).and have_no_text(text('check.search_kept'))

      org.update_columns(ai_enabled: false)
      expect(closed.call(:current, :ai_disabled, :ai_disabled)).to have_text(text('check.verdicts.unchanged')).and have_text(text('check.ai_disabled'))
      expect(closed.call(:changed, :ai_disabled, :ai_disabled, choice: second)).to have_css('[data-model-check="refused"]').and have_no_text(text('check.search_kept'))
      org.update_columns(ai_enabled: true)

      authority.denied << :reader
      expect(closed.call(:current, :permission, :operator)).to have_text(text('check.verdicts.unchanged'))
      authority.denied.clear

      authority.allow_delivery = false
      expect(closed.call(:current, :delivery, :operator).find('[aria-labelledby="model_check_search"]'))
        .to have_text("#{text('search_closed')} #{text('reasons.delivery')}", normalize_ws: true).and have_text(text('indexing_closed')).and have_no_text(text('search_open'))
      expect(recipients(open_settings).join).not_to include('vectors.example.com')
      authority.allow_delivery = true

      # The same package under the same names, at another account.
      authority.attest(package, credential.access_token, account: SecureRandom.uuid)
      expect(closed.call(:changed, :recipient, :changed)).to have_css('[data-model-difference]', count: 1).and have_text(text('check.changes.recipient'))
      notice = open_settings.find('[data-model-change]')
      expect(notice.all('[data-model-role]').pluck('data-model-role')).to eq(%w[active])
      expect(notice).to have_text("#{text('changes_lead')} #{text('check.changes.recipient')}", normalize_ws: true).and have_no_text(text('check.changes.model'))
    end

    it 'names the operator where an order is held up, and not what would come next without that' do
      activate
      start(approve(kind: 'selection', package_id: second.id))
      expect(open_settings.find('[data-model-change="building"]')).to have_text(text('next_steps.building'))
      credential.update_columns(enabled: false)
      [open_settings.find('[data-model-change="building"]'), open_check(second).find('[data-model-order="building"]')].each do |shown|
        expect(shown).to have_text(text('reasons.access')).and have_text(text('next_steps.held')).and have_no_text(text('next_steps.building'))
      end
    end

    it 'shows a build that waits for an answer as a build, with new contents on their way to it' do
      activate
      order = step(:reserve, start(approve(kind: 'selection', package_id: second.id)), units: 0)
      %w[en de].each do |language|
        admin.update!(language_preference: language)
        I18n.with_locale(language) do
          shown = open_check(second)
          [open_settings.find('[data-model-change="building"]'), shown.find('[data-model-order="building"]')].each do |part|
            expect(part).to have_text(text('reasons.in_flight')).and have_text(text('next_steps.building'))
            expect(part).to have_no_text(text('reasons.unsettled')).and have_no_text(text('next_steps.held'))
          end
          expect(shown.find('[aria-labelledby="model_check_search"]')).to have_text(text('check.search_during')).and have_no_text(text('indexing_closed'))
        end
      end
      step(:pause, order, reason: 'interrupted')
      expect(open_settings.find('[data-model-change="paused"]')).to have_text(text('reasons.unsettled')).and have_text(text('next_steps.paused'))
    end

    it 'says when the search rests until the quota is there again' do
      activate
      credential.update_columns(included_in_quota: true, embedding_cost_per_1m_cents: 2)
      allow_any_instance_of(Lalabase::Llm::QuotaLedger).to receive_messages(budget: 10, used: 1000, hard_limit: 11, hard_exhausted?: true, state: :exhausted)
      notice = open_settings.find('[data-model-change="current"]')
      expect(notice).to have_text("#{text('search_closed')} #{text('reasons.quota')}").and have_text(text('next_steps.quota')).and have_no_text(text('search_open'))
    end

    # What was saved while B was built went to B alone. Nothing brings it back by itself.
    it 'says that contents can be missing after a cancelled build, and who can add them' do
      activate
      step(:abort, start(approve(kind: 'selection', package_id: second.id)), reason: 'operator')
      %w[en de].each do |language|
        admin.update!(language_preference: language)
        I18n.with_locale(language) do
          notice = open_settings.find('[data-model-change="current"]')
          expect(notice).to have_text(text('gap')).and have_text(text('next_steps.gap')).and have_no_text(text('next_steps.current'))
          shown = open_check(package)
          expect(shown.find('[aria-labelledby="model_check_search"]')).to have_text(text('search_open')).and have_text(text('gap')).and have_text(text('next_steps.gap'))
          expect(shown).to have_css('[data-model-check="unchanged"]')
          expect(open_check(second).find('[aria-labelledby="model_check_search"]')).to have_text(text('gap')).and have_no_text(text('next_steps.gap'))
        end
      end
      # Choosing B again is what closes the gap here, so its own check is the next step.
      choose(second)
      expect(open_settings.find('[data-model-change="changed"]')).to have_text(text('gap')).and have_text(text('next_steps.changed'))
      expect(open_check(second).find('[aria-labelledby="model_check_search"]')).to have_text(text('indexing_closed')).and have_text(text('gap')).and have_no_text(text('next_steps.gap'))
    end

    # While contents may be missing, the ordinary way is open for the active model alone, and only as long as the choice names it.
    it 'says that a choice without a search model stops new contents while some may be missing' do
      activate
      none = publish('none')
      none.update_columns(embedding_model: '')
      effects = -> { open_check(none).find('[aria-labelledby="model_check_search"]') }
      expect(effects.call).to have_text(text('search_open')).and have_no_text(text('check.gap_after'))
      step(:abort, start(approve(kind: 'selection', package_id: second.id)), reason: 'operator')
      expect(open_check(none)).to have_css('[data-model-check="choosable"]')
      expect(effects.call).to have_text(text('gap')).and have_text(text('check.gap_after'))
      expect(open_check(publish('first')).find('[aria-labelledby="model_check_search"]')).to have_text(text('gap')).and have_no_text(text('check.gap_after'))

      choose(none)
      expect(lifecycle.resolve.writer.reason).to eq(:gap)
      expect(effects.call).to have_text(text('indexing_closed')).and have_no_text(text('check.gap_after'))
    end

    it 'says where new contents go: nowhere while that way is closed, and to the new index alone while it is built' do
      activate
      authority.denied << :writer
      expect(open_settings.find('[data-model-change="current"]')).to have_text(text('search_open')).and have_text(text('next_steps.operator'))
      expect(open_check(package).find('[aria-labelledby="model_check_search"]'))
        .to have_text("#{text('indexing_closed')} #{text('reasons.permission')}", normalize_ws: true).and have_no_text(text('check.search_during'))
      authority.denied.clear

      effects = -> { open_check(second).find('[aria-labelledby="model_check_search"]') }
      expect(effects.call).to have_text(text('check.search_during')).and have_no_text(text('indexing_closed'))
      order = start(approve(kind: 'selection', package_id: second.id))
      expect(effects.call).to have_text(text('check.search_during')).and have_no_text(text('indexing_closed'))
      step(:pause, order, reason: 'budget')
      expect(effects.call).to have_text(text('indexing_closed')).and have_text(text('gap')).and have_no_text(text('check.search_during'))
    end

    it 'does not promise the search until the new index where the operator gave it up' do
      activate
      authority.operator_id = operator.id
      order = approve(kind: 'operator', package_id: second.id, keep_source: false, actor: operator)
      shown = open_check(second).find('[aria-labelledby="model_check_search"]')
      expect(shown).to have_text(text('search_open')).and have_text(text('check.search_given_up')).and have_no_text(text('check.search_kept'))
      start(order, actor: operator)
      shown = open_check(second).find('[aria-labelledby="model_check_search"]')
      expect(shown).to have_text("#{text('search_closed')} #{text('reasons.withdrawn')}", normalize_ws: true).and have_no_text(text('check.search_kept'))
    end

    it 'takes an assigned row that is no curated package for the own configuration' do
      custom = create(:ai_package, kind: 'custom', name: 'Interne Zeile')
      choose(custom)
      expect(open_check(second).find('main')).to have_no_text('Interne Zeile').and have_text(I18n.t('views.organisations.ai_settings.packages.custom.title'))
    end

    it 'says that the recipient of today is not on record once its access is another one' do
      activate
      authority.attest(package, credential.access_token, account: SecureRandom.uuid)
      shown = open_check(second)
      expect(shown.find('[data-model-side="today"]')).to have_text('first').and have_text(text('stamp.recipient_unknown')).and have_no_text('vectors.example.com')
      expect(shown.find('[data-model-side="candidate"]')).to have_text('vectors.example.com')
      expect(shown).to have_text(text('check.source_unknown'))
    end

    it 'tells the package in force from what was approved beside it, and measures only what would be built' do
      activate
      note_text('a' * 8000)
      confirm(second, offer_token: offer_on(open_check(second)))
      notice = open_settings.find('[data-model-change="approved"]')
      expect(notice.all('[data-model-role]').pluck('data-model-role')).to eq(%w[active approved])
      expect(notice).to have_no_text(text('later'))

      # Behind the notice stands the page of the package in force. Its model
      # is there already, so the numbers are the ones of the approved one alone.
      next_operation
      get notice.find('a')[:href]
      expect(page.find('[data-model-order="approved"]')).to have_text('second').and have_text(text('check.progress', held: 0, expected: 1))
      expect(page).to have_css('[data-model-check="unchanged"]').and have_no_text(text('check.scope_heading')).and have_no_css('[data-model-quota]')
      # Nor does it compare the package with itself, as if that were the change that was approved.
      expect(page).to have_no_text(text('check.legal_heading')).and have_no_text(I18n.t('views.organisations.ai_settings.packages.switch.jurisdiction_change.unchanged'))
      [second, publish('third')].each do |choice|
        expect(open_check(choice)).to have_text(text('check.scope_heading')).and have_css('[data-model-quota]').and have_text(text('check.legal_heading'))
      end
    end

    it 'measures nothing for a card, and leaves no trace however often it is looked at' do
      activate
      note_text('Words.')
      publish('third')
      choose(second)
      expect(Embeddings::Preflight::Sources).not_to receive(:new)
      before = traces
      2.times { open_settings }
      RSpec::Mocks.space.proxy_for(Embeddings::Preflight::Sources).reset
      scan_batches_apart
      2.times { open_check(second) }
      open_check(nil)
      expect(traces).to eq(before)
      expect(wire.calls).to be_empty
      expect(enqueued_jobs).to be_empty
    end

    # The browser would show a kept copy first: old numbers and an old offer, for as long
    # as the new count takes, and the focus is lost once the answer takes its place.
    it 'lets the browser keep no copy of the page that checks a choice' do
      kept = ->(shown) { shown.all('meta[name="turbo-cache-control"]', visible: :all).pluck('content') }
      expect(kept.call(open_check(second))).to eq(['no-cache'])
      expect(kept.call(open_settings)).to be_empty
    end

    it 'approves the shown offer once, and touches no package, tier, access, job or usage' do
      activate
      note_text('Words.')
      token = offer_on(open_check(second))
      before = traces
      2.times { confirm(second, offer_token: token) }
      expect(flash[:notice]).to eq(text('outcomes.approved'))
      after = traces
      expect(after.each_index.reject { |index| after[index] == before[index] }).to eq([1, 2])
      expect(counts).to eq([2, 2])
      expect(lifecycle.resolve.order).to have_attributes(state: 'approved', attempt: 0, reserved_units: 0, inflight_batch: nil)
      expect(org.reload).to have_attributes(ai_package_id: package.id, ai_package_tier_key: 'fast')
      expect(enqueued_jobs).to be_empty
      expect(wire.calls).to be_empty
    end

    it 'lets no choice of a package pass that would move the search, with or without the token of the package form' do
      activate
      before = traces
      forms = [{}, Actors::SelectAiPackage.selection_params(org, package: second).except(:ai_package_id), { ai_package_tier_key: 'thorough' }]
      forms.each do |fields|
        confirm(second, **fields)
        expect(response).to redirect_to(confirm_package_organisation_ai_settings_path(org, ai_package_id: second.id))
        expect(flash[:alert]).to eq(text('outcomes.unreviewed'))
      end
      ['', 'forged', { 'a' => 'b' }].each do |token|
        confirm(second, offer_token: token)
        expect(flash[:alert]).to eq(text('outcomes.refused', reason: text('reasons.changed')))
      end
      expect(traces).to eq(before)
      expect(enqueued_jobs).to be_empty
    end

    it 'refuses an offer that is not the one in force any more, and offers a new check' do
      activate
      stale = offer_on(open_check(second))
      authority.price_record = authority.price_record.with(price_basis: SecureRandom.uuid)
      confirm(second, offer_token: stale, package_mode: 'packages')
      expect(response).to redirect_to(confirm_package_organisation_ai_settings_path(org, ai_package_id: second.id, package_mode: 'packages'))
      expect(flash[:alert]).to eq(text('outcomes.refused', reason: text('reasons.changed')))
      fresh = offer_on(open_check(second))
      confirm(publish('third'), offer_token: fresh)
      expect(flash[:alert]).to eq(text('outcomes.refused', reason: text('reasons.changed')))
      confirm(nil, offer_token: fresh)
      expect(flash[:alert]).to eq(text('outcomes.refused', reason: text('reasons.changed')))
      expect(counts).to eq([1, 1])
      confirm(second, offer_token: fresh)
      expect(counts).to eq([2, 2])
    end

    it 'takes an offer only from the person, in the organisation and with the right it was shown for' do
      activate
      token = offer_on(open_check(second))
      other = create(:user)
      create(:membership, organisation: org, user: other, role: membership.role)
      sign_in other
      confirm(second, offer_token: token)
      expect(flash[:alert]).to eq(text('outcomes.refused', reason: text('reasons.changed')))

      sign_in admin
      elsewhere = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
      ActsAsTenant.with_tenant(elsewhere) do
        create(:membership, organisation: elsewhere, user: admin, role: create(:admin_role, organisation: elsewhere))
      end
      hand_in(described_class::Review.new(organisation_id: elsewhere.id, authority: GenerationGrants.new(elsewhere)))
      next_operation
      post select_package_organisation_ai_settings_path(elsewhere), params: { ai_package_id: second.id, offer_token: token }
      expect(flash[:alert]).to eq(text('outcomes.refused', reason: text('reasons.changed')))

      hand_in
      membership.update!(role: create(:role, organisation: org))
      confirm(second, offer_token: token)
      expect(response).not_to redirect_to(confirm_package_organisation_ai_settings_path(org, ai_package_id: second.id))
      expect(counts).to eq([1, 1])
      expect(enqueued_jobs).to be_empty
    end

    it 'does not take an offer again once its order is over, and asks for a new look after a change in between' do
      activate
      token = offer_on(open_check(second))
      confirm(second, offer_token: token)
      step(:abort, lifecycle.resolve.order, reason: 'operator')
      confirm(second, offer_token: token)
      expect(flash[:alert]).to eq(text('outcomes.refused', reason: text('reasons.changed')))
      expect(lifecycle.resolve.order).to be_nil

      token = offer_on(open_check(second))
      { package => { ai_package_id: publish('third').id }, second => { embedding_model: 'renamed' } }.each do |record, change|
        record = org if change.key?(:ai_package_id)
        before = record.slice(*change.keys)
        record.update_columns(change)
        confirm(second, offer_token: token)
        expect(flash[:alert]).to include(text('reasons.changed'))
        record.update_columns(before)
      end
      expect(counts).to eq([2, 2])
      confirm(second, offer_token: token)
      expect(flash[:notice]).to eq(text('outcomes.approved'))
    end

    it 'leaves the tier of the package in force to the ordinary choice, without an approval' do
      activate
      choice = Actors::SelectAiPackage.selection_params(org, package:, tier_key: 'thorough')
      confirm(package, **choice.except(:ai_package_id))
      expect(org.reload.ai_package_tier_key).to eq('thorough')
      expect(counts).to eq([1, 1])
      expect(enqueued_jobs.pluck(:job)).not_to include(Embeddings::ReindexOrganisationJob)
    end

    it 'offers the ordinary choice only where the search stays where it is' do
      activate
      same = publish('first')
      shown = open_check(same).find('[data-model-check="choosable"]')
      expect(shown).to have_text(text('check.verdicts.choosable'))
      fields = shown.all('form input[type="hidden"]', visible: :all).to_h { |field| [field['name'].to_sym, field.value] }
      expect(fields.keys).to include(:ai_package_id, :ai_package_tier_key, :selection_token)
      confirm(same, **fields.slice(:ai_package_tier_key, :selection_token))
      expect(org.reload.ai_package_id).to eq(same.id)
      expect(enqueued_jobs.pluck(:job)).not_to include(Embeddings::ReindexOrganisationJob)
      expect(counts).to eq([1, 1])

      activate(kind: 'selection', package_id: second.id)
      expect(open_check(second)).to have_css('[data-model-check="separate"]', text: text('check.verdicts.separate')).and have_no_css('form[action$="select_package"]')
    end

    it 'tells a missing field from the own configuration, and an offered package from a withdrawn one' do
      activate
      settings = %r{/ai_settings(\?|\z)}
      next_operation
      get confirm_package_organisation_ai_settings_path(org)
      expect(response).to redirect_to(settings)
      open_check(nil)
      expect(response).to have_http_status(:ok)

      hidden = publish('hidden')
      hidden.update_columns(active: false)
      [hidden, create(:ai_package)].each do |gone|
        open_check(gone)
        expect(response).to redirect_to(settings)
        confirm(gone, offer_token: 'x')
        expect(response).to redirect_to(settings)
        expect(flash[:alert]).to eq(I18n.t('views.organisations.ai_settings.packages.switch.unavailable'))
      end
      without_tier = publish('third')
      without_tier.tiers.destroy_all
      open_check(without_tier)
      expect(flash[:alert]).to eq(I18n.t('views.organisations.ai_settings.packages.switch.tier_unusable'))

      choose(second)
      second.update_columns(active: false)
      expect(open_check(second).find('[data-model-check="refused"]')).to have_text(text('reasons.package')).and have_no_button
      expect(counts).to eq([1, 1])
    end

    it 'explains the search without the AI features, without an access and with a blocked recipient' do
      activate
      org.update_columns(ai_enabled: false)
      shown = open_check(second)
      expect(shown).to have_text(text('check.ai_disabled')).and have_css('[data-model-check="refused"]', text: text('reasons.ai_disabled'))
      expect(shown).to have_no_css('[data-model-price], [data-model-quota]').and have_no_button(text('check.confirm_button'))
      expect(org.reload).not_to be_ai_enabled
      org.update_columns(ai_enabled: true)

      silent = create(:ai_package, :with_tiers, active: true)
      silent.update_columns(embedding_credential_id: nil)
      expect(open_check(silent)).to have_css('[data-model-side="candidate"]', text: text('models.none')).and have_css('[data-model-check="choosable"]')

      stranger = publish('second', binding: nil)
      shown = open_check(stranger)
      expect(shown.find('[data-model-check="refused"]')).to have_text(text('reasons.recipient')).and have_no_button
      expect(shown).to have_css('[data-model-difference="recipient_unknown"]')

      credential.update_columns(enabled: false)
      shown = open_settings
      expect(shown.find('[data-model-change="unavailable"]')).to have_text(text('reasons.access'))
      expect(shown.find('[data-model-route="search"]')).to have_text(text('search_closed')).and have_text(text('reasons.access'))
      expect(shown.find('[data-model-route="indexing"]')).to have_text(text('indexing_closed'))
      expect(shown).to have_text(text('full_text')).and have_no_text(I18n.t('views.organisations.ai_settings.search.unavailable'))
    end

    it 'says that a cost is not known instead of naming none, and gives nothing to confirm without a price' do
      activate
      note_text('a' * 4000)
      authority.price_record = nil
      unpriced = create(:ai_credential, :openai_compatible, :eu_company, region: 'eu', access_token: wire.key('metered'), included_in_quota: true,
                                                                         embedding_cost_per_1m_cents: 2, api_base: 'https://metered.example.com/v1')
      target = publish('second', access: unpriced)
      unpriced.update_columns(embedding_cost_per_1m_cents: 0)
      shown = open_check(target)
      expect(shown).to have_text(text('check.basis.unknown')).and have_no_css('[data-model-price]')
      expect(shown.find('[data-model-check="refused"]')).to have_text(text('reasons.price')).and have_no_button
      expect(shown).to have_css('[data-model-quota="unknown"]', text: text('check.quota.unknown'))
      expect(shown.find('main').text).not_to match(/\d (?:Credits|€)/)

      unpriced.update_columns(embedding_cost_per_1m_cents: 2)
      allow_any_instance_of(Lalabase::Llm::QuotaLedger).to receive_messages(budget: 10, used: 9)
      expect(open_check(target)).to have_css('[data-model-quota="short"]').and have_no_text('0,02').and have_no_text('0.02')
      allow_any_instance_of(Embeddings::Lifecycle::Census).to receive(:unresolved?).and_return(true)
      expect(open_check(target)).to have_text(text('check.incomplete'))
    end

    it 'keeps what is internal out of the page, the address, the log, the jobs and the activities' do
      activate
      note_text('Words.')
      log = StringIO.new
      Rails.logger.broadcast_to(logger = ActiveSupport::Logger.new(log))
      token = offer_on(open_check(second))
      bodies = [response.body, open_settings.native.to_html]
      confirm(second, offer_token: token)
      bodies << response.location << response.body << flash.to_h.to_s
      confirm(second, offer_token: token.reverse)
      bodies << response.location << flash.to_h.to_s
      Rails.logger.stop_broadcasting_to(logger)

      attested = authority.accounts.fetch(second.id).last
      secrets = [account, attested.deployment.fetch('endpoint'), wire.key('original'), authority.price_record.price_basis]
      [*bodies, log.string, enqueued_jobs.to_json, db.select_values('SELECT parameters::text FROM activities').join].each do |text|
        secrets.each { |secret| expect(text).not_to include(secret) }
      end
      [log.string, bodies[2]].each { |text| expect(text).not_to include(token) }
    end
  end

  describe 'with a review, for OpenAI' do
    include_context 'native access', 'openai'

    before { hand_in }

    it 'names both accounts where the standard index holds the model through the first one' do
      activate
      hold_elsewhere(model, credential)
      moved = create(:ai_credential, :eu_company, :not_metered, region: 'eu', display_name: 'Zweites Konto', access_token: wire.key('moved'),
                                                                embedding_cost_per_1m_cents: 0)
      shown = open_check(publish(model, access: moved, binding: SecureRandom.uuid))
      expect(shown.all('[data-model-difference]').pluck('data-model-difference')).to eq(%w[recipient])
      expect(shown.find('[data-model-side="today"]')).to have_no_text(text('stamp.recipient_missing'))
      recipient = 'OpenAI (GPT) – Zweites Konto'
      expect(shown.find('[data-model-side="candidate"]')).to have_text(recipient)
      expect(shown).to have_text(text('check.search_after', recipient:)).and have_css('[data-model-check="approvable"]')
    end
  end

  it 'has no way in from a request, a setting or the database' do
    activate
    choose(second)
    org.update_columns(ai_enabled: true)
    get organisation_ai_settings_path(org, embedding_review: '1', review: 'true', offer_token: 'x'),
        headers: { 'Cookie' => 'embedding_review=1', 'X-Embedding-Review' => '1' }
    expect(response.body).not_to include('data-model-change')
    expect(Organisations::AiSettingsController.new.send(:embedding_review)).to be_nil
    expect(Organisations::AiSettingsController.action_methods).not_to include('embedding_review')
  end
end
