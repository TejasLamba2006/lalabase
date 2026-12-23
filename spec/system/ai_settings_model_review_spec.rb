# frozen_string_literal: true

require 'rails_helper'
require_relative '../services/embeddings/lifecycle/support'

# What: the way of a change of the search model through a browser, from the notice
#   on the access page over the page that checks it to the confirmation and back.
# Type: System spec, German and English, on a desk and on a phone.
# Contract: every step works with the keyboard, a long name of a model or a
#   package widens nothing, and going back never confirms a second time.
RSpec.describe 'Checking the search model in a browser', type: :system do
  # The recorder of the synthetic keys. The browser itself is driven over HTTP,
  # so only requests to somewhere else are refused here.
  include ChatWire
  include_context 'generation lifecycle'

  let(:described_class) { Embeddings::Lifecycle }
  let(:review) { described_class::Review.new(organisation_id: org.id, authority:) }
  let(:long_model) { "sentence-#{'multilingual-' * 6}instruct" }
  let(:chosen) { publish(long_model).tap { |selected| selected.update_columns(name: "Dokumentensuche #{'und Beantwortung ' * 4}".strip) } }

  before do
    allow_any_instance_of(Net::HTTP).to receive(:connect).and_wrap_original do |connect|
      host = connect.receiver.address
      raise "A request left for #{host}" unless %w[127.0.0.1 localhost ::1].include?(host)

      connect.call
    end
    allow_any_instance_of(Organisations::AiSettingsController).to receive(:embedding_review).and_return(review)
    activate
    org.update_columns(ai_package_id: chosen.id)
    Prosopite.finish
    sign_in admin
  end

  def text(key, **) = I18n.t("views.organisations.ai_overview.model_change.#{key}", **)

  def screen(width, height)
    page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width:, height:, deviceScaleFactor: 1, mobile: width < 1024)
  end

  # A key for the page, not for an element: the focus may be on one that is leaving.
  def press(key) = page.driver.browser.action.send_keys(key).perform

  # Moves the focus with the Tab key until it stands on the element, as somebody
  # without a mouse does, and says whether the focus can be seen there.
  def tab_to(element)
    60.times do
      break if element == page.active_element

      press(:tab)
    end
    expect(page.active_element).to eq(element)
    expect(page.evaluate_script('document.activeElement.matches(":focus-visible")')).to be(true)
    drawn = page.evaluate_script('(style => style.boxShadow + style.outlineStyle)(getComputedStyle(document.activeElement))')
    expect(drawn).not_to eq('nonenone')
  end

  def offer = find('input[name="offer_token"]', visible: :all).value

  # Counts how often Turbo shows a check from its cache while the answer is on its
  # way. The window outlives the visits, and with it the count.
  def count_previews
    page.execute_script(<<~JS)
      window.previewsShown = 0
      addEventListener('turbo:render', () => {
        if (document.querySelector('html[data-turbo-preview] [data-model-check]')) window.previewsShown += 1
      })
    JS
  end

  def expect_no_overflow(width)
    expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
    boxes = page.evaluate_script(<<~JS)
      [...document.querySelectorAll('[data-model-change], [data-model-side], [data-model-check], section[aria-labelledby^="model_check"]')]
        .flatMap(box => [box, ...box.querySelectorAll('*')]).map(node => node.getBoundingClientRect().right)
    JS
    expect(boxes.max).to be <= width
  end

  %i[de en].product([[1440, 900], [390, 844]]).each do |language, (width, height)|
    it "is checked and confirmed with the keyboard in #{language} at #{width} pixels" do
      admin.update!(language_preference: language.to_s)
      I18n.with_locale(language) do
        screen(width, height)
        settings = organisation_ai_settings_path(org, package_mode: 'packages', provider_scope: 'any', processing_scope: 'any')
        visit settings
        notice = find('[data-model-change="changed"]')
        expect(notice).to have_text(long_model).and have_text(text('states.changed.body'))
        expect_no_overflow(width)

        tab_to(notice.find_link(text('check_link')))
        press(:enter)
        expect(page).to have_css('h2', text: text('check.title'))
        expect(find('[data-model-side="candidate"]')).to have_text(long_model)
        expect_no_overflow(width)
        first_offer = offer

        # The crumb leads back to the pane, and looking alone changed nothing.
        tab_to(find('[data-section-crumb] a'))
        press(:enter)
        expect(page).to have_css('[data-model-change="changed"]')
        expect(page).to have_current_path(organisation_ai_settings_path(org, package_mode: 'packages'))
        expect(counts).to eq([1, 1])

        # The way back measures again and brings an offer of its own.
        page.go_back
        expect(page).to have_css('h2', text: text('check.title'))
        expect(offer).not_to eq(first_offer)
        page.go_forward
        expect(page).to have_css('[data-model-change="changed"]')

        # So does a second look. No copy of the page stands there meanwhile.
        count_previews
        find('[data-model-change="changed"]').click_link(text('check_link'))
        expect(page).to have_css('h2', text: text('check.title'))
        expect(page.evaluate_script('window.previewsShown')).to eq(0)
        tab_to(find_button(text('check.confirm_button')))
        press(:enter)
        expect(page).to have_css('[data-model-change="approved"]').and have_text(text('outcomes.approved'))
        expect_no_overflow(width)
        expect(counts).to eq([2, 2])

        # The page before says what was confirmed and offers no button.
        page.go_back
        expect(page).to have_css('[data-model-check="ordered"]').and have_no_button(text('check.confirm_button'))
        expect(counts).to eq([2, 2])
        expect(lifecycle.resolve.order).to have_attributes(state: 'approved', attempt: 0)
      end
    ensure
      page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
    end
  end
end
