# frozen_string_literal: true

require 'rails_helper'

# With two browsers and real clicks: one person starts a conversation, the
# other finds it in the list of the conversations, opens it and answers; both
# write and each page follows the other; and then one of them loses the access
# while their page is still open.
#
# What the browser adds to the request specs:
# * the read is booked by the page and only once the newest message stood on
#   screen (the conversation-read controller), not by opening the page;
# * Enter sends a reply, and the other's open page shows it without a click
#   (the live signal carries a stamp; the page asks for the message);
# * the read of a message that arrived by itself is sent as the page's own
#   request, and the read of what the reader asked for as theirs;
# * a page that is open when the participation ends, or when the membership is
#   deactivated, can send nothing more and leaves;
# * the list of the conversations is a list with a lane: a click on a row opens
#   the conversation beside the list and writes it into the address, the row
#   and the count at "Nachrichten" follow the read without a reload, the "+"
#   opens the form in the lane and a sent message leaves the list with the new
#   conversation open, and typed text is not lost without a question.
RSpec.describe 'A conversation between two people', type: :system do
  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:role) { create(:role, organisation: organisation, title: Role::ACCOUNT_ADMIN_TITLE) }
  let(:ada) { create(:user, first_name: 'Ada', last_name: 'Autorin') }
  let(:ben) { create(:user, first_name: 'Ben', last_name: 'Leser') }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    [ada, ben].each { |user| create(:membership, user: user, organisation: organisation, role: role, active: true) }
    # The newest message counts as shown after a moment on screen; a short one here.
    stub_const('ConversationsHelper::READ_AFTER_MS', 400)
    page.driver.browser.manage.window.resize_to(1400, 900)
  end

  after do
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  def conversation = Conversation.order(:created_at).last
  def posts = ConversationPost.where(conversation_id: conversation.id).in_order.to_a
  def row_of(user) = Notification.find_by!(recipient_id: user.id, notifiable_type: 'Conversation', notifiable_id: conversation.id)
  def read_mark(user) = conversation.read_position_of(user)

  # Read in one step inside the browser: a post that arrives twice (with the
  # reader's own answer and with the live signal) is replaced in place, and a
  # read element by element could meet one that just left the page.
  def shown_texts
    page.evaluate_script(<<~JS)
      Array.from(document.querySelectorAll('#conversation_posts [data-conversation-post-body]'))
           .map((body) => body.innerText.trim())
    JS
  end

  def reply_with(text)
    field = find_by_id('conversation_reply')
    field.set(text)
    field.send_keys(:enter)
  end

  # The page has told the server that it showed this post.
  def expect_said_shown(post)
    expect(page).to have_css("[data-controller~='conversation-read'][data-conversation-read-read-value='#{post.id}']", wait: 10)
  end

  it 'is started, received, opened, answered, written in at once, and closed for somebody who leaves' do
    sign_in ada
    visit organisation_conversations_path(organisation)
    expect(page).to have_text(I18n.t('views.organisations.conversations.index.empty_title'))

    # Ada starts a conversation with Ben.
    find("a[title='#{I18n.t('views.organisations.conversations.shared.new_message')}']", match: :first).click
    pick_person(ben)
    fill_in I18n.t('views.organisations.conversations.new.body'), with: 'Guten Morgen Ben'
    fill_in I18n.t('views.organisations.conversations.new.conversation_title'), with: 'Budget Nord'
    click_button I18n.t('views.organisations.conversations.new.submit')

    expect(page).to have_css('[data-conversation-name]', text: 'Budget Nord')
    expect(shown_texts).to eq(['Guten Morgen Ben'])
    expect(row_of(ben)).to have_attributes(state: 'queued', group_count: 1)

    Capybara.using_session(:ben) do
      page.driver.browser.manage.window.resize_to(1400, 900)
      sign_in ben
      # Ben finds the conversation in the list of the conversations; its row names it
      # and its last message. His inbox lists no row of it.
      visit organisation_notifications_path(organisation, state_filters: %w[read unread])
      expect(page).to have_css('#inbox_master_list')
      expect(page).to have_no_css("#inbox_master_list [data-notification-id='#{row_of(ben).id}']")
      visit organisation_conversations_path(organisation)
      row = find("#conversation_row_#{conversation.id}")
      expect(row).to have_text('Budget Nord')
      expect(row).to have_text('Ada Autorin: Guten Morgen Ben')

      # A direct link opens the same lane as a row. The page says what it
      # showed once the message stood on screen.
      visit organisation_conversation_path(organisation, conversation)
      expect(page).to have_current_path(organisation_conversations_path(organisation, conversation: conversation.id))
      expect(page).to have_css('#ticket_pane [data-lane-title]', text: 'Budget Nord')
      expect(page).to have_css("#conversation_row_#{conversation.id} a.selected-row")
      expect(shown_texts).to eq(['Guten Morgen Ben'])
      expect(page).to have_css('[data-conversation-new-divider]')
      expect_said_shown(posts.first)
      expect(row_of(ben).state).to eq('read')
      expect(read_mark(ben)).to eq(1)

      # Enter sends the reply; the field is empty again.
      reply_with('Hallo Ada')
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 2)
      expect(shown_texts).to eq(['Guten Morgen Ben', 'Hallo Ada'])
      expect(find_by_id('conversation_reply').value).to eq('')
    end

    # Ada's page is still open: Ben's reply arrives there without a click (the
    # live signal; the page asked for the message itself).
    expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 2)
    expect(shown_texts).to eq(['Guten Morgen Ben', 'Hallo Ada'])

    # Both write, one after the other, each from a page that follows the
    # conversation: every page ends with the same messages in the same order.
    # (A reply from a page that has NOT shown the other's message is the request
    # spec's: "brings along what somebody else wrote since the page was drawn".)
    reply_with('Ada schreibt')
    expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 3)
    Capybara.using_session(:ben) do
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 3)
      reply_with('Ben schreibt')
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 4)
      expect(shown_texts).to eq(['Guten Morgen Ben', 'Hallo Ada', 'Ada schreibt', 'Ben schreibt'])
    end
    expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 4)
    expect(shown_texts).to eq(['Guten Morgen Ben', 'Hallo Ada', 'Ada schreibt', 'Ben schreibt'])
    expect(posts.map(&:position)).to eq([1, 2, 3, 4])

    # Ben's participation ends while his page is open. The page can send
    # nothing more, and the list shows him nothing.
    ConversationParticipant.where(conversation_id: conversation.id, user_id: ben.id).delete_all
    Capybara.using_session(:ben) do
      accept_confirm(I18n.t('views.organisations.notifications.pane.discard_draft')) { reply_with('Noch schnell') }
      expect(page).to have_no_css('#conversation_reply', wait: 10)
      expect(posts.map(&:plain_text_version)).to eq(['Guten Morgen Ben', 'Hallo Ada', 'Ada schreibt', 'Ben schreibt'])

      visit organisation_conversations_path(organisation)
      expect(page).to have_text(I18n.t('views.organisations.conversations.index.empty_title'))
      expect(page).to have_no_text('Budget Nord')
    end

    # Ada is alone in the conversation now, and a conversation nobody else reads
    # takes no message: the reply is refused, the reason stands beside the field
    # and the text is still in it.
    reply_with('Ada schreibt weiter')
    expect(page).to have_css('#conversation-composer-error', text: I18n.t('services.actors.conversations.alone'))
    expect(find_by_id('conversation_reply').value).to eq('Ada schreibt weiter')
    expect(posts.size).to eq(4)
  end

  # The list is reached and a conversation opened with the keyboard alone.
  it 'opens a conversation from the list with the keyboard' do
    result = Actors::StartConversation.call(organisation: organisation, current_user: ben,
                                            params: { title: 'Rückfrage', body: 'Kurze Frage', recipient_ids: [ada.id] })
    expect(result).to be_success
    sign_in ada
    visit organisation_conversations_path(organisation)

    link = find("[data-conversation-row='#{result.resource.id}'] a")
    expect(link['aria-label']).to include('Rückfrage').and include(I18n.t('views.organisations.conversations.index.unread_label', count: 1))
    # The opener of the row writes the address. Until it is connected Turbo follows
    # the link into the frame of the lane itself, and the address stays the list's.
    wait_for_stimulus("[data-conversation-row='#{result.resource.id}'] a", 'list-row')
    link.send_keys(:enter)

    expect(page).to have_css('[data-conversation-name]', text: 'Rückfrage')
    expect(page).to have_field(I18n.t('views.organisations.conversations.composer.label'))
    expect(page).to have_css('#ticket_pane #conversation_reply:focus')
    # Enter opened it beside the list, as a click does: the address names it,
    # and the row it came from is still on the page.
    expect(page).to have_current_path(organisation_conversations_path(organisation, conversation: result.resource.id))
    expect(page).to have_css("[data-conversation-row='#{result.resource.id}'] a.selected-row")

    # Escape shuts the lane, and the focus goes back to the row it came from: the
    # keyboard goes on from there, not from the top of the page.
    page.send_keys(:escape)
    expect(page).to have_current_path(organisation_conversations_path(organisation))
    expect(page).to have_css("[data-conversation-row='#{result.resource.id}'] a:focus")
  end

  # The live signal: a message of somebody else appears in an open
  # conversation without a click, and what the reader was typing stays as it
  # was, with the caret where it stood. The stream carried a stamp; the page
  # asked for the message itself.
  describe 'while a conversation is open' do
    let(:cleo) { create(:user, first_name: 'Cleo', last_name: 'Dritt') }
    let!(:started) do
      create(:membership, user: cleo, organisation: organisation, role: role, active: true)
      Actors::StartConversation.call(organisation: organisation, current_user: ada,
                                     params: { title: 'Budget Nord', body: 'Guten Morgen', recipient_ids: [ben.id, cleo.id] }).resource
    end

    def post_by(author, body)
      result = Actors::PostToConversation.call(conversation: Conversation.find(started.id), params: { body: body },
                                               current_user: author)
      result.success? ? result.resource : raise(result.errors.to_s)
    end

    def read_mark_in(conversation, user) = Conversation.find(conversation.id).read_position_of(user)

    def draft_state
      page.evaluate_script(<<~JS)
        (() => {
          const field = document.getElementById('conversation_reply')
          return [field.value, document.activeElement === field, field.selectionStart, field.selectionEnd]
        })()
      JS
    end

    # Only the conversation's timeline, not the list beside it or read receipts.
    def live_loads
      page.evaluate_script(<<~JS)
        performance.getEntriesByType('resource').filter((entry) => {
          const url = new URL(entry.name)
          return url.pathname.endsWith('/timeline') && url.searchParams.get('live') === '1'
        }).map((entry) => entry.responseStatus)
      JS
    end

    # The reads this page has sent, each as what it said about itself: '1' for
    # the read of a post that arrived by itself, nil for the reader's own.
    def reads_sent
      page.evaluate_script(<<~JS)
        performance.getEntriesByType('resource').map((entry) => new URL(entry.name))
                   .filter((address) => address.pathname.endsWith('/read'))
                   .map((address) => address.searchParams.get('live'))
      JS
    end

    # A page asks once by itself when its stream connects. An example that
    # needs the page NOT to know of a post waits for that answer first.
    def wait_for_live_loads(count)
      page.document.synchronize(10) do
        live_loads.size >= count or raise Capybara::ExpectationNotMet, "#{live_loads.size} live loads, expected #{count}"
      end
    end

    # Measure before touching the field. WebDriver would scroll an off-screen
    # control into view on click and hide the regression.
    def expect_fixed_reply
      wait_until_still('#conversation_reply')
      at_top, at_bottom, distance, last_visible = page.evaluate_script(<<~JS)
        (() => {
          const first = document.querySelector('[data-conversation-name]')
          const last = document.querySelector('#conversation_posts > :last-child')
          const controls = ['#conversation_newer a', '#conversation_reply',
                            '[data-neo-translate-target="trigger"]', '#conversation-composer-hint']
          const positions = () => controls.map(selector => {
            const element = document.querySelector(selector)
            const box = element.getBoundingClientRect()
            const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)
            return element.contains(hit) ? box.top : null
          })
          first.scrollIntoView({ block: 'start' })
          const top = positions()
          const start = first.getBoundingClientRect().top
          last.scrollIntoView({ block: 'end' })
          return [top, positions(), start - first.getBoundingClientRect().top,
                  last.getBoundingClientRect().bottom <= top[0]]
        })()
      JS
      expect(at_top).to all(be_a(Numeric))
      expect(at_bottom).to eq(at_top)
      expect(distance).to be > 100
      expect(last_visible).to be(true)
    end

    it 'keeps the whole reply area in place while scrolling the lane' do
      post_by(cleo, 'Eine lange Nachricht. ' * 200)
      sign_in ben
      visit organisation_conversations_path(organisation)
      find("#conversation_row_#{started.id} a").click
      expect_fixed_reply
      page.scroll_to(find('[data-conversation-name]'), align: :top)
      reply_with('Danke für die Nachricht')
      expect(page).to have_css('#conversation_posts [data-conversation-post-body]', text: 'Danke für die Nachricht') { |body|
        body.evaluate_script(<<~JS)
          this.getBoundingClientRect().bottom <= document.getElementById('conversation_newer').getBoundingClientRect().top
        JS
      }
    end

    it 'refreshes the audience and untitled conversation name on a phone while preserving the draft' do
      started.update!(title: nil)
      guest = create(:user, first_name: 'Nina', last_name: 'Gast')
      invitation = create(:invitation, organisation: organisation, email: guest.email, conversation_only: true)
      create(:conversation_invitation, conversation: started, invitation: invitation)
      sign_in ben
      page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width: 390, height: 844, deviceScaleFactor: 1, mobile: true)
      visit organisation_conversation_path(organisation, started, viewport: 'mobile')
      wait_for_live_loads(1)
      expect(page).to have_no_css('[data-conversation-people]', text: 'Nina')
      find_by_id('conversation_reply').send_keys('Ein Entwurf')
      page.execute_script("document.getElementById('conversation_reply').setSelectionRange(3, 3)")

      expect(Actors::AcceptInvitation.call(invitation: invitation, current_user: guest)).to be_success

      expect(page).to have_css('[data-conversation-people]', text: 'Nina')
      expect(page).to have_css('[data-conversation-name]', text: 'Nina')
      expect(page).to have_css('[data-section-crumb]', text: 'Nina')
      expect(draft_state).to eq(['Ein Entwurf', true, 3, 3])
    ensure
      page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
    end

    it 'shows a new message without a click and keeps the draft and the caret' do
      sign_in ben
      visit organisation_conversation_path(organisation, started)
      wait_for_conversation_live
      expect(shown_texts).to eq(['Guten Morgen'])

      field = find_by_id('conversation_reply')
      field.send_keys('Ich schreibe gerade')
      page.execute_script("document.getElementById('conversation_reply').setSelectionRange(4, 4)")
      expect(draft_state).to eq(['Ich schreibe gerade', true, 4, 4])

      arrived = post_by(ada, 'Noch etwas von Ada')

      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 2)
      expect(shown_texts).to eq(['Guten Morgen', 'Noch etwas von Ada'])
      expect(page).to have_css('#conversation_live_notice a', text: I18n.t('views.organisations.conversations.show.arrived', count: 1))
      expect(draft_state).to eq(['Ich schreibe gerade', true, 4, 4])

      # The message stands on screen: the read is booked, and the line goes.
      # Nobody asked for that message, so the page says the read is its own:
      # it keeps no session alive (spec/requests/conversation_live_throttle_spec.rb).
      expect_said_shown(arrived)
      expect(page).to have_no_css('#conversation_live_notice a')
      expect(reads_sent.last).to eq('1')
      expect(read_mark_in(started, ben)).to eq(arrived.position)

      # The reply goes out with what the page shows now.
      field.send_keys([:end], ' und sende', :enter)
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 3)
      expect(shown_texts.last).to eq('Ich schreibe gerade und sende')
    end

    # The reader has scrolled up to older messages. Two messages arrive, a few
    # moments apart (two signals, two answers): the line counts both and leads
    # to the first, nothing is read while they stand below the fold, and the
    # line goes once the reader is down and the read is booked.
    it 'counts what arrives while the reader looks further up, and reads it only when it is seen' do
      Array.new(14) { |index| post_by(cleo, "Ältere Nachricht #{index + 1}: #{'ein langer Satz ' * 40}") }
      sign_in ben
      visit organisation_conversation_path(organisation, started)
      wait_for_conversation_live
      page.scroll_to(find('[data-conversation-name]'), align: :top)

      first = post_by(ada, 'Erste neue Nachricht')
      expect(page).to have_css('#conversation_live_notice a', text: I18n.t('views.organisations.conversations.show.arrived', count: 1))
      second = post_by(ada, 'Zweite neue Nachricht')
      expect(page).to have_css('#conversation_live_notice a', text: I18n.t('views.organisations.conversations.show.arrived', count: 2))
      expect(find('#conversation_live_notice a')[:href]).to end_with("#conversation_post_#{first.id}")
      expect(shown_texts.last(2)).to eq(['Erste neue Nachricht', 'Zweite neue Nachricht'])
      # The line is a pill in the middle of a strip as wide as the column. Only
      # the pill takes a click: what stands under the strip beside it can still
      # be clicked and selected.
      beside, on_pill = page.evaluate_script(<<~JS)
        (() => {
          const strip = document.getElementById('conversation_live_notice')
          const link = strip.querySelector('a')
          const band = strip.getBoundingClientRect()
          const pill = link.getBoundingClientRect()
          const middle = pill.top + pill.height / 2
          const hit = document.elementFromPoint(band.left + 4, middle)
          return [band.left + 4 < pill.left && hit !== null && !strip.contains(hit),
                  document.elementFromPoint(pill.left + pill.width / 2, middle) === link]
        })()
      JS
      expect(beside).to be(true)
      expect(on_pill).to be(true)
      # Below the fold, so the read controller has nothing to book.
      expect(page.evaluate_script(<<~JS)).to be(true)
        document.getElementById('conversation_post_#{second.id}').getBoundingClientRect().top > window.innerHeight
      JS
      expect(read_mark_in(started, ben)).to be < first.position

      find('#conversation_live_notice a').click
      expect_said_shown(second)
      expect(page).to have_no_css('#conversation_live_notice a')
      expect(read_mark_in(started, ben)).to eq(second.position)
    end

    # A click on "Neue Nachrichten laden" is the reader's own. Turbo renders its
    # answer; the conversation-live controller takes the append and puts the
    # posts in by position, and the reply field names the newest of them as
    # shown. The stream is silent here, so the click is what brings them.
    it 'loads what came since on a click, in the order of the conversation, and names it as shown' do
      sign_in ben
      visit organisation_conversation_path(organisation, started)
      wait_for_live_loads(1)
      allow(Conversations::LiveSignal).to receive(:call)
      post_by(cleo, 'Zweite Nachricht')
      newest = post_by(ada, 'Dritte Nachricht')
      expect(shown_texts).to eq(['Guten Morgen'])

      click_link I18n.t('views.organisations.conversations.show.newer')

      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 3)
      expect(shown_texts).to eq(['Guten Morgen', 'Zweite Nachricht', 'Dritte Nachricht'])
      expect(find('#conversation_composer input[name="seen_up_to"]', visible: :all).value).to eq(newest.id)
      expect(find_by_id('conversation_after', visible: :all).value).to eq(newest.position.to_s)
      # What the reader asked for is no news to them: the line stays empty.
      expect(page).to have_no_css('#conversation_live_notice a')
      expect(live_loads.size).to eq(1)
      # And the read of it is theirs: they asked, so they are there.
      expect_said_shown(newest)
      expect(reads_sent.last).to be_nil

      # The reply continues from there.
      reply_with('Danke euch')
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 4)
      expect(shown_texts.last).to eq('Danke euch')
      expect(read_mark_in(started, ben)).to be >= newest.position
    end

    # The date stands on a line above the first post of each day, and the
    # posts show the clock. Every answer draws that line at its own first
    # post, because it cannot know what stands on the page; the page takes
    # back the one a neighbour already says (conversation-days). Without that
    # a reply would repeat today's date, and older posts loaded on top would
    # leave the date standing in the middle of their day.
    it 'keeps the date once per day, whichever answer brings the posts' do
      stub_const('Conversations::Timeline::DEFAULT_LIMIT', 2)
      early = ben.time_zone.local(2026, 3, 4, 9, 5) # the page shows Ben's zone (ReaderTimeZone)
      post_by(ben, 'Am selben Tag')
      post_by(cleo, 'Am Tag darauf')
      ConversationPost.where(conversation_id: started.id).in_order.zip([early, early + 2.hours, early + 1.day])
                      .each { |post, moment| post.update_columns(created_at: moment) }
      first_day = I18n.l(early.to_date)
      second_day = I18n.l(early.to_date + 1)
      today = I18n.l(ben.time_zone.today)

      # Each post in the order of the page: the words of its day line where
      # one shows, then the text. Read in one step, as shown_texts is.
      shown_days = lambda do
        page.evaluate_script(<<~JS)
          Array.from(document.querySelectorAll('#conversation_posts [data-conversation-post]')).map((post) => {
            const line = post.querySelector('[data-conversation-day-line]')
            return [line.offsetParent === null ? null : line.innerText.trim(),
                    post.querySelector('[data-conversation-post-body]').innerText.trim()]
          })
        JS
      end

      sign_in ben
      visit organisation_conversation_path(organisation, started)
      wait_for_stimulus('[data-controller~="conversation-days"]', 'conversation-days')
      wait_for_live_loads(1)

      # The newest page: two posts of two days.
      expect(shown_days.call).to eq([[first_day, 'Am selben Tag'], [second_day, 'Am Tag darauf']])
      expect(page).to have_css('#conversation_posts time', text: '11:05', exact_text: true)

      # Older posts on top: the day now opens above the first of them.
      click_link I18n.t('views.organisations.conversations.show.older')
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 3)
      expect(shown_days.call).to eq([[first_day, 'Guten Morgen'], [nil, 'Am selben Tag'], [second_day, 'Am Tag darauf']])

      # A reply opens today, and the next one stands below the same line.
      reply_with('Erste von heute')
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 4)
      reply_with('Zweite von heute')
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 5)
      expect(shown_days.call.last(2)).to eq([[today, 'Erste von heute'], [nil, 'Zweite von heute']])

      # So does a post that arrives by itself.
      post_by(ada, 'Dritte von heute')
      expect(page).to have_css('#conversation_posts [data-conversation-post]', count: 6)
      expect(shown_days.call.last(3).map(&:first)).to eq([today, nil, nil])
    end

    # The session ended while the page was open (a sign-out on another host).
    # The channel passes no signal on to it any more (it asks the session and
    # the read rule for every signal), so the page learns nothing of the post.
    # When it asks by itself (the tab is looked at again), it asks once, as a
    # script, is answered 401 instead of being sent to the sign-in page, draws
    # nothing and does not ask again.
    it 'hears no signal once the session has ended, and asks once and stays quiet when looked at again' do
      sign_in ben
      visit organisation_conversation_path(organisation, started)
      wait_for_live_loads(1)
      stamp = find_by_id(Conversations::LiveSignal::SIGNAL_ID, visible: :all)['data-stamp']

      ben.increment!(:session_version)
      post_by(ada, 'Nach dem Abmelden')

      # A signal that reached the page would have been drawn and asked about by now.
      sleep 1.5
      expect(find_by_id(Conversations::LiveSignal::SIGNAL_ID, visible: :all)['data-stamp']).to eq(stamp)
      expect(live_loads.size).to eq(1)

      page.execute_script('document.dispatchEvent(new Event("visibilitychange"))')
      wait_for_live_loads(2)
      expect(live_loads.last).to eq(401)
      # Two pauses of a retry would have passed by now (1 s, then 2 s).
      sleep 3.5
      expect(live_loads.size).to eq(2)
      expect(shown_texts).to eq(['Guten Morgen'])
    end

    # On a phone the bottom bar of the shell is pinned to the foot of the
    # window, above everything else. The line stands above it: behind it,
    # nobody saw it and nobody could tap it, in exactly the case it is for.
    # A tap leads to the first new message, below the head that is pinned to
    # the top of the window, and leaves the address alone: as a plain link the
    # message landed under that head, and Back only scrolled.
    it 'shows the line above the bottom bar on a phone, and a tap leads to the first new message below the fixed head' do
      Array.new(14) { |index| post_by(cleo, "Ältere Nachricht #{index + 1}: #{'ein langer Satz ' * 40}") }
      sign_in ben
      page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width: 390, height: 844, deviceScaleFactor: 1, mobile: true)
      visit organisation_conversation_path(organisation, started, viewport: 'mobile')
      expect(page).to have_css('.mobile-bottom-bar')
      wait_for_live_loads(1)
      expect_fixed_reply
      page.scroll_to(find('[data-conversation-name]'), align: :top)

      first = post_by(ada, 'Erste neue Nachricht')
      expect(page).to have_css('#conversation_live_notice a', text: I18n.t('views.organisations.conversations.show.arrived', count: 1))

      line, bar, on_top = page.evaluate_script(<<~JS)
        (() => {
          const link = document.querySelector('#conversation_live_notice a')
          const box = link.getBoundingClientRect()
          const bar = document.querySelector('.mobile-bottom-bar').getBoundingClientRect()
          const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)
          return [box.bottom, bar.top, hit === link]
        })()
      JS
      expect(line).to be <= bar
      expect(on_top).to be(true)

      # More than a window of messages behind the first, so a jump can put it
      # anywhere, the very top of the window included.
      3.times { |index| post_by(cleo, "Noch eine #{index + 1}: #{'ein langer Satz ' * 60}") }
      expect(page).to have_css('#conversation_live_notice a', text: I18n.t('views.organisations.conversations.show.arrived', count: 4))
      address_before, entries_before = page.evaluate_script('[location.href, history.length]')

      find('#conversation_live_notice a').click

      top, head_bottom = page.document.synchronize(5) do
        top, head_bottom = page.evaluate_script(<<~JS)
          [document.getElementById('conversation_post_#{first.id}').getBoundingClientRect().top,
           document.querySelector('.mobile-page-head').getBoundingClientRect().bottom]
        JS
        top < 400 or raise Capybara::ExpectationNotMet, "the first new message stands at #{top}"
        [top, head_bottom]
      end
      expect(head_bottom).to be > 40
      expect(top).to be >= head_bottom
      expect(top).to be < head_bottom + 40
      # No entry in the history, no hash: Back still leaves the conversation.
      expect(page.evaluate_script('[location.href, history.length]')).to eq([address_before, entries_before])
    ensure
      page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
    end

    # The tab is looked at again (visibilitychange): the page asks once,
    # whatever the stamps say (conversation-live#lookedAt). Somebody who no
    # longer reads the conversation hears no signal (Conversations::LiveChannel
    # stops the stream), so this is how such a page asks next.
    def look_at_the_tab_again
      page.execute_script('document.dispatchEvent(new Event("visibilitychange"))')
    end

    # The membership is deactivated while the page listens. The channel passes
    # no signal on to them any more; the page's next question (here: the tab is
    # looked at again) is answered with the way to the organisation picker (in
    # front of every controller of an organisation), which is no 404: until
    # 2026-11-30 the page took a redirect for "no answer" and stayed, with its
    # messages, its reply field and its stream.
    # Until 2026-12-03 the example waited for the page to leave by itself. It
    # did only when the question the page asks once its stream connects came in
    # after the deactivation, and a slow runner turned it red.
    it 'leaves the page of a member who was deactivated, and never shows them the next message' do
      sign_in ben
      visit organisation_conversation_path(organisation, started)
      wait_for_conversation_live
      expect(shown_texts).to eq(['Guten Morgen'])

      Membership.where(user_id: ben.id, organisation_id: organisation.id).update_all(active: false)
      post_by(ada, 'Nur noch fuer Cleo')
      look_at_the_tab_again

      expect(page).to have_no_css('#conversation_posts', wait: 10)
      expect(page).to have_current_path(select_organisation_path)
      expect(page).to have_no_css('#conversation_reply')
      expect(page).to have_no_text('Guten Morgen')
      expect(page).to have_no_text('Nur noch fuer Cleo')
    end

    # The participation ends while the page listens. The channel passes no
    # signal on to them any more; the page's next question (the tab is looked
    # at again) is answered with the 404 of a conversation that is not there,
    # and the page leaves. The message is never drawn. (The same race as above
    # until 2026-12-03.)
    it 'leaves the page of somebody whose participation ended, and never shows them the next message' do
      sign_in ben
      visit organisation_conversation_path(organisation, started)
      wait_for_conversation_live
      expect(shown_texts).to eq(['Guten Morgen'])

      ConversationParticipant.where(conversation_id: started.id, user_id: ben.id).delete_all
      post_by(ada, 'Nur noch fuer Cleo')
      look_at_the_tab_again

      expect(page).to have_no_css('#conversation_reply', wait: 10)
      expect(page).to have_no_css('#conversation_posts')
      expect(page).to have_no_text('Nur noch fuer Cleo')
    end
  end

  # Below 1024 px the list has no lane: it stands alone under the fixed head of
  # the phone shell, which names the page once, and a row and the "+" each lead
  # to a page of their own.
  describe 'the list on a phone' do
    let!(:started) do
      result = Actors::StartConversation.call(organisation: organisation, current_user: ada,
                                              params: { title: 'Budget Nord', body: 'Guten Morgen Ben', recipient_ids: [ben.id] })
      expect(result).to be_success
      result.resource
    end

    before do
      page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width: 390, height: 844,
                                                                            deviceScaleFactor: 1, mobile: true)
    end

    # The browser outlives the example: without this every later spec runs on a phone.
    after do
      page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
      page.driver.browser.execute_cdp('Emulation.setTouchEmulationEnabled', enabled: false)
    end

    it 'opens a direct link without a viewport on the phone page' do
      sign_in ben
      visit organisation_conversation_path(organisation, started)

      expect(page).to have_current_path(organisation_conversation_path(organisation, started, viewport: 'mobile'))
      expect(page).to have_css('.conversation-page [data-conversation-name]', text: 'Budget Nord')
      expect(page).to have_no_css('#ticket_pane', visible: :all)
    end

    it 'is the list alone under the fixed head, and a row and the "+" lead to pages of their own' do
      title = I18n.t('views.organisations.conversations.index.title')
      sign_in ben

      # The address of the desk: the page finds out by itself that it stands on a phone.
      visit organisation_conversations_path(organisation)

      expect(page).to have_current_path(organisation_conversations_path(organisation, viewport: 'mobile'))
      expect(page).to have_css('.mobile-heading h1', exact_text: title)
      expect(all('h1').map { |heading| heading.text.squish }).to eq([title])
      expect(page).to have_no_css('#ticket_pane', visible: :all)
      expect(page).to have_css('a[data-conversation-new]', visible: true, count: 1)

      # A row names the conversation and its last message, and leads to its page.
      row = find("#conversation_row_#{started.id} a")
      expect(row).to have_text('Budget Nord').and have_text('Ada Autorin: Guten Morgen Ben')
      row.click

      expect(page).to have_current_path(organisation_conversation_path(organisation, started), ignore_query: true)
      expect(page).to have_css('[data-conversation-name]', text: 'Budget Nord')
      expect(page).to have_no_css('#conversation_reply:focus')
      expect(shown_texts).to eq(['Guten Morgen Ben'])

      # The "+" leads to the page of the form.
      visit organisation_conversations_path(organisation, viewport: 'mobile')
      find('a[data-conversation-new]').click

      expect(page).to have_current_path(new_organisation_conversation_path(organisation), ignore_query: true)
      expect(page).to have_field(I18n.t('views.organisations.conversations.new.body'))
    end
  end

  # The list with its lane, at desktop width (below 1024 px there is no lane).
  describe 'the list with its lane' do
    let(:project) { create(:project, organisation: organisation) }
    let(:question) { I18n.t('views.organisations.notifications.pane.discard_draft') }

    def start(author, recipient, title:, body:)
      result = Actors::StartConversation.call(organisation: organisation, current_user: author,
                                              params: { title: title, body: body, recipient_ids: [recipient.id] })
      result.success? ? result.resource : raise(result.errors.to_s)
    end

    def list_path(**lane) = organisation_conversations_path(organisation, **lane)
    def row(conversation) = "#conversation_row_#{conversation.id}"
    def lane_title = '#ticket_pane #ticket_display_frame [data-lane-title]'
    def inbox_row(user, conversation) = Notification.find_by!(recipient_id: user.id, notifiable_type: 'Conversation', notifiable_id: conversation.id)

    # The number a row of the sidebar shows, as text: "" while it shows none.
    def sidebar_count(frame)
      page.evaluate_script(<<~JS)
        (() => {
          const pill = document.querySelector('#sidebar turbo-frame##{frame} [data-unread-marker="count"]')
          return pill && !pill.classList.contains('hidden') ? pill.textContent.trim() : ''
        })()
      JS
    end

    def expect_sidebar_counts(notifications:, messages:)
      page.document.synchronize(10) do
        shown = [sidebar_count('nav_notifications_count'), sidebar_count('nav_messages_count')]
        shown == [notifications, messages] or raise Capybara::ExpectationNotMet, "the sidebar shows #{shown.inspect}"
      end
    end

    def open_row(conversation)
      wait_for_stimulus("#{row(conversation)} a", 'list-row')
      find("#{row(conversation)} a").click
    end

    it 'opens a shared phone link on desktop and leaves the participants panel behind on close' do
      first = start(ada, ben, title: 'Budget Nord', body: 'Guten Morgen Ben')
      second = start(ada, ben, title: 'Zweite Sache', body: 'Noch etwas')
      sign_in ben
      visit organisation_conversation_path(organisation, first, viewport: 'mobile', people: 1)

      expect(page).to have_current_path(list_path(conversation: first.id, people: 1))
      expect(page).to have_css('#ticket_pane [data-conversation-people-panel]')
      expect(page).to have_no_css('#conversation_reply:focus')
      expect(page).to have_no_css('#ticket_pane a.inbox-lane-actions__open', visible: :all)
      find('#ticket_pane [data-lane-close]').click
      expect(page).to have_current_path(list_path)

      open_row(second)
      expect(page).to have_css(lane_title, text: 'Zweite Sache')
      expect(page).to have_no_css('#ticket_pane [data-conversation-people-panel]')
    end

    it 'opens a conversation beside the list, and the row and the count at "Nachrichten" follow the read' do
      first = start(ada, ben, title: 'Budget Nord', body: 'Guten Morgen Ben')
      second = start(ada, ben, title: 'Zweite Sache', body: 'Noch etwas')
      unread_ticket_rows(recipient: ben, project: project, count: 2)
      sign_in ben
      visit list_path

      # On arrival the lane is shut and both conversations are unread.
      expect(page).to have_css('.conversations-page .layout.hide-content')
      expect(page).to have_css("#{row(first)}[data-unread] [data-conversation-dot]")
      expect(page).to have_css("#{row(first)} [data-conversation-unread]", text: I18n.t('views.organisations.conversations.index.unread', count: 1))
      expect(page).to have_css("#{row(first)} [data-conversation-last]", text: 'Ada Autorin: Guten Morgen Ben')
      expect_sidebar_counts(notifications: '2', messages: '2')

      open_row(first)

      # The conversation stands beside the list, and the address names it.
      expect(page).to have_css(lane_title, text: 'Budget Nord')
      expect(page).to have_css('.conversations-page .layout.show-content')
      expect(page).to have_current_path(list_path(conversation: first.id))
      expect(page).to have_css("#{row(first)} a.selected-row")
      expect(page).to have_css(row(second))
      expect(shown_texts).to eq(['Guten Morgen Ben'])

      # Once the message stood on screen the read is booked: the dot and the count of
      # the row go, the row stays the open one, and "Nachrichten" counts one
      # conversation less. Nothing of this needed a reload; "Mitteilungen" stays.
      expect(page).to have_no_css("#{row(first)} [data-conversation-unread]", wait: 10)
      expect(page).to have_no_css("#{row(first)} [data-conversation-dot]")
      expect(page).to have_no_css("#{row(first)}[data-unread]")
      expect(page).to have_css("#{row(first)} a.selected-row")
      expect(page).to have_css("#{row(second)}[data-unread] [data-conversation-dot]")
      expect_sidebar_counts(notifications: '2', messages: '1')
      expect(inbox_row(ben, first).state).to eq('read')
      expect(inbox_row(ben, second).state).to eq('queued')
      expect(page).to have_css(lane_title, text: 'Budget Nord')
      expect(page).to have_current_path(list_path(conversation: first.id))

      # A reload draws the same: the address is the state of the page.
      visit page.current_url
      expect(page).to have_css(lane_title, text: 'Budget Nord')
      expect(page).to have_css("#{row(first)} a.selected-row")
      expect(page).to have_no_css("#{row(first)} [data-conversation-unread]")
    end

    it 'starts a conversation from the "+" in the lane, and the list shows it open with its row' do
      earlier = start(ben, ada, title: 'Rückfrage', body: 'Kurze Frage')
      sign_in ada
      visit list_path
      expect(page).to have_css(row(earlier))
      expect(page).to have_css('.conversations-page .people-head a[data-conversation-new]', count: 1)

      wait_for_stimulus('a[data-conversation-new]', 'lane-link')
      find('a[data-conversation-new]').click

      # The form stands in the lane beside the list, the address names it, and the
      # message field has the focus.
      expect(page).to have_css('#ticket_pane #new_conversation_form')
      expect(page).to have_current_path(list_path(new: 'conversation'))
      expect(page).to have_css(row(earlier))
      expect(page).to have_css('#conversation_body:focus')

      # A form without a recipient is refused: it is drawn again in the lane with its
      # text and why, beside the list.
      find_by_id('conversation_body').set('Aus der Liste geschrieben')
      find('#new_conversation_form button[type="submit"]').click
      expect(page).to have_css('#ticket_pane #conversation-form-error')
      expect(find_by_id('conversation_body').value).to eq('Aus der Liste geschrieben')
      expect(page).to have_css(row(earlier))
      expect(Conversation.count).to eq(1)

      pick_person(ben)
      find_by_id('conversation_title').set('Neues Thema')
      find('#new_conversation_form button[type="submit"]').click

      # Sent: no question about the text, the new conversation is open in the lane and
      # is the first row of the list, without a reload by hand.
      expect(page).to have_css(lane_title, text: 'Neues Thema', wait: 10)
      created = Conversation.find_by!(title: 'Neues Thema')
      expect(page).to have_current_path(list_path(conversation: created.id))
      expect(page).to have_css("#{row(created)} a.selected-row")
      expect(page).to have_css("#{row(created)} [data-conversation-last]",
                               text: "#{I18n.t('views.organisations.conversations.shared.you')}: Aus der Liste geschrieben")
      expect(page.all('[data-conversation-row]').map { |each_row| each_row['data-conversation-row'] }).to eq([created.id, earlier.id])
      expect(shown_texts).to eq(['Aus der Liste geschrieben'])
      expect(page).to have_no_css('#new_conversation_form')
    end

    it 'asks before another row or the "+" replaces typed text: "no" keeps lane and text, "yes" moves on' do
      first = start(ada, ben, title: 'Messestand', body: 'Wer baut am Montag auf?')
      second = start(ada, ben, title: 'Katalog', body: 'Die Druckdaten sind da.')
      sign_in ben
      visit list_path
      open_row(first)
      expect(page).to have_css(lane_title, text: 'Messestand')
      expect(page).to have_css('#ticket_pane #conversation_reply:focus')
      page.send_keys('Ein halber Gedanke')
      expect(find_by_id('conversation_reply').value).to eq('Ein halber Gedanke')

      # Another row: the question is asked, in the words of the page.
      expect(dismiss_confirm { find("#{row(second)} a").click }).to eq(question)

      # "No": the lane, the text and the address stay; the other row is not opened.
      expect(page).to have_css(lane_title, text: 'Messestand')
      expect(find_by_id('conversation_reply').value).to eq('Ein halber Gedanke')
      expect(page).to have_current_path(list_path(conversation: first.id))
      expect(page).to have_css("#{row(first)} a.selected-row")
      expect(page).to have_no_css("#{row(second)} a.selected-row")

      # The "+" would replace the lane as well, and so would the way out of it.
      expect(dismiss_confirm { find('a[data-conversation-new]').click }).to eq(question)
      expect(page).to have_no_css('#new_conversation_form')
      expect(dismiss_confirm { find('#ticket_pane [data-lane-close]').click }).to eq(question)
      expect(page).to have_css(lane_title, text: 'Messestand')
      expect(find_by_id('conversation_reply').value).to eq('Ein halber Gedanke')

      # "Yes": the other row opens, and its reply field is empty.
      accept_confirm(question) { find("#{row(second)} a").click }
      expect(page).to have_css(lane_title, text: 'Katalog')
      expect(page).to have_no_css(lane_title, text: 'Messestand')
      expect(page).to have_current_path(list_path(conversation: second.id))
      expect(page).to have_css("#{row(second)} a.selected-row")
      expect(page).to have_no_css("#{row(first)} a.selected-row")
      expect(page).to have_css('#ticket_pane #conversation_reply:focus')
      expect(find_by_id('conversation_reply').value).to eq('')

      # The way out shuts the lane and takes the conversation out of the address.
      find('#ticket_pane [data-lane-close]').click
      expect(page).to have_css('.conversations-page .layout.hide-content')
      expect(page).to have_current_path(list_path)
      expect(page).to have_no_css('.selected-row')
    end
  end
end
