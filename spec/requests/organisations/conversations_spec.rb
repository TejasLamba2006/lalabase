# frozen_string_literal: true

require 'rails_helper'

# What:  the pages of the conversations of one organisation: the list, one
#        conversation with its pages of posts, the form that starts one, the
#        reply, the read of what a page showed, and the way from the inbox.
# Why:   these are the first doors to the conversation tables. Pinned for each:
#        * who reads is Conversation.visible_to alone: a participant gets the
#          conversation, an account admin who does not take part and a member
#          with every right on the labelled project get the 404 of a
#          conversation that does not exist;
#        * a read is booked only for the post a page names, never by opening
#          a page or the address of a notification;
#        * a page that was open when the access went writes nothing afterwards.
# How:   requests of signed-in people, each refusal beside the same request of
#        somebody who gets through.
RSpec.describe 'Conversations of an organisation', :ci_guard, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:other_organisation) { create(:organisation, name: 'Süd GmbH') }
  let(:admin_role) { in_org { create(:admin_role, organisation: organisation) } }
  let(:member_role) { in_org { create(:role, organisation: organisation) } }
  let(:project) { in_org { create(:project, organisation: organisation, name: 'Relaunch-Zebra') } }
  let(:other_project) { in_org { create(:project, organisation: organisation, name: 'Intern-Okapi') } }

  # An account admin who starts the conversation.
  let(:ada) { person('Ada', 'Autorin', admin_role) }
  # A member of the project, who takes part.
  let(:ben) { person('Ben', 'Leser', member_role, projects: [project]) }
  # A member of another project: Ben does not see her among the members.
  let(:cleo) { person('Cleo', 'Fremd', member_role, projects: [other_project]) }
  # An account admin who does not take part.
  let(:dora) { person('Dora', 'Admin', admin_role) }
  # Every right on the labelled project, and no part in the conversation.
  let(:finn) { person('Finn', 'Projekt', member_role, projects: [project]) }

  let(:title) { 'Budget-Giraffe' }
  let(:first_text) { 'Vertraulich-Okapi: das Angebot steht.' }
  let!(:conversation) do
    Prosopite.pause do
      [ada, ben, cleo, dora, finn]
      in_org do
        result = Actors::StartConversation.call(
          organisation: organisation, current_user: ada,
          params: { title: title, body: first_text, recipient_ids: [ben.id], project_id: project.id }
        )
        result.success? ? result.resource : raise(result.errors.to_s)
      end
    end
  end

  before { Prosopite.pause } # the layout's render path repeats reads that are not this page's
  after do
    Prosopite.resume
    travel_back
    ActsAsTenant.current_tenant = nil
  end

  def in_org(org = organisation, &) = ActsAsTenant.with_tenant(org, &)

  def person(first_name, last_name, role, projects: [])
    user = create(:user, first_name: first_name, last_name: last_name)
    in_org do
      create(:membership, user: user, organisation: organisation, role: role, active: true)
      projects.each do |each_project|
        create(:project_permission, user: user, project: each_project, tickets_access: 'read_write',
                                    notes_access: 'read_write', documents_access: 'read_write')
      end
    end
    user
  end

  def as(user)
    sign_in user
    self
  end

  def write(author, body, seen_up_to: nil)
    in_org do
      result = Actors::PostToConversation.call(conversation: Conversation.find(conversation.id), params: { body: body },
                                               current_user: author, seen_up_to: seen_up_to)
      result.success? ? result.resource : raise(result.errors.to_s)
    end
  end

  def posts = in_org { ConversationPost.where(conversation_id: conversation.id).in_order.to_a }
  def read_mark(user) = in_org { Conversation.find(conversation.id).read_position_of(user) }
  def row_of(user) = in_org { Notification.find_by(recipient_id: user.id, notifiable_type: 'Conversation', notifiable_id: conversation.id) }
  def page = Nokogiri::HTML(response.body)
  def stream_headers = { 'Accept' => 'text/vnd.turbo-stream.html' }

  def conversation_path(**query) = organisation_conversation_path(organisation, conversation, **query)
  def conversation_frame_path = conversation_path(frame: 'content')

  def written
    in_org { [Conversation.count, ConversationPost.count, ConversationParticipant.sum(:last_read_position), Notification.unread.count] }
  end

  describe 'the list' do
    def rows = page.css('[data-conversation-row]').pluck('data-conversation-row')

    it 'shows a participant their conversations, with the count of what they were not shown' do
      write(ada, 'Zweite Nachricht')

      as(ben).get organisation_conversations_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(rows).to eq([conversation.id])
      row = page.at_css("[data-conversation-row='#{conversation.id}']")
      expect(row.text).to include(title).and include('Ada Autorin')
      expect(row.at_css('[data-conversation-unread]').text).to eq(I18n.t('views.organisations.conversations.index.unread', count: 2))
      # The row names the list with the conversation open in its lane, not the page of the conversation.
      expect(row.at_css('a')['href']).to eq(organisation_conversations_path(organisation, conversation: conversation.id))
    end

    it 'counts nothing for the author of the messages' do
      as(ada).get organisation_conversations_path(organisation)

      expect(rows).to eq([conversation.id])
      expect(page.at_css('[data-conversation-unread]')).to be_nil
    end

    it 'shows nothing to an account admin who does not take part, nor to a member with rights on the labelled project' do
      [dora, finn].each do |outsider|
        as(outsider).get organisation_conversations_path(organisation)

        expect(response).to have_http_status(:ok)
        expect(rows).to eq([])
        expect(response.body).not_to include(title)
        expect(response.body).not_to include(conversation.id)
        expect(response.body).to include(I18n.t('views.organisations.conversations.index.empty_title'))
      end
    end

    it 'names a conversation without a title by the others in it' do
      in_org { Conversation.find(conversation.id).update!(title: nil) }

      as(ben).get organisation_conversations_path(organisation)

      expect(page.at_css("[data-conversation-row='#{conversation.id}'] .people-row__name").text).to eq('Ada Autorin')
    end

    it 'orders by the newest post' do
      second = Prosopite.pause do
        in_org do
          Actors::StartConversation.call(organisation: organisation, current_user: ada,
                                         params: { title: 'Zweite', body: 'Hallo', recipient_ids: [ben.id] }).resource
        end
      end
      travel_to(1.minute.from_now) { write(ada, 'Neuer in der ersten') }

      as(ben).get organisation_conversations_path(organisation)

      expect(rows).to eq([conversation.id, second.id])
    end
  end

  # The pages read per page, not per row: the people of every conversation of
  # the list come with it, the authors and the texts of the posts with the page.
  describe 'the reads of the two pages' do
    def statements(path)
      as(ben).get path # caches of a first request
      capture_sql { as(ben).get path }.size
    end

    it 'reads the list with the same number of statements for one conversation and for six' do
      few = statements(organisation_conversations_path(organisation))
      Prosopite.pause do
        in_org do
          5.times do |index|
            Actors::StartConversation.call(organisation: organisation, current_user: ada,
                                           params: { title: "Thema #{index}", body: 'Hallo', recipient_ids: [ben.id, finn.id] })
          end
        end
      end

      expect(statements(organisation_conversations_path(organisation))).to eq(few)
      expect(page.css('[data-conversation-row]').size).to eq(6)
    end

    it 'reads a conversation with the same number of statements for one post and for seven' do
      few = statements(conversation_frame_path)
      6.times { |index| write(index.even? ? ben : ada, "Nachricht #{index}") }

      expect(statements(conversation_frame_path)).to eq(few)
      expect(page.css('[data-conversation-post]').size).to eq(7)
    end
  end

  # The place has the shape of a list with a lane: the list on the left, a conversation
  # or the form that starts one in the lane beside it. The address names what the lane
  # shows (?conversation=<id>, ?new=conversation), and the lane's frame asks that same
  # address for the lane alone.
  describe 'the list with its lane' do
    def list_path(**query) = organisation_conversations_path(organisation, **query)
    def wrapper = page.at_css('.conversations-page')
    def lane = page.at_css('turbo-frame#ticket_pane')
    def lane_alone(id) = get(list_path(conversation: id), headers: { 'Turbo-Frame' => 'ticket_pane' })
    def classes(node) = node['class'].to_s.split

    it 'draws the list beside a lane that is shut on arrival, at the full width' do
      as(ben).get list_path

      expect(response).to have_http_status(:ok)
      expect(wrapper['data-controller'].split).to include('layout-toggle', 'index-page', 'lane-draft-guard')
      expect(classes(wrapper)).to include('labor-layout-view')
      expect(classes(wrapper)).not_to include('show-content')
      expect(classes(wrapper.at_css('.layout'))).to include('layout--lane', 'hide-content')
      expect(classes(wrapper.at_css('.layout'))).not_to include('show-content')
      expect(wrapper.at_css('.column.list ul[data-conversation-list]')).to be_present
      expect(wrapper.at_css('.column.content turbo-frame#ticket_pane')).to be_present
      expect(lane.at_css('.inbox-lane-content')).to be_nil
      expect(lane.text).to include(I18n.t('views.organisations.conversations.lane.empty_title'))
      expect(wrapper.to_html).not_to include('width-capped')
      expect(page.css('.width-capped, .width-capped--wide')).to be_empty
    end

    it 'opens the conversation an address names in the lane, and marks its row' do
      as(ben).get list_path(conversation: conversation.id)

      expect(response).to have_http_status(:ok)
      expect(classes(wrapper)).to include('show-content')
      expect(classes(wrapper.at_css('.layout'))).to include('show-content')
      expect(classes(wrapper.at_css('.layout'))).not_to include('hide-content')
      frame = lane.at_css('.inbox-lane-content turbo-frame#ticket_display_frame')
      expect(frame['src']).to eq(conversation_path(frame: 'content', frame_id: 'ticket_display_frame'))
      expect(frame.at_css('noscript a')['href']).to eq(conversation_path(viewport: 'mobile'))
      expect(lane.at_css("a[href='#{conversation_path}']")).to be_nil
      expect(lane.at_css('[data-lane-close]')).to be_present
      expect(classes(page.at_css("#conversation_row_#{conversation.id} a"))).to include('selected-row')
      # Opening the lane reads nothing: the conversation's own page books what it showed.
      expect(row_of(ben)).to have_attributes(state: 'queued', read_at: nil)
    end

    it 'names the organisation in the head without a full-view link or notification actions' do
      as(ben).get list_path(conversation: conversation.id)

      expect(response).to have_http_status(:ok)
      expect(controller.instance_variable_get(:@pane_state)).to eq(:kind)
      expect(lane.at_css('.inbox-lane-head__project').text.strip).to eq('Nord GmbH')
      expect(lane.at_css('a.inbox-lane-actions__open')).to be_nil
      expect(lane.at_css('#inbox_pane_status_pills')).to be_nil
      expect(lane.at_css('[data-controller~="pane-mark-read-delay"]')).to be_nil
      expect(lane.at_css('.inbox-new-activity')).to be_nil
    end

    it 'answers the frame of the lane with the lane alone' do
      sign_in ben
      lane_alone(conversation.id)

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('<html')
      answer = Nokogiri::HTML(response.body)
      expect(answer.at_css('turbo-frame#ticket_pane turbo-frame#ticket_display_frame')['src'])
        .to eq(conversation_path(frame: 'content', frame_id: 'ticket_display_frame'))
      expect(answer.at_css('[data-conversation-list]')).to be_nil
    end

    # One answer for an id that names nothing the reader reads here: an unknown id, a
    # conversation they do not take part in, one of another organisation (which they do
    # read there) and a malformed id. Never a 403, never a title.
    it 'answers a conversation the reader does not read, one of another organisation and a malformed id like an unknown id' do
      foreign = in_org(other_organisation) do
        create(:conversation, organisation: other_organisation, creator: dora, title: 'Fremd-Tapir').tap do |created|
          take_part_in(created, dora)
          create(:conversation_post, conversation: created, organisation: other_organisation, user: dora)
        end
      end
      unknown = SecureRandom.uuid
      whole_page = lambda do |id|
        as(dora).get list_path(conversation: id)
        [response.status, classes(wrapper), lane.to_html.gsub(id, 'ID'), page.css('.selected-row').size]
      end
      frame_alone = lambda do |id|
        sign_in dora
        lane_alone(id)
        [response.status, response.body.gsub(id, 'ID')]
      end

      expected_page = whole_page.call(unknown)
      expected_frame = frame_alone.call(unknown)
      expect(expected_page.first).to eq(200)
      expect(expected_page[1]).to include('show-content')
      expect(expected_page[2]).to include(I18n.t('views.organisations.conversations.lane.missing_title'))
      expect(expected_page.last).to eq(0)
      expect(expected_frame.first).to eq(200)
      expect(expected_frame.last).to include(I18n.t('views.organisations.conversations.lane.missing_title'))

      [conversation.id, foreign.id, 'abc', "#{unknown}x"].each do |id|
        expect(whole_page.call(id)).to eq(expected_page), "the page for #{id} differs"
        expect(response.body).not_to include(title)
        expect(response.body).not_to include('Fremd-Tapir')
        expect(frame_alone.call(id)).to eq(expected_frame), "the lane for #{id} differs"
      end

      # The same addresses for the people who read them: the lane holds the conversation,
      # and its title stands on the page.
      as(ben).get list_path(conversation: conversation.id)
      expect(lane.at_css('turbo-frame#ticket_display_frame')).to be_present
      expect(response.body).to include(title)
      as(dora).get organisation_conversations_path(other_organisation, conversation: foreign.id)
      expect(lane.at_css('turbo-frame#ticket_display_frame')).to be_present
      expect(response.body).to include('Fremd-Tapir')
    end

    it 'takes a parameter that is no text for no lane at all' do
      as(ben).get list_path(conversation: [conversation.id])

      expect(response).to have_http_status(:ok)
      expect(classes(wrapper)).not_to include('show-content')
      expect(page.css('[data-conversation-row]').size).to eq(1)
    end

    it 'opens a direct desktop link in the list and serves its frame without another redirect' do
      as(ben).get conversation_path
      expect(response).to redirect_to(list_path(conversation: conversation.id))
      follow_redirect!

      frame = lane.at_css('turbo-frame#ticket_display_frame')
      get frame['src'], headers: { 'Turbo-Frame' => frame['id'] }

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('<html')
      expect(page.at_css('turbo-frame#ticket_display_frame .conversation-lane [data-lane-title]').text.strip).to eq(title)
      expect(read_mark(ben)).to eq(0)
    end

    it 'opens a direct link in the archive only for a reader who archived the conversation' do
      in_org { ConversationParticipant.find_by!(conversation_id: conversation.id, user_id: ben.id).update!(archived_at: Time.current) }

      as(ben).get conversation_path
      expect(response).to redirect_to(list_path(archived: 1, conversation: conversation.id))
      follow_redirect!
      expect(classes(page.at_css("#conversation_row_#{conversation.id} a"))).to include('selected-row')

      as(ada).get conversation_path
      expect(response).to redirect_to(list_path(conversation: conversation.id))
    end

    it 'preserves an explicit request to open the participants panel on the desktop' do
      as(ben).get conversation_path(people: 0)
      expect(response).to redirect_to(list_path(conversation: conversation.id))

      get conversation_path(people: 1)
      expect(response).to redirect_to(list_path(conversation: conversation.id, people: 1))
      follow_redirect!

      frame = lane.at_css('turbo-frame#ticket_display_frame')
      get frame['src'], headers: { 'Turbo-Frame' => frame['id'] }

      expect(page.at_css('[data-conversation-people-panel]')).to be_present
    end

    # A phone has no lane: the list alone, a row leads to the conversation's own page and
    # the "+" to the form's page; an address that names a lane goes on to that page.
    describe 'drawn for a phone' do
      it 'draws the list alone, its rows and the "+" leading to pages of their own' do
        as(ben).get list_path(viewport: 'mobile')

        expect(response).to have_http_status(:ok)
        expect(wrapper.at_css('.layout')).to be_nil
        expect(lane).to be_nil
        expect(wrapper['data-controller'].split).to eq(['viewport'])
        row = page.at_css("#conversation_row_#{conversation.id}")
        expect(row.at_css('a')['href']).to eq(conversation_path(viewport: 'mobile'))
        expect(row.at_css('a')['data-controller']).to be_nil
        expect(row.at_css('[data-conversation-last]').text).to include(first_text)
        expect(wrapper.at_css('a[data-conversation-new]')['href']).to eq(new_organisation_conversation_path(organisation, viewport: 'mobile'))
      end

      it 'sends an address that names a lane on to the page of the conversation or of the form' do
        as(ben).get list_path(viewport: 'mobile', conversation: conversation.id)
        expect(response).to redirect_to(conversation_path(viewport: 'mobile'))
        follow_redirect!
        expect(response).to have_http_status(:ok)
        expect(response.body).to include('<html')
        expect(page.at_css('.width-capped--wide [data-conversation-name]').text).to eq(title)
        expect(page.at_css('.conversations-page')).to be_nil

        get list_path(viewport: 'mobile', conversation: conversation.id, people: 1)
        expect(response).to redirect_to(conversation_path(viewport: 'mobile', people: 1))

        get list_path(viewport: 'mobile', new: 'conversation')
        expect(response).to redirect_to(new_organisation_conversation_path(organisation, viewport: 'mobile'))

        # A conversation the reader does not read is the list, as an unknown one.
        [SecureRandom.uuid, 'abc'].each do |id|
          as(dora).get list_path(viewport: 'mobile', conversation: id)
          expect(response).to have_http_status(:ok)
          expect(response.body).not_to include(title)
        end
        as(dora).get list_path(viewport: 'mobile', conversation: conversation.id)
        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include(title)
        expect(response.body).to include(I18n.t('views.organisations.conversations.index.empty_title'))
      end
    end
  end

  # A browser without a script reads a conversation on the phone page (the lane's
  # <noscript> link leads there): the desk shows it in the lane of the list, which such a
  # browser does not load. Every answer without a script leads back to the page it was sent
  # from, by the word the form sends (`viewport`) or the address of that page (the referer,
  # this host only). Until review round 1 of PR 486 every such answer led to the desk's
  # address, which leads on to the list, and the conversation was gone.
  describe 'the way back without a script' do
    def phone_page = "http://www.example.com#{conversation_path(viewport: 'mobile')}"

    it 'leads a reply sent from the phone page back to that page, and one from the desk to the list' do
      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Ohne Skript' }, viewport: 'mobile' }
      expect(response).to redirect_to(conversation_path(viewport: 'mobile'))
      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(page.at_css('[data-conversation-name]').text).to eq(title)

      post organisation_conversation_posts_path(organisation, conversation),
           params: { post: { body: 'Vom Schreibtisch' }, viewport: 'desktop' }
      expect(response).to redirect_to(conversation_path)
    end

    it 'leads a refused reply back to the phone page with its reason' do
      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: '  ' }, viewport: 'mobile' }

      expect(response).to redirect_to(conversation_path(viewport: 'mobile'))
      expect(flash[:alert]).to be_present
    end

    it 'reads the page a change from the head came from, on this host only' do
      as(ben).patch mute_organisation_conversation_path(organisation, conversation), headers: { 'Referer' => phone_page }
      expect(response).to redirect_to(conversation_path(viewport: 'mobile'))

      patch unmute_organisation_conversation_path(organisation, conversation),
            headers: { 'Referer' => "http://www.example.com#{conversation_path}" }
      expect(response).to redirect_to(conversation_path)

      patch mute_organisation_conversation_path(organisation, conversation),
            headers: { 'Referer' => "https://elsewhere.example#{conversation_path(viewport: 'mobile')}" }
      expect(response).to redirect_to(conversation_path)
    end

    # Tests sharpened for PR 486: which page counts as the phone page. Another port is
    # another site, an address that cannot be read names nothing, the word of the form
    # wins over the page it came from, and only the one word counts.
    it 'takes the phone page from this host and port alone, the form before the referer, and only its one word' do
      mute = ->(headers: {}, **params) { as(ben).patch mute_organisation_conversation_path(organisation, conversation), params: params, headers: headers }

      mute.call(headers: { 'Referer' => "http://www.example.com:8080#{conversation_path(viewport: 'mobile')}" })
      expect(response).to redirect_to(conversation_path)

      mute.call(headers: { 'Referer' => 'http://www.example.com/org/x conversations?viewport=mobile' })
      expect(response).to redirect_to(conversation_path)

      mute.call(headers: { 'Referer' => phone_page }, viewport: 'desktop')
      expect(response).to redirect_to(conversation_path)

      mute.call(headers: { 'Referer' => "http://www.example.com#{conversation_path(viewport: 'mobilex')}" })
      expect(response).to redirect_to(conversation_path)
      mute.call(viewport: 'Mobile')
      expect(response).to redirect_to(conversation_path)
    end

    # A desk's answer leads to the page of the conversation, which leads on to the list:
    # what the form said there has to survive the second redirect.
    it 'keeps the reason of a refusal on a desk through the way to the list' do
      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: '  ' }, viewport: 'desktop' }
      alert = flash[:alert]
      expect(alert).to be_present
      expect(response).to redirect_to(conversation_path)

      follow_redirect!
      expect(response).to redirect_to(organisation_conversations_path(organisation, conversation: conversation.id))
      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(ERB::Util.html_escape(alert))
    end

    it 'leads a conversation started on the phone to its phone page' do
      as(ben).get new_organisation_conversation_path(organisation, viewport: 'mobile')
      expect(response).to have_http_status(:ok)

      post organisation_conversations_path(organisation),
           params: { conversation: { body: 'Vom Telefon', recipient_ids: [ada.id] } },
           headers: { 'Referer' => "http://www.example.com#{new_organisation_conversation_path(organisation, viewport: 'mobile')}" }

      started = in_org { Conversation.order(:created_at).last }
      expect(response).to redirect_to(organisation_conversation_path(organisation, started, viewport: 'mobile'))
    end

    # Review round 2: a refused start is drawn at the address it was sent to, which
    # names no phone. The form carries the word itself, so the next try still leads to
    # the phone page of the new conversation.
    it 'keeps the phone page in the form of a refused start' do
      hidden_viewport = -> { page.at_css('form#new_conversation_form input[name="viewport"]')&.[]('value') }
      as(ben).get new_organisation_conversation_path(organisation, viewport: 'mobile')
      expect(hidden_viewport.call).to eq('mobile')
      get new_organisation_conversation_path(organisation)
      expect(hidden_viewport.call).to be_nil

      post organisation_conversations_path(organisation), params: { conversation: { body: '  ' }, viewport: 'mobile' }
      expect(response).to have_http_status(:unprocessable_content)
      expect(hidden_viewport.call).to eq('mobile')

      post organisation_conversations_path(organisation),
           params: { conversation: { body: 'Zweiter Versuch', recipient_ids: [ada.id] }, viewport: 'mobile' }
      started = in_org { Conversation.order(:created_at).last }
      expect(response).to redirect_to(organisation_conversation_path(organisation, started, viewport: 'mobile'))
    end
  end

  # A row says what the reader needs to pick a conversation: whether something is unread
  # (the dot and the count of their own inbox row), its title or the people in it, the
  # newest message with who wrote it, and when it came.
  describe 'the rows of the list' do
    def list_path(**query) = organisation_conversations_path(organisation, **query)
    def row(id = conversation.id) = page.at_css("ul[data-conversation-list] > li#conversation_row_#{id}[data-conversation-row='#{id}']")
    def last_line(id = conversation.id) = row(id).at_css('[data-conversation-last]').text.strip

    def started_by(author, recipients:, body:, title: nil)
      Prosopite.pause do
        in_org do
          Actors::StartConversation.call(organisation: organisation, current_user: author,
                                         params: { title: title, body: body, recipient_ids: recipients.map(&:id) }).resource
        end
      end
    end

    it 'shows the dot, the name, the count, the time and the last message with its author' do
      write(ada, 'Zweite Nachricht von Ada')

      as(ben).get list_path

      expect(response).to have_http_status(:ok)
      expect(row['data-unread']).not_to be_nil
      expect(row.at_css('[data-conversation-dot]')).to be_present
      expect(row.at_css('.people-row__name').text).to eq(title)
      expect(row.at_css('[data-conversation-unread]').text).to eq(I18n.t('views.organisations.conversations.index.unread', count: 2))
      expect(row.at_css('time')['datetime'])
        .to eq(in_org { Conversation.find(conversation.id).last_post_at.in_time_zone(ben.time_zone).iso8601 })
      expect(last_line).to eq('Ada Autorin: Zweite Nachricht von Ada')
      expect(row.at_css('a')['href']).to eq(list_path(conversation: conversation.id))
    end

    it 'orders a join by its system post and dates the preview to the last message' do
      message = posts.last
      other = travel_to(1.hour.from_now) { started_by(ada, recipients: [ben], body: 'Eine neuere Nachricht') }
      travel_to(2.hours.from_now) do
        in_org do
          invitation = create(:invitation, organisation: organisation, inviter: ada, email: cleo.email, conversation_only: true)
          create(:conversation_invitation, invitation: invitation, conversation: conversation)
          expect(Actors::AcceptInvitation.new(invitation: invitation, current_user: cleo).call).to be_success
          expect(conversation.reload.last_post_at).to eq(posts.last.created_at)
        end
      end

      as(ben).get list_path
      expect(page.css('li[data-conversation-row]').map { |node| node['data-conversation-row'] }).to eq([conversation.id, other.id])
      expect(row.at_css('time')['datetime']).to eq(message.created_at.in_time_zone(ben.time_zone).iso8601)
      expect(last_line).to include(first_text)
    end

    it 'names the reader as "Du" for their own last message, and shows no dot and no count then' do
      write(ben, 'Meine Antwort', seen_up_to: posts.last.id)

      as(ben).get list_path

      expect(response).to have_http_status(:ok)
      expect(last_line).to eq("#{I18n.t('views.organisations.conversations.shared.you')}: Meine Antwort")
      expect(row['data-unread']).to be_nil
      expect(row.at_css('[data-conversation-dot]')).to be_nil
      expect(row.at_css('[data-conversation-unread]')).to be_nil
    end

    # Somebody who started a conversation has no inbox row about it until somebody answers:
    # the list reads conversations, not notifications.
    it 'lists a conversation the reader started without an answer, with "Du: ..."' do
      mine = started_by(ben, recipients: [ada], body: 'Ich fange an')
      expect(in_org { Notification.where(recipient_id: ben.id, notifiable_id: mine.id) }).to be_empty

      as(ben).get list_path

      expect(row(mine.id)).to be_present
      expect(row(mine.id).at_css('.people-row__name').text).to eq('Ada Autorin')
      expect(last_line(mine.id)).to eq("#{I18n.t('views.organisations.conversations.shared.you')}: Ich fange an")
    end

    it 'lists no conversation the reader does not take part in, beside one they do' do
      hidden = started_by(ada, recipients: [dora], body: 'Geheim-Wombat', title: 'Nur-Admins')

      as(ben).get list_path

      expect(response).to have_http_status(:ok)
      expect(row).to be_present
      expect(page.css('[data-conversation-row]').pluck('data-conversation-row')).to eq([conversation.id])
      expect(response.body).not_to include('Nur-Admins')
      expect(response.body).not_to include('Geheim-Wombat')
      expect(response.body).not_to include(hidden.id)
    end

    # An erased account is hidden from the posts it wrote: the row names such an author as
    # unknown, as the conversation's own page does, instead of ": <text>".
    it 'names an erased author as unknown' do
      ada.soft_delete!

      as(ben).get list_path

      expect(response).to have_http_status(:ok)
      expect(last_line).to eq("#{I18n.t('views.helpers.application.unknown_user')}: #{first_text}")
    end

    # A blank title, written past the model, is no title: the row is named by the others.
    it 'takes a blank title for no title' do
      as(ben).get list_path
      expect(row.at_css('.people-row__name').text).to eq(title)

      in_org { Conversation.find(conversation.id).update_columns(title: '  ') }
      as(ben).get list_path

      expect(response).to have_http_status(:ok)
      expect(row.at_css('.people-row__name').text).to eq('Ada Autorin')
      expect(row.css('.people-row__sub').map { |line| line.text.strip }).to eq(["Ada Autorin: #{first_text}"])
    end

    # The names in a row are spelled as the reader chose, as the lane and the conversation's
    # page spell them (viewer_display_name): the others in a conversation without a title,
    # and the author of the last message.
    it 'spells the people of a row as the reader chose' do
      untitled = started_by(ada, recipients: [ben], body: 'Hallo')
      Prosopite.pause { ben.preference_store.set!('name_display', 'first_last_initial') }

      as(ben).get list_path

      expect(response).to have_http_status(:ok)
      expect(row(untitled.id).at_css('.people-row__name').text).to eq('Ada A.')
      expect(last_line(untitled.id)).to eq('Ada A.: Hallo')
      expect(last_line).to eq("Ada A.: #{first_text}")
    end

    it 'cuts a long last message and says so with an ellipsis' do
      write(ada, 'Wort ' * 60)

      as(ben).get list_path

      expect(last_line).to end_with('…')
      expect(last_line.length).to be <= 'Ada Autorin: '.length + ConversationPost::LAST_LINE_LENGTH
    end

    # The newest messages come once per page, never per row.
    it 'reads the list with the same number of statements for 2 rows and for 20' do
      started_by(ada, recipients: [ben], body: 'Zweite')
      statements = lambda do
        as(ben).get list_path # caches of a first request
        capture_sql { as(ben).get list_path }.size
      end
      two = statements.call
      expect(page.css('[data-conversation-row]').size).to eq(2)

      18.times do |index|
        author = index.even? ? ada : ben
        started_by(author, recipients: [author == ada ? ben : ada, finn], body: "Nachricht #{index}", title: ("Thema #{index}" if (index % 3).zero?))
      end
      twenty = statements.call

      puts "QUERIES rows=2: #{two}"
      puts "QUERIES rows=20: #{twenty}"
      expect(page.css('[data-conversation-row]').size).to eq(20)
      expect(page.css('[data-conversation-last]').size).to eq(20)
      expect(twenty).to eq(two)
    end
  end

  # One main action: the square "+" in the head opens the form in the lane.
  describe 'the main action of the list' do
    def list_path(**query) = organisation_conversations_path(organisation, **query)
    def lane = page.at_css('turbo-frame#ticket_pane')
    def plus = page.css('.conversations-page .people-head a[data-conversation-new]')
    def started = in_org { Conversation.where(creator_id: ben.id).order(:created_at).last }

    it 'is exactly one square "+" in the head, named in German and in English, leading to the form in the lane' do
      as(ben).get list_path, params: { locale: 'de' }
      expect(response).to have_http_status(:ok)
      expect(plus.size).to eq(1)
      expect(plus.first['title']).to eq('Neue Nachricht')
      expect(plus.first['aria-label']).to eq('Neue Nachricht')
      expect(plus.first.text.strip).to eq('')
      # Square, and the plus of the main action (a drawing of its own, no icon font).
      expect(plus.first['class'].split).to include('h-8', 'w-8')
      expect(plus.first.at_css('svg[aria-hidden="true"]')).to be_present
      expect(plus.first['href']).to eq(list_path(new: 'conversation'))
      expect(plus.first['data-turbo-frame']).to eq('ticket_pane')
      expect(page.css('.conversations-page .people-head a, .conversations-page .people-head button').size).to eq(1)

      get list_path, params: { locale: 'en' }
      expect(plus.size).to eq(1)
      expect(plus.first['title']).to eq('New message')
      expect(plus.first['aria-label']).to eq('New message')
    end

    it 'draws the form in the lane for an address that asks for it' do
      as(ben).get list_path(new: 'conversation')

      expect(response).to have_http_status(:ok)
      expect(page.at_css('.conversations-page')['class'].split).to include('show-content')
      form = lane.at_css('.inbox-lane-content #new_conversation_form')
      expect(form['action']).to eq(organisation_conversations_path(organisation))
      expect(form.at_css('input[name="lane"]')['value']).to eq('messages')
      expect(form.at_css('textarea#conversation_body')).to be_present
      expect(people_field_offered(form)).to include(ada.id)
      expect(lane.at_css('[data-lane-close]')).to be_present
      expect(page.css('.selected-row')).to be_empty
    end

    it 'names "In" as plain text in the form of the lane, takes the message and the title for drafts, and lets "Senden" go' do
      as(ben).get list_path(new: 'conversation')

      expect(response).to have_http_status(:ok)
      expect(controller.instance_variable_get(:@pane_state)).to eq(:compose)
      expect(lane.at_css('.inbox-lane-head__project').text.strip).to eq(I18n.t('views.organisations.notifications.pane.compose_title'))
      form = lane.at_css('form#new_conversation_form')
      expect(form.at_css('[data-conversation-in]').text).to eq('Nord GmbH')
      expect(form.at_css('select#conversation_in')).to be_nil
      expect(people_field_offered(form.at_css('turbo-frame#conversation_recipients'))).to include(ada.id)
      expect(form.at_css('textarea#conversation_body[data-lane-draft]')).to be_present
      # A typed title is a draft as well.
      expect(form.at_css('input#conversation_title[data-lane-draft]')).to be_present
      expect(form.at_css('button[type="submit"]')['disabled']).to be_nil
    end

    it 'draws no form for a person the policy does not let start one, on the page and in the frame of the lane' do
      as(ben).get list_path(new: 'conversation')
      expect(lane.at_css('form#new_conversation_form')).to be_present
      get list_path(new: 'conversation'), headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect(page.at_css('turbo-frame#ticket_pane form#new_conversation_form')).to be_present

      allow_any_instance_of(ConversationPolicy).to receive(:create?).and_return(false)

      get list_path(new: 'conversation')
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('new_conversation_form')
      expect(page.at_css('.conversations-page')['class'].split).not_to include('show-content')
      get list_path(new: 'conversation'), headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect(response).to have_http_status(:ok)
      expect(page.at_css('turbo-frame#ticket_pane')).to be_present
      expect(response.body).not_to include('new_conversation_form')
    end

    it 'leads from the empty list to the form in the lane' do
      as(dora).get list_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t('views.organisations.conversations.index.empty_title'))
      expect(page.at_css('.conversations-page [data-conversation-empty] a')['href']).to eq(list_path(new: 'conversation'))
    end

    it 'knows the list as a third place of the form' do
      expect(InboxLane::COMPOSE_LANES).to eq(%w[organisation above messages])
    end

    it 'leads from a start in the lane of the list to the list with the new conversation open and its row' do
      as(ben).post organisation_conversations_path(organisation),
                   params: { lane: 'messages', conversation: { body: 'Aus der Liste', recipient_ids: [ada.id] } }

      expect(response).to have_http_status(:see_other)
      expect(response.location).to end_with(list_path(conversation: started.id))

      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(lane.at_css('turbo-frame#ticket_display_frame')['src'])
        .to eq(organisation_conversation_path(organisation, started, frame: 'content', frame_id: 'ticket_display_frame'))
      row = page.at_css("#conversation_row_#{started.id}")
      expect(row.at_css('[data-conversation-last]').text.strip).to eq("#{I18n.t('views.organisations.conversations.shared.you')}: Aus der Liste")
      expect(row.at_css('a')['class'].split).to include('selected-row')
    end

    it 'draws a refused form of the list again in its lane, with its text and why' do
      sign_in ben
      expect do
        post organisation_conversations_path(organisation),
             params: { lane: 'messages', conversation: { body: 'Ohne Empfänger aus der Liste', recipient_ids: [] } }
      end.not_to(change { in_org { Conversation.count } })

      expect(response).to have_http_status(:unprocessable_content)
      form = lane.at_css('#new_conversation_form')
      expect(form.at_css('textarea#conversation_body').text).to include('Ohne Empfänger aus der Liste')
      expect(form.at_css('#conversation-form-error')).to be_present
      expect(form.at_css('input[name="lane"]')['value']).to eq('messages')
      # The form leaves the lane's frame, so the answer is the page: the list stands beside it.
      expect(form['data-turbo-frame']).to eq('_top')
      expect(page.at_css('.conversations-page')['class'].split).to include('show-content')
      expect(page.css('[data-conversation-row]').pluck('data-conversation-row')).to eq([conversation.id])
    end
  end

  describe 'one conversation' do
    it 'shows a participant the posts, the people and the label they may read' do
      as(ben).get conversation_frame_path

      expect(response).to have_http_status(:ok)
      expect(page.at_css('[data-conversation-name]').text).to eq(title)
      expect(page.at_css('[data-conversation-people]').text).to include('Ada Autorin')
      expect(page.at_css('[data-conversation-project]').text).to include('Relaunch-Zebra')
      expect(page.css('#conversation_posts [data-conversation-post]').size).to eq(1)
      expect(page.at_css('[data-conversation-post-body]').text).to include('Vertraulich-Okapi')
    end

    it 'leaves the label out for a participant who may not read the project' do
      in_org { create(:conversation_participant, conversation: conversation, organisation: organisation, user: cleo) }

      as(cleo).get conversation_frame_path

      expect(response).to have_http_status(:ok)
      expect(page.at_css('[data-conversation-project]')).to be_nil
      expect(response.body).not_to include('Relaunch-Zebra')
    end

    # Both raise the same RecordNotFound from the same lookup through the rule,
    # so an instance answers both with its one 404 page. (The body is not
    # compared here: the test environment prints its debug page, with the lines
    # of this file in it.)
    it 'answers an account admin and a project member who do not take part like a conversation that does not exist' do
      as(ben).get organisation_conversation_path(organisation, SecureRandom.uuid)
      expect(response).to have_http_status(:not_found)

      [dora, finn].each do |outsider|
        expect { as(outsider).get conversation_path }.not_to(change { written })

        expect(response).to have_http_status(:not_found)
        expect(controller.instance_variable_get(:@conversation)).to be_nil
        expect(controller.instance_variable_get(:@page)).to be_nil
      end
    end

    it 'answers a conversation of another organisation like one that does not exist' do
      foreign = in_org(other_organisation) do
        create(:membership, user: ben, organisation: other_organisation, active: true)
        create(:conversation, organisation: other_organisation, creator: ben).tap do |created|
          create(:conversation_participant, conversation: created, organisation: other_organisation, user: ben)
        end
      end

      as(ben).get organisation_conversation_path(organisation, foreign)

      expect(response).to have_http_status(:not_found)
    end

    # Opening the page is no read: the row stays unread and the mark where it was.
    it 'reads nothing by being opened, however often' do
      3.times { as(ben).get conversation_frame_path }

      expect(row_of(ben)).to have_attributes(state: 'queued', read_at: nil)
      expect(read_mark(ben)).to eq(0)
    end

    it 'draws the "new" line before the first post of somebody else behind the read mark' do
      second = write(ada, 'Zweite Nachricht')
      in_org { Actors::MarkConversationRead.call(conversation: Conversation.find(conversation.id), current_user: ben, up_to: posts.first.id) }

      as(ben).get conversation_frame_path

      items = page.css('#conversation_posts > li')
      expect(items.map { |item| item['data-conversation-new-divider'] ? 'new' : item['data-post-id'] })
        .to eq([posts.first.id, 'new', second.id])
    end

    it 'tells the page that everything shown is read already, so it says nothing again' do
      in_org { Actors::MarkConversationRead.call(conversation: Conversation.find(conversation.id), current_user: ben, up_to: posts.first.id) }

      as(ben).get conversation_frame_path

      expect(page.at_css('[data-controller~="conversation-read"]')['data-conversation-read-read-value']).to eq(posts.first.id)
      expect(page.at_css('[data-conversation-new-divider]')).to be_nil
    end
  end

  # The lane of an inbox holds a frame, and the conversation's own controller fills it:
  # the conversation without the page's head, crumb and width, under the frame id the
  # lane holds whatever an address names, with the live source and its name marked as
  # the lane's title. Through the same rule as the page.
  describe 'the frame of the lane' do
    def frame_answer(conversation_id = conversation.id, **query)
      get organisation_conversation_path(organisation, conversation_id, frame: 'content', **query),
          headers: { 'Turbo-Frame' => 'ticket_display_frame' }
    end

    it 'answers the conversation in the frame the lane holds, without the chrome of the page' do
      sign_in ben
      get organisation_conversation_path(organisation, conversation, viewport: 'mobile')
      page = Nokogiri::HTML(response.body)
      expect(page.at_css('.section-crumb, [data-section-crumb], nav[aria-label]')).to be_present
      expect(page.at_css('.width-capped--wide')).to be_present

      frame_answer
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('<html')
      frame = Nokogiri::HTML(response.body).at_css('turbo-frame#ticket_display_frame')
      expect(frame.at_css('[data-lane-title]').text.strip).to eq(title)
      expect(frame.at_css('turbo-cable-stream-source[channel="Conversations::LiveChannel"]')).to be_present
      expect(frame.at_css('#conversation_posts').text).to include(first_text)
      expect(frame.at_css('#conversation_composer')).to be_present
      expect(frame.at_css('.width-capped--wide')).to be_nil
      expect(frame.at_css('[data-section-crumb]')).to be_nil
    end

    # A conversation opened in the lane focuses its reply field (focus-on-open, never
    # the autofocus attribute Turbo would follow whatever holds the focus); the
    # participants panel, a field locked for somebody alone and the phone's page
    # do not.
    it 'asks for the focus of the reply field only for a conversation just opened in the lane' do
      reply_mount = lambda do
        field = Nokogiri::HTML(response.body).at_css('textarea#conversation_reply')
        expect(field['autofocus']).to be_nil
        field['data-controller'].to_s.split
      end

      sign_in ben
      frame_answer
      expect(reply_mount.call).to eq(['focus-on-open'])

      frame_answer(people: 1)
      expect(Nokogiri::HTML(response.body).at_css('[data-conversation-people-panel]')).to be_present
      expect(reply_mount.call).to be_empty

      get organisation_conversation_path(organisation, conversation, viewport: 'mobile')
      expect(reply_mount.call).to be_empty

      Membership.where(user_id: ada.id, organisation_id: organisation.id).update_all(active: false)
      frame_answer
      expect(Nokogiri::HTML(response.body).at_css('#conversation_composer fieldset')['disabled']).to be_present
      expect(reply_mount.call).to be_empty
    end

    it 'takes the frame id from no parameter' do
      sign_in ben
      frame_answer(frame_id: 'people_results')

      answer = Nokogiri::HTML(response.body)
      expect(answer.at_css('turbo-frame#ticket_display_frame [data-lane-title]')).to be_present
      expect(answer.at_css('turbo-frame#people_results')).to be_nil
      expect(response.body).not_to include('people_results')
    end

    it 'answers somebody who does not take part like a conversation that does not exist' do
      sign_in ben
      frame_answer
      expect(response).to have_http_status(:ok)

      [dora, finn].each do |outsider|
        sign_in outsider
        frame_answer
        expect(response).to have_http_status(:not_found)
        expect(response.body).not_to include(first_text)
      end
    end
  end

  # The form's part that belongs to an organisation (its "In"): the recipients route
  # answers whom the person may write to there and its projects, as the frame the form
  # holds; people chosen before stay chosen when they are recipients here too, the others
  # are named once, and only as recipients of the organisation the form came from.
  describe 'the recipients of the form' do
    let(:paul) { create(:user, first_name: 'Paul', last_name: 'Krause') }
    let(:stranger) { create(:user, first_name: 'Sina', last_name: 'Fremd') }

    before do
      in_org(other_organisation) do
        create(:membership, user: ben, organisation: other_organisation, role: create(:admin_role, organisation: other_organisation), active: true)
        create(:membership, user: paul, organisation: other_organisation, active: true)
      end
    end

    def recipients_frame(**query)
      get recipients_organisation_conversations_path(organisation, **query), headers: { 'Turbo-Frame' => 'conversation_recipients' }
      expect(response).to have_http_status(:ok)
      Nokogiri::HTML(response.body).at_css('turbo-frame#conversation_recipients')
    end

    def offered(frame) = people_field_offered(frame)
    def chosen(frame) = people_field_chosen(frame)

    it 'offers the people the person may write to in this organisation and its projects, not a hidden member' do
      sign_in ben
      frame = recipients_frame

      expect(offered(frame)).to include(ada.id, dora.id)
      expect(offered(frame)).not_to include(cleo.id, paul.id, ben.id)
      expect(frame.css('#conversation_project_id option').map(&:text)).to include('Relaunch-Zebra')
      expect(response.body).not_to include('<html')
    end

    it 'keeps who is a recipient here, and names the others as recipients of the organisation the form came from' do
      sign_in ben
      frame = recipients_frame(recipient_ids: [ada.id, paul.id], from: other_organisation.id)

      expect(chosen(frame)).to eq([ada.id])
      line = frame.at_css('[data-conversation-dropped]').text.squish
      expect(line).to eq(I18n.t('views.organisations.conversations.new.recipients_dropped', count: 1, names: 'Paul Krause', organisation: 'Nord GmbH'))
    end

    # Review round 5 (finding 9): only who is left behind is named, never who stays.
    it 'keeps somebody who is a recipient in both organisations and does not name them as removed' do
      in_org(other_organisation) { create(:membership, user: ada, organisation: other_organisation, active: true) }
      sign_in ben
      frame = recipients_frame(recipient_ids: [ada.id, paul.id], from: other_organisation.id)

      expect(chosen(frame)).to eq([ada.id])
      line = frame.at_css('[data-conversation-dropped]').text.squish
      expect(line).to eq(I18n.t('views.organisations.conversations.new.recipients_dropped', count: 1, names: 'Paul Krause', organisation: 'Nord GmbH'))
    end

    it 'names nobody it was not told of by the organisation the form came from' do
      sign_in ben
      expect(recipients_frame(recipient_ids: [paul.id], from: other_organisation.id).at_css('[data-conversation-dropped]')).to be_present

      [recipients_frame(recipient_ids: [paul.id]),
       recipients_frame(recipient_ids: [stranger.id], from: other_organisation.id),
       recipients_frame(recipient_ids: [cleo.id], from: organisation.id),
       recipients_frame(recipient_ids: [paul.id], from: SecureRandom.uuid)].each do |frame|
        expect(frame.at_css('[data-conversation-dropped]')).to be_nil
        expect(frame.text).not_to include('Krause', 'Sina', 'Cleo')
        expect(chosen(frame)).to eq([])
      end
    end

    it 'names nobody of an organisation the person is no member of, named as `from`' do
      foreign = create(:organisation, name: 'Fremd AG')
      boss = create(:user, first_name: 'Bea', last_name: 'Boss')
      in_org(foreign) { create(:membership, user: boss, organisation: foreign, role: create(:admin_role, organisation: foreign), active: true) }
      sign_in ben
      own = recipients_frame(recipient_ids: [paul.id], from: other_organisation.id)
      expect(own.at_css('[data-conversation-dropped]').text).to include('Paul Krause')

      frame = recipients_frame(recipient_ids: [boss.id], from: foreign.id)

      expect(frame.at_css('[data-conversation-dropped]')).to be_nil
      expect(frame.text).not_to include('Boss')
    end

    # Paul is an account admin there: Conversations::Recipients offers those to anybody who asks,
    # a colleague of a project it would leave out by itself.
    it 'names nobody of an organisation the person was deactivated in, named as `from`' do
      own, pauls = [ben, paul].map { |user| Membership.find_by!(user_id: user.id, organisation_id: other_organisation.id) }
      in_org(other_organisation) { pauls.update!(role: own.role) }
      sign_in ben
      before = recipients_frame(recipient_ids: [paul.id], from: other_organisation.id)
      expect(before.at_css('[data-conversation-dropped]').text).to include('Paul Krause')
      own.update!(active: false)

      frame = recipients_frame(recipient_ids: [paul.id], from: other_organisation.id)

      expect(frame.at_css('[data-conversation-dropped]')).to be_nil
      expect(frame.text).not_to include('Krause')
    end

    it 'reads the recipients under the tenant of the organisation of the route' do
      sign_in ben
      tenants = []
      allow(Conversations::Recipients).to receive(:for).and_wrap_original do |original, **arguments|
        tenants << [ActsAsTenant.current_tenant, arguments[:organisation]]
        original.call(**arguments)
      end

      recipients_frame(recipient_ids: [paul.id], from: other_organisation.id)

      expect(tenants).to eq([[organisation, organisation], [other_organisation, other_organisation]])
    end

    it 'answers nobody the policy does not let start a conversation' do
      sign_in ben
      expect(offered(recipients_frame)).to include(ada.id)

      allow_any_instance_of(ConversationPolicy).to receive(:create?).and_return(false)
      get recipients_organisation_conversations_path(organisation), headers: { 'Turbo-Frame' => 'conversation_recipients' }

      expect(response).not_to have_http_status(:ok)
      expect(response.body).not_to include('Ada Autorin')
    end
  end

  # A form in a lane posts to the organisation's own route. An inbox draws that form no
  # longer, but a tab that was open before still holds it and sends the lane value of its
  # inbox: a started conversation leads to the list of the conversations with the new one
  # in its lane, and the frame of the old tab's lane, which has the same id, draws it. A
  # refused form is drawn again in the lane it came from, with its text and why.
  # The lane value `above` is the list above the organisations (GET /conversations,
  # spec/requests/all_conversations_spec.rb): a start leads there, never into the list of
  # the organisation it was written in.
  describe 'starting a conversation from a lane' do
    def start(lane:, recipient_ids: [ada.id], body: 'Aus der Spalte')
      post organisation_conversations_path(organisation),
           params: { lane: lane, conversation: { body: body, recipient_ids: recipient_ids } }.compact,
           headers: { 'Turbo-Frame' => 'ticket_pane' }
    end

    def started = in_org { Conversation.where(creator_id: ben.id).order(:created_at).last }

    def expect_lane_with_started
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('<html')
      frame = Nokogiri::HTML(response.body).at_css('turbo-frame#ticket_pane turbo-frame#ticket_display_frame')
      expect(frame['src'])
        .to eq(organisation_conversation_path(organisation, started, frame: 'content', frame_id: 'ticket_display_frame'))
    end

    it 'leads a form sent from the lane of an inbox to the list of the conversations, and the frame that follows draws the new conversation' do
      sign_in ben

      start(lane: 'organisation')
      expect(response).to have_http_status(:see_other)
      expect(response.location).to end_with(organisation_conversations_path(organisation, conversation: started.id))

      # The frame of the lane follows the answer, as the tab that sent the form does.
      get response.location, headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect_lane_with_started
    end

    # Ben has one organisation: nothing stands above it for him, so the list above the
    # organisations leads the frame on into the list of his organisation, which draws the
    # new conversation. With several organisations that page draws the lane itself.
    it 'leads a form sent with the lane value of a page above the organisations to the list above them, ' \
       'and the frame that follows still draws the new conversation' do
      sign_in ben

      start(lane: 'above')
      expect(response).to have_http_status(:see_other)
      expect(response.location).to eq("http://www.example.com#{all_conversations_path(conversation: started.id)}")

      get response.location, headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect(response).to redirect_to(organisation_conversations_path(organisation, conversation: started.id))
      get response.location, headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect_lane_with_started
    end

    it 'names the conversation alone in the address it leads to, whatever list state the form of an inbox carried, ' \
       'and above the organisations the organisation its list was narrowed to beside it' do
      sign_in ben
      post organisation_conversations_path(organisation),
           params: { lane: 'organisation', list: { state_filters: %w[unread], view_mode: 'chronological', org: SecureRandom.uuid },
                     conversation: { body: 'Mit Liste', recipient_ids: [ada.id] } },
           headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect(response).to have_http_status(:see_other)
      expect(URI(response.location).path).to eq(organisation_conversations_path(organisation))
      expect(Rack::Utils.parse_nested_query(URI(response.location).query)).to eq('conversation' => started.id)

      post organisation_conversations_path(organisation),
           params: { lane: 'above', list: { state_filters: %w[read unread], org: organisation.id, evil: 'x' },
                     conversation: { body: 'Von oben', recipient_ids: [ada.id] } },
           headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect(response).to have_http_status(:see_other)
      expect(URI(response.location).path).to eq(all_conversations_path)
      expect(Rack::Utils.parse_nested_query(URI(response.location).query))
        .to eq('conversation' => started.id, 'org' => organisation.id)
    end

    it 'carries the list state again in a refused form of a lane' do
      sign_in ben
      post organisation_conversations_path(organisation),
           params: { lane: 'organisation', list: { state_filters: %w[unread], view_mode: 'chronological' },
                     conversation: { body: 'Ohne Empfänger', recipient_ids: [] } },
           headers: { 'Turbo-Frame' => 'ticket_pane' }

      expect(response).to have_http_status(:unprocessable_content)
      form = Nokogiri::HTML(response.body).at_css('#new_conversation_form')
      expect(form.css('input[name="list[state_filters][]"]').map { |field| field['value'] }).to eq(%w[unread])
      expect(form.at_css('input[name="list[view_mode]"]')['value']).to eq('chronological')
    end

    it 'leads to the page of the conversation without a lane, and for a lane it does not know' do
      sign_in ben

      start(lane: nil)
      expect(response.location).to end_with(organisation_conversation_path(organisation, started))
      start(lane: 'elsewhere')
      expect(response.location).to end_with(organisation_conversation_path(organisation, started))
    end

    it 'draws a refused form again in the lane, with its text and why' do
      sign_in ben
      expect { start(lane: 'organisation', recipient_ids: []) }.not_to(change { in_org { Conversation.count } })

      expect(response).to have_http_status(:unprocessable_content)
      lane = Nokogiri::HTML(response.body).at_css('turbo-frame#ticket_pane')
      expect(lane.at_css('#new_conversation_form textarea#conversation_body').text).to include('Aus der Spalte')
      expect(lane.at_css('#conversation-form-error')).to be_present
      expect(lane.at_css('#new_conversation_form input[name="lane"]')['value']).to eq('organisation')
      expect(lane.at_css('[data-conversation-in]').text).to eq('Nord GmbH')
      expect(response.body).not_to include('<html')
    end

    it 'draws a refused form of the lane above the organisations with "In" on this organisation, ' \
       'a choice among the ones the person is active in and no other' do
      in_org(other_organisation) { create(:membership, user: ben, organisation: other_organisation, active: true) }
      left = create(:organisation, name: 'Ehemals GmbH')
      in_org(left) { create(:membership, user: ben, organisation: left, active: false) }
      create(:organisation, name: 'Fremd AG')
      sign_in ben
      start(lane: 'above', recipient_ids: [])

      expect(response).to have_http_status(:unprocessable_content)
      select = Nokogiri::HTML(response.body).at_css('turbo-frame#ticket_pane select#conversation_in')
      expect(select.css('option').pluck('value').compact_blank).to eq([organisation.id, other_organisation.id])
      expect(select.at_css('option[selected]')['value']).to eq(organisation.id)
    end

    # A tab that was open before the form above the organisations left its frame still
    # sends it from inside that frame: its refusal is the frame's answer, the form of that
    # lane as it is drawn now (sent to the whole page from here on). It keeps the narrowing
    # of the list it came from and nothing else of what was sent as a list state.
    it 'draws a refused form of the lane above the organisations as the form of that lane, with the narrowing of its list' do
      sign_in ben
      post organisation_conversations_path(organisation),
           params: { lane: 'above', list: { org: organisation.id.upcase, search: 'x', evil: 'y' },
                     conversation: { body: 'Ohne Empfänger', recipient_ids: [] } },
           headers: { 'Turbo-Frame' => 'ticket_pane' }

      expect(response).to have_http_status(:unprocessable_content)
      form = Nokogiri::HTML(response.body).at_css('turbo-frame#ticket_pane #new_conversation_form')
      expect(form.at_css('input[name="lane"]')['value']).to eq('above')
      expect(form.css('input[name^="list["]').map { |field| [field['name'], field['value']] }).to eq([['list[org]', organisation.id]])
      expect(response.media_type).to eq('text/html')
      expect(form['data-turbo-frame']).to eq('_top')
      # One organisation to write in: "In" is no choice.
      expect(form.at_css('select#conversation_in')).to be_nil
      expect(form.at_css('[data-conversation-in]').text).to eq('Nord GmbH')
    end

    # The form of a list of the conversations is sent to the whole page: a started
    # conversation is a new row of that list. The form of an inbox's lane, which only a
    # tab that was open before still holds, stays in the frame of its lane.
    it 'sends the form of a list of the conversations to the whole page, and the form of an inbox into its lane' do
      sign_in ben
      start(lane: 'organisation', recipient_ids: [])
      expect(Nokogiri::HTML(response.body).at_css('#new_conversation_form')['data-turbo-frame']).to be_nil

      get organisation_conversations_path(organisation, new: 'conversation'), headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect(Nokogiri::HTML(response.body).at_css('#new_conversation_form')['data-turbo-frame']).to eq('_top')
    end

    # Sent to the whole page, the form above the organisations has no frame that takes
    # its refusal: the answer is a stream that puts the lane back into its frame.
    it 'answers a refused form above the organisations that was sent to the whole page with a stream for the lane' do
      sign_in ben
      post organisation_conversations_path(organisation),
           params: { lane: 'above', conversation: { body: 'Ohne Empfänger', recipient_ids: [] } },
           headers: { 'Accept' => 'text/vnd.turbo-stream.html, text/html, application/xhtml+xml' }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.media_type).to eq('text/vnd.turbo-stream.html')
      stream = Nokogiri::HTML5.fragment(response.body).css('turbo-stream').sole
      expect([stream['action'], stream['target']]).to eq(%w[replace ticket_pane])
      form = Nokogiri::HTML5.fragment(stream.at_css('template').inner_html).at_css('turbo-frame#ticket_pane #new_conversation_form')
      expect(form.at_css('textarea#conversation_body').text).to include('Ohne Empfänger')
      expect(form.at_css('input[name="lane"]')['value']).to eq('above')
    end
  end

  describe 'ownership of replies and timeline answers' do
    it 'gives each opening a new token and carries it on every request that can draw posts or a composer' do
      as(ben).get conversation_frame_path
      first = page.at_css('[data-conversation-view]')['data-conversation-view']
      as(ben).get conversation_frame_path, params: { conversation_view: first }
      opening = page.at_css('[data-conversation-view]')
      token = opening['data-conversation-view']
      expect(token).to match(/\A[0-9a-f]{32}\z/)
      expect(token).not_to eq(first)
      expect(opening['data-conversation-id']).to eq(conversation.id)
      expect(page.at_css('#conversation_composer input[name="conversation_view"]')['value']).to eq(token)
      [opening['data-conversation-live-url-value'], page.at_css('#conversation_newer a')['href']].each do |url|
        expect(Rack::Utils.parse_nested_query(URI(url).query)['conversation_view']).to eq(token)
      end
    end

    it 'scopes successful replies, refused replies and timeline pages to the conversation and the originating opening' do
      token = 'a' * 32
      prefix = "[data-conversation-id='#{conversation.id}'][data-conversation-view='#{token}'] #conversation_"
      ['Antwort', ''].each do |body|
        as(ben).post organisation_conversation_posts_path(organisation, conversation),
                     params: { conversation_view: token, post: { body: body } }, headers: stream_headers
        expect(response).to have_http_status(body.empty? ? :unprocessable_content : :ok)
        streams = page.css('turbo-stream')
        expect(streams).not_to be_empty
        expect(streams.pluck('target')).to all(be_nil)
        expect(streams.pluck('targets')).to all(start_with(prefix))
        expect(page.at_css('#conversation_composer input[name="conversation_view"]')['value']).to eq(token)
      end

      [{ after: 0 }, { before: posts.last.position }, { after: 0, live: 1 }].each do |query|
        as(ben).get timeline_organisation_conversation_path(organisation, conversation),
                    params: query.merge(conversation_view: token), headers: stream_headers
        expect(response).to have_http_status(:ok)
        expect(page.css('turbo-stream')).not_to be_empty
        expect(page.css('turbo-stream').pluck('targets')).to all(start_with(prefix))
      end
    end

    it 'never uses missing or malformed opening tokens as selectors' do
      [nil, "x'] #conversation_composer, [data-x='", ['a' * 32], { token: 'a' * 32 }].each do |token|
        as(ben).post organisation_conversation_posts_path(organisation, conversation),
                     params: { conversation_view: token, post: { body: '' } }, headers: stream_headers
        expect(response).to have_http_status(:unprocessable_content)
        expect(page.at_css('turbo-stream')['targets']).to match(/\A\[data-conversation-id='#{conversation.id}'\]\[data-conversation-view='[0-9a-f]{32}'\] #conversation_composer\z/)
      end
    end
  end

  describe 'the pages of the posts' do
    before do
      stub_const('Conversations::Timeline::DEFAULT_LIMIT', 3)
      Prosopite.pause { 6.times { |index| write(index.even? ? ben : ada, "Nachricht #{index + 2}") } }
    end

    def shown_positions(html = response.body)
      Nokogiri::HTML(html).css('[data-conversation-post]').map { |item| item['data-position'].to_i }
    end

    it 'opens with the newest page and a way to the older posts' do
      as(ben).get conversation_frame_path

      expect(shown_positions).to eq([5, 6, 7])
      expect(page.at_css('#conversation_older a')['href']).to eq(timeline_organisation_conversation_path(organisation, conversation, before: 5, conversation_view: page.at_css('[data-conversation-view]')['data-conversation-view']))
    end

    it 'gives the page before a position on top, and each post on one page' do
      as(ben).get timeline_organisation_conversation_path(organisation, conversation, before: 5), headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/vnd.turbo-stream.html')
      expect(Nokogiri::HTML(response.body).css('turbo-stream[action="prepend"]').pluck('targets')).to include(end_with(' #conversation_posts'))
      expect(shown_positions).to eq([2, 3, 4])

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, before: 2), headers: stream_headers
      expect(shown_positions).to eq([1])
      expect(Nokogiri::HTML(response.body).at_css('#conversation_older a')).to be_nil
    end

    it 'gives what came since a position at the foot and names the newest post in the reply form' do
      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 5), headers: stream_headers

      expect(Nokogiri::HTML(response.body).css('turbo-stream[action="append"]').pluck('targets')).to include(end_with(' #conversation_posts'))
      expect(shown_positions).to eq([6, 7])
      expect(Nokogiri::HTML(response.body).at_css('#conversation_shown input[name="seen_up_to"]')['value']).to eq(posts.last.id)
    end

    it 'answers 404 for a cursor that is no position, for both cursors and for none' do
      [{ before: 'abc' }, { after: '-1' }, { before: 3, after: 1 }, {}].each do |query|
        as(ben).get timeline_organisation_conversation_path(organisation, conversation, **query), headers: stream_headers
        expect(response).to have_http_status(:not_found), "#{query} answered #{response.status}"
      end
    end

    it 'answers somebody who does not take part 404' do
      as(dora).get timeline_organisation_conversation_path(organisation, conversation, after: 0), headers: stream_headers

      expect(response).to have_http_status(:not_found)
      expect(controller.instance_variable_get(:@page)).to be_nil
    end
  end

  # The date stands once per day, on a line above the first post of that day
  # (shared/_day_line, the line of the ticket timeline), and a post shows the
  # clock alone. Every post brings the line of its day, shown or hidden: an
  # answer shows it at its own first post and at every post of another day
  # than the one drawn before it. It cannot know what stands beside its posts
  # on the page, so the page takes back a line a neighbour already says
  # (conversation-days; its browser guard is "keeps the date once per day" in
  # spec/system/conversations_spec.rb).
  describe 'the days of the posts' do
    let(:morning) { ben.time_zone.local(2026, 3, 4, 9, 5) }
    let(:first_day) { I18n.l(Date.new(2026, 3, 4), locale: :de) }
    let(:second_day) { I18n.l(Date.new(2026, 3, 5), locale: :de) }

    before do
      Prosopite.pause do
        write(ben, 'Am selben Tag')
        write(ada, 'Am Tag darauf')
        write(ben, 'Noch am Tag darauf')
      end
      moments = [morning, morning + 3.hours, morning + 1.day, morning + 1.day + 20.minutes]
      in_org { posts.zip(moments).each { |post, moment| post.update_columns(created_at: moment) } }
    end

    # Each post drawn: its day, and the words of its line where the line shows.
    def day_lines(html = response.body)
      Nokogiri::HTML(html).css('[data-conversation-post]').map do |item|
        line = item.at_css('[data-conversation-day-line]')
        [item['data-conversation-day'], (line.text.strip unless line['class'].to_s.split.include?('hidden'))]
      end
    end

    it 'names each day once, above its first post, and each post by its clock' do
      as(ben).get conversation_frame_path

      expect(day_lines).to eq([['2026-03-04', first_day], ['2026-03-04', nil], ['2026-03-05', second_day], ['2026-03-05', nil]])
      clocks = page.css('[data-conversation-post] time')
      expect(clocks.map { |clock| clock.text.strip }).to eq(%w[09:05 12:05 09:05 09:25])
      # The whole moment stays at the clock, for a pointer and for a program.
      expect(clocks.first['datetime']).to eq(morning.iso8601)
      expect(clocks.first['title']).to include(I18n.l(morning, format: :stamp, locale: :de))
      # No post repeats the date beside its clock.
      expect(page.css('[data-conversation-post] time').map(&:text).join).not_to include('2026')
    end

    # The page names days and clocks in the reader's zone (ReaderTimeZone), as the mail about
    # the posts does: in the zone of the application the second post opened a day of its own.
    it 'names the days and the clocks in the zone of the reader' do
      utc = ActiveSupport::TimeZone['UTC']
      moments = [utc.local(2026, 3, 4, 20), utc.local(2026, 3, 5, 2, 30), utc.local(2026, 3, 5, 14), utc.local(2026, 3, 5, 15)]
      in_org { posts.zip(moments).each { |post, moment| post.update_columns(created_at: moment) } }
      ben.update!(timezone: 'America/New_York')

      as(ben).get conversation_frame_path

      expect(day_lines).to eq([['2026-03-04', first_day], ['2026-03-04', nil], ['2026-03-05', second_day], ['2026-03-05', nil]])
      expect(page.css('[data-conversation-post] time').map { |clock| clock.text.strip }).to eq(%w[15:00 21:30 09:00 10:00])
    end

    it 'names the day in the language of the page' do
      ben.update!(language_preference: 'en')

      as(ben).get conversation_frame_path

      expect(day_lines.first).to eq(['2026-03-04', I18n.l(Date.new(2026, 3, 4), locale: :en)])
    end

    it 'opens a day at the first post of every answer, whatever the page already shows' do
      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1), headers: stream_headers
      expect(day_lines).to eq([['2026-03-04', first_day], ['2026-03-05', second_day], ['2026-03-05', nil]])

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, before: 3), headers: stream_headers
      expect(day_lines).to eq([['2026-03-04', first_day], ['2026-03-04', nil]])

      newest = posts.last
      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Heute' }, seen_up_to: newest.id, after: newest.position }, headers: stream_headers
      today = Time.use_zone(ben.time_zone) { Time.zone.today }
      expect(day_lines).to eq([[today.iso8601, I18n.l(today, locale: :de)]])
    end
  end

  describe 'starting a conversation' do
    def offered = people_field_offered(page)

    def start(as_user, **fields)
      as(as_user).post organisation_conversations_path(organisation), params: { conversation: { body: 'Guten Morgen' }.merge(fields) }
    end

    it 'offers a member the people they may see and the account admins, not the whole organisation' do
      as(ben).get new_organisation_conversation_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(offered).to match_array([ada.id, dora.id, finn.id])
      expect(response.body).not_to include('Cleo Fremd')
    end

    it 'offers an account admin every active member but themselves' do
      as(ada).get new_organisation_conversation_path(organisation)

      expect(offered).to match_array([ben.id, cleo.id, dora.id, finn.id])
    end

    it 'starts a conversation with the chosen people and leads to it' do
      expect { start(ben, recipient_ids: [finn.id, ada.id], title: 'Rückfrage') }
        .to change { in_org { Conversation.count } }.by(1)

      started = in_org { Conversation.order(:created_at).last }
      expect(response).to redirect_to(organisation_conversation_path(organisation, started))
      in_org do
        expect(started).to have_attributes(title: 'Rückfrage', creator_id: ben.id, project_id: nil)
        expect(started.conversation_participants.pluck(:user_id)).to match_array([ben.id, finn.id, ada.id])
        expect(started.conversation_posts.sole.plain_text_version).to eq('Guten Morgen')
        expect(Notification.where(notifiable: started).pluck(:recipient_id)).to match_array([finn.id, ada.id])
      end
    end

    it 'refuses without anybody to write to, and keeps what was typed' do
      before = written

      start(ben, title: 'Rückfrage', recipient_ids: [])

      expect(response).to have_http_status(:unprocessable_content)
      expect(page.at_css('#conversation-form-error').text).to include(I18n.t('services.actors.conversations.no_recipients'))
      expect(page.at_css('#conversation_title')['value']).to eq('Rückfrage')
      expect(page.at_css('#conversation_body').text).to include('Guten Morgen')
      expect(written).to eq(before)
    end

    it 'refuses the id of a member the person may not see exactly like the id of nobody' do
      before = written

      start(ben, recipient_ids: [cleo.id])
      hidden = [response.status, page.at_css('#conversation-form-error').text]
      start(ben, recipient_ids: [SecureRandom.uuid])
      nobody = [response.status, page.at_css('#conversation-form-error').text]

      expect(hidden).to eq(nobody)
      expect(hidden.first).to eq(422)
      expect(written).to eq(before)
    end

    it 'refuses a member of another organisation and a deactivated member' do
      outsider = create(:user)
      in_org(other_organisation) { create(:membership, user: outsider, organisation: other_organisation, active: true) }
      Membership.where(user_id: finn.id, organisation_id: organisation.id).update_all(active: false)
      before = written

      [outsider, finn].each do |nobody|
        start(ada, recipient_ids: [nobody.id])
        expect(response).to have_http_status(:unprocessable_content)
      end
      expect(written).to eq(before)
    end

    it 'refuses an empty message' do
      before = written

      start(ben, body: '  ', recipient_ids: [ada.id])

      expect(response).to have_http_status(:unprocessable_content)
      expect(written).to eq(before)
    end
  end

  describe 'a reply' do
    def reply(as_user, body, **fields)
      as(as_user).post organisation_conversation_posts_path(organisation, conversation),
                       params: { post: { body: body } }.merge(fields), headers: stream_headers
    end

    it 'writes the post, appends it and hands back an empty field that names it as shown' do
      first = posts.first

      reply(ben, 'Passt so.', seen_up_to: first.id, after: first.position)

      expect(response).to have_http_status(:ok)
      written_post = posts.last
      expect(written_post).to have_attributes(user_id: ben.id, position: 2, plain_text_version: 'Passt so.')
      stream = Nokogiri::HTML(response.body)
      expect(stream.css('[data-conversation-post]').pluck('data-post-id')).to eq([written_post.id])
      expect(stream.at_css('#conversation_composer input[name="seen_up_to"]')['value']).to eq(written_post.id)
      expect(stream.at_css('#conversation_composer textarea').text.strip).to eq('')
      expect(row_of(ada)).to have_attributes(state: 'queued', group_count: 1)
    end

    it 'reads for the author what their page had shown, and nothing more' do
      first = posts.first
      unseen = write(ada, 'Noch eine')

      reply(ben, 'Antwort auf die erste', seen_up_to: first.id, after: first.position)

      expect(read_mark(ben)).to eq(first.position)
      expect(row_of(ben)).to have_attributes(state: 'queued', group_count: 1)
      expect(row_of(ben).payload).to include('post_ids' => [unseen.id])
    end

    it 'reads nothing for a reply that names no shown post' do
      reply(ben, 'Ohne Angabe')

      expect(read_mark(ben)).to eq(0)
      expect(row_of(ben)).to have_attributes(state: 'queued', group_count: 1)
    end

    # Two people write at once from pages that both showed the first post: the
    # answer to the second reply carries the other's post as well, in order.
    it 'brings along what somebody else wrote since the page was drawn' do
      first = posts.first
      reply(ada, 'Adas Nachtrag', seen_up_to: first.id, after: first.position)

      reply(ben, 'Bens Antwort', seen_up_to: first.id, after: first.position)

      stream = Nokogiri::HTML(response.body)
      expect(stream.css('[data-conversation-post]').map { |item| item['data-position'].to_i }).to eq([2, 3])
      expect(stream.css('[data-conversation-post-body]').map { |body| body.text.strip }).to eq(['Adas Nachtrag', 'Bens Antwort'])
      expect(posts.map(&:position)).to eq([1, 2, 3])
      # Ben's page had not shown Ada's post when he replied: it stays unread for him.
      expect(row_of(ben).payload['post_ids']).to eq([posts[1].id])
    end

    # After a long gap the answer is one page of posts and stops before the
    # reply; a live answer draws the rest. The page then took its own reply
    # for a post that arrived by itself, and booked its read as the page's.
    it 'names the post it wrote, also when the answer stops before it' do
      stub_const('Conversations::Timeline::DEFAULT_LIMIT', 2)
      first = posts.first
      Prosopite.pause { 3.times { |index| write(ada, "Nachricht #{index + 2}") } }

      reply(ben, 'Endlich', seen_up_to: first.id, after: first.position)

      written_post = posts.last
      expect(written_post).to have_attributes(user_id: ben.id, position: 5)
      expect(response.headers['X-Conversation-Sent']).to eq(written_post.id)
      stream = Nokogiri::HTML(response.body)
      expect(stream.css('[data-conversation-post]').map { |item| item['data-position'].to_i }).to eq([2, 3])
    end

    it 'keeps the text and says why when the reply is refused' do
      before = written

      reply(ben, '   ')

      expect(response).to have_http_status(:unprocessable_content)
      expect(Nokogiri::HTML(response.body).at_css('#conversation-composer-error').text)
        .to include(I18n.t('views.organisations.conversations.composer.not_sent'))
      expect(written).to eq(before)
      expect(response.headers['X-Conversation-Sent']).to be_nil
    end

    # A page drawn for a phone has a reply field where Enter is a new line. The
    # answer to a reply draws a fresh field, from what the reply sent: until
    # 2026-11-30 the form did not say which page it stood on, the fresh field
    # was the desk's, and the next Enter on the phone sent half a message.
    describe 'from a page drawn for a phone' do
      def composer(html = response.body) = Nokogiri::HTML(html).at_css('#conversation_composer')
      def enter_sends?(html = response.body) = composer(html).at_css('textarea')['data-action'].include?('submitOnEnter')
      def hint(html = response.body) = composer(html).at_css('#conversation-composer-hint').text.strip

      # What a browser sends with the form: its hidden fields, as the page drew them.
      def form_fields(html = response.body)
        composer(html).css('form input[type="hidden"]').to_h { |field| [field['name'], field['value']] }
                      .slice('seen_up_to', 'after', 'viewport')
      end

      it 'keeps the field of a phone after a reply and after a refusal' do
        as(ben).get conversation_path(viewport: 'mobile')
        expect(enter_sends?).to be(false)
        expect(hint).to eq(I18n.t('views.organisations.conversations.composer.hint_button'))

        reply(ben, 'Vom Telefon', **form_fields.symbolize_keys)
        expect(response).to have_http_status(:ok)
        expect(enter_sends?).to be(false)
        expect(hint).to eq(I18n.t('views.organisations.conversations.composer.hint_button'))

        # And the reply after that one, from the field the answer drew.
        reply(ben, '   ', **form_fields.symbolize_keys)
        expect(response).to have_http_status(:unprocessable_content)
        expect(enter_sends?).to be(false)
        expect(hint).to eq(I18n.t('views.organisations.conversations.composer.hint_button'))
        expect(form_fields).to include('viewport' => 'mobile')
      end

      it 'keeps the field of a desk on a desk, where Enter sends' do
        as(ben).get conversation_frame_path
        expect(enter_sends?).to be(true)

        reply(ben, 'Vom Schreibtisch', **form_fields.symbolize_keys)

        expect(enter_sends?).to be(true)
        expect(hint).to eq(I18n.t('views.organisations.conversations.composer.hint_enter'))
      end
    end

    it 'refuses a reply that names a post of another conversation as shown, and writes nothing' do
      elsewhere = in_org do
        Actors::StartConversation.call(organisation: organisation, current_user: ada,
                                       params: { body: 'Anderswo', recipient_ids: [dora.id] }).resource.conversation_posts.sole
      end
      before = written

      reply(ben, 'Antwort', seen_up_to: elsewhere.id)

      expect(response).to have_http_status(:unprocessable_content)
      expect(written).to eq(before)
    end

    it 'answers somebody who does not take part 404 and writes nothing' do
      before = written

      [dora, finn].each do |outsider|
        reply(outsider, 'Ich lese mit')
        expect(response).to have_http_status(:not_found)
      end
      expect(written).to eq(before)
    end
  end

  describe 'the read of what a page showed' do
    # The token by which the page that sends the read names the list it draws.
    let(:list_scope) { "#{'c0ffee' * 5}ab" }

    def say_shown(as_user, up_to, **named)
      as(as_user).patch read_organisation_conversation_path(organisation, conversation), params: { up_to: up_to, **named },
                                                                                         headers: stream_headers
    end

    it 'reads the row when the newest post was shown, and sends the new count' do
      say_shown(ben, posts.last.id)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('nav_notifications_count')
      expect(row_of(ben).state).to eq('read')
      expect(read_mark(ben)).to eq(1)
    end

    # The list beside an open conversation follows the read: the answer draws the row of
    # this conversation again, through the rule, with what is unread now and its newest
    # message, and both numbers of the navigation.
    def streamed(target, by: 'target')
      found = Nokogiri::HTML5.fragment(response.body).css('turbo-stream').select { |stream| stream[by] == target }
      expect(found.size).to eq(1), "expected one stream for #{target}, got #{found.size}"
      expect(found.first['action']).to eq('replace')
      roots = Nokogiri::HTML5.fragment(found.first.at_css('template').inner_html).element_children
      expect(roots.size).to eq(1)
      roots.first
    end

    # The row of the conversation, drawn into the list the read named and no other.
    def streamed_row = streamed("[data-conversation-list-scope='#{list_scope}'] #conversation_row_#{conversation.id}", by: 'targets')

    it 'draws the row of the list again, read, beside both numbers of the navigation' do
      unread_ticket_rows(recipient: ben, project: project, count: 2)
      Prosopite.pause do
        in_org do
          Actors::StartConversation.call(organisation: organisation, current_user: ada,
                                         params: { body: 'Noch eine', recipient_ids: [ben.id] })
        end
      end

      say_shown(ben, posts.last.id, list_scope: list_scope)

      expect(response).to have_http_status(:ok)
      row = streamed_row
      expect([row.name, row['id'], row['data-conversation-row']]).to eq(['li', "conversation_row_#{conversation.id}", conversation.id])
      expect(row.at_css('.people-row__name').text).to eq(title)
      expect(row.at_css('[data-conversation-last]').text.strip).to eq("Ada Autorin: #{first_text}")
      expect(row.at_css('a')['href']).to eq(organisation_conversations_path(organisation, conversation: conversation.id))
      expect(row['data-unread']).to be_nil
      expect(row.at_css('[data-conversation-dot]')).to be_nil
      expect(row.at_css('[data-conversation-unread]')).to be_nil
      # Two unread rows about tickets stay two, two unread conversations are one now.
      expect(streamed('nav_notifications_count')['data-notification-count-listener-count-value']).to eq('2')
      expect(streamed('nav_messages_count')['data-notification-count-listener-count-value']).to eq('1')
      expect(streamed('notification_count_data')['data-notification-count-data-messages-value']).to eq('1')
    end

    it 'draws the row with what is still unread after a read up to an older message' do
      shown = posts.last
      write(ada, 'Später geschrieben')

      say_shown(ben, shown.id, list_scope: list_scope)

      expect(response).to have_http_status(:ok)
      row = streamed_row
      expect(row['data-unread']).not_to be_nil
      expect(row.at_css('[data-conversation-dot]')).to be_present
      expect(row.at_css('[data-conversation-unread]').text).to eq(I18n.t('views.organisations.conversations.index.unread', count: 1))
      expect(row.at_css('[data-conversation-last]').text.strip).to eq('Ada Autorin: Später geschrieben')
      expect(streamed('nav_messages_count')['data-notification-count-listener-count-value']).to eq('1')
    end

    # The conversation's own page and a phone have no list beside them and name none:
    # their read is answered with the numbers alone, and nothing about the row is read.
    it 'draws no row for a read that names no list' do
      say_shown(ben, posts.last.id)

      expect(response).to have_http_status(:ok)
      targets = Nokogiri::HTML5.fragment(response.body).css('turbo-stream').map { |stream| stream['target'] || stream['targets'] }
      expect(targets).to contain_exactly('nav_notifications_count', 'nav_messages_count', 'notification_count_data')
      expect(response.body).not_to include(title)
      expect(row_of(ben).state).to eq('read')
    end

    it 'reads only up to the post that was shown' do
      shown = posts.last
      later = write(ada, 'Später')

      say_shown(ben, shown.id)

      expect(read_mark(ben)).to eq(shown.position)
      expect(row_of(ben)).to have_attributes(state: 'queued', group_count: 1)
      expect(row_of(ben).payload).to include('post_ids' => [later.id])
    end

    it 'reads nothing without a post, with the id of nothing or with a post of another conversation' do
      elsewhere = in_org do
        Actors::StartConversation.call(organisation: organisation, current_user: ada,
                                       params: { body: 'Anderswo', recipient_ids: [dora.id] }).resource.conversation_posts.sole
      end

      [nil, '', SecureRandom.uuid, 'abc', elsewhere.id].each do |up_to|
        say_shown(ben, up_to)
        expect(response).to have_http_status(:unprocessable_content), "#{up_to.inspect} answered #{response.status}"
      end
      expect(row_of(ben).state).to eq('queued')
      expect(read_mark(ben)).to eq(0)
    end

    it 'answers somebody who does not take part 404' do
      say_shown(dora, posts.last.id)

      expect(response).to have_http_status(:not_found)
    end
  end

  # A page was open, then the participation ended: the page is still on the
  # screen, and every request it can send answers like a conversation that does
  # not exist. Nothing is written, nothing more is shown.
  describe 'a page that was open when the access went' do
    it 'answers 404 at every door of the conversation and writes nothing, after the participation ended' do
      as(ben).get conversation_frame_path
      expect(response).to have_http_status(:ok)
      shown = posts.last
      write(ada, 'Nach dem Ausscheiden geschrieben')
      in_org { ConversationParticipant.where(conversation_id: conversation.id, user_id: ben.id).delete_all }
      before = written

      {
        'the page' => -> { get conversation_path },
        'new posts' => -> { get timeline_organisation_conversation_path(organisation, conversation, after: shown.position), headers: stream_headers },
        'a reply' => lambda {
          post organisation_conversation_posts_path(organisation, conversation),
               params: { post: { body: 'Noch schnell' }, seen_up_to: shown.id, after: shown.position }, headers: stream_headers
        },
        'a read' => -> { patch read_organisation_conversation_path(organisation, conversation), params: { up_to: shown.id }, headers: stream_headers }
      }.each do |door, request|
        sign_in ben
        request.call
        expect(response).to have_http_status(:not_found), "#{door} answered #{response.status}"
        expect(controller.instance_variable_get(:@conversation)).to be_nil
        expect(controller.instance_variable_get(:@page)).to be_nil
      end
      expect(written).to eq(before)

      as(ben).get organisation_conversations_path(organisation)
      expect(page.css('[data-conversation-row]')).to be_empty
    end

    it 'shows and writes nothing after the membership was deactivated' do
      as(ben).get conversation_frame_path
      shown = posts.last
      Membership.where(user_id: ben.id, organisation_id: organisation.id).update_all(active: false)
      before = written

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Noch schnell' }, seen_up_to: shown.id }, headers: stream_headers
      expect(response.status).to be >= 300
      as(ben).get conversation_frame_path
      expect(response.status).to be >= 300
      expect(response.body).not_to include('Vertraulich-Okapi')

      expect(written).to eq(before)
    end

    # What the open page asks at the next signal. A deactivated member is sent
    # to the organisation picker in front of every controller of an
    # organisation, so this is a redirect and not the 404 of an ended
    # participation. The page does not follow it and does not draw it: it
    # leaves (conversation_live_controller, spec/system/conversations_spec.rb).
    it 'answers the live load of a member who was deactivated with the way out, and nothing of the conversation' do
      as(ben).get conversation_frame_path
      write(ada, 'Nach der Sperre geschrieben')
      Membership.where(user_id: ben.id, organisation_id: organisation.id).update_all(active: false)

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1),
                  headers: stream_headers.merge('X-Requested-With' => 'XMLHttpRequest')

      expect(response).to redirect_to(select_organisation_path)
      expect(response.body).not_to include('Nach der Sperre geschrieben')
      expect(controller.instance_variable_get(:@page)).to be_nil
    end
  end

  # The page listens to the stream of the conversation, which carries a stamp
  # and nothing else (Conversations::LiveSignal, its own spec reads the payload),
  # through the channel that asks the read rule (Conversations::LiveChannel, its
  # own spec). Every post carries the stamp of its position, so the newest post
  # on the page is the stamp of what the page shows, whichever answer drew it.
  describe 'the live signal' do
    def stamp_at(position) = Conversations::LiveSignal.stamp(conversation_id: conversation.id, position: position)
    def stream(html = response.body) = Nokogiri::HTML(html)
    def seen_up_to_field(html = response.body) = stream(html).at_css('input[name="seen_up_to"]')
    def after_field(html = response.body) = stream(html).at_css('input[name="after"]')

    it 'draws the page with a stream source of the channel, the stamp of the newest post and the stamp on every post' do
      write(ada, 'Zweite Nachricht')

      as(ben).get conversation_frame_path

      live = page.at_css('[data-controller~="conversation-live"]')
      expect(live['data-conversation-live-url-value']).to eq(timeline_organisation_conversation_path(organisation, conversation, conversation_view: live['data-conversation-view']))
      expect(live['data-conversation-live-empty-stamp-value']).to eq(stamp_at(0))
      expect(live['data-action']).to include('conversation-read:read->conversation-live#read')
      source = live.at_css('turbo-cable-stream-source')
      expect(source['channel']).to eq('Conversations::LiveChannel')
      expect(source['data-conversation-id']).to eq(conversation.id)
      expect(page.at_css('#conversation_live_signal')['data-stamp']).to eq(stamp_at(2))
      expect(page.css('[data-conversation-post]').to_h { |item| [item['data-position'].to_i, item['data-conversation-live-stamp']] })
        .to eq(1 => stamp_at(1), 2 => stamp_at(2))
      expect(page.at_css('#conversation_live_notice')['role']).to eq('status')
      expect(page.at_css('#conversation_live_notice a[data-conversation-live-target="notice"]')['hidden']).not_to be_nil
    end

    # Until 2026-11-30 the page carried a stream name signed by Turbo, which
    # opened the stream through Turbo::StreamsChannel without the rule, for
    # good, to whoever copied it.
    it 'hands out no signed name of the stream of the conversation' do
      as(ben).get conversation_path(viewport: 'mobile')

      sources = page.at_css('[data-controller~="conversation-live"]').css('turbo-cable-stream-source')
      expect(sources.size).to eq(1)
      expect(sources.first['signed-stream-name']).to be_nil
      # The layout's own streams (the badge) are signed; none of them names this one.
      names = page.css('turbo-cable-stream-source[signed-stream-name]')
                  .map { |item| Turbo.signed_stream_verifier.verified(item['signed-stream-name']) }
      expect(names).not_to include(Conversations::LiveSignal.stream(conversation.id))
      expect(response.body).not_to include(Conversations::LiveSignal.stream(conversation.id))
    end

    it 'gives the line its words for one and for more, in the language of the page' do
      as(ben).get conversation_frame_path

      live = page.at_css('[data-controller~="conversation-live"]')
      expect(live['data-conversation-live-arrived-one-value']).to eq(I18n.t('views.organisations.conversations.show.arrived.one'))
      expect(live['data-conversation-live-arrived-other-value']).to eq(I18n.t('views.organisations.conversations.show.arrived.other'))
      # The template keeps its placeholder: the controller fills in the count.
      expect(live['data-conversation-live-arrived-other-value']).to match(/%\{count\}/)
    end

    it "marks the reader's own posts, which are no news to them" do
      write(ben, 'Eigene Antwort')
      write(ada, 'Dritte Nachricht')

      as(ben).get conversation_frame_path

      own = page.css('[data-conversation-post]').to_h { |item| [item['data-position'].to_i, item.key?('data-conversation-post-own')] }
      expect(own).to eq(1 => false, 2 => true, 3 => false)
    end

    it 'answers the question of the signal with what came since, and moves only where a reply continues from' do
      write(ada, 'Zweite Nachricht')
      write(ben, 'Eigene Antwort')
      write(ada, 'Dritte Nachricht')

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers

      expect(stream.css('[data-conversation-post]').map { |item| item['data-position'].to_i }).to eq([2, 3, 4])
      expect(stream.css('[data-conversation-post]').last['data-conversation-live-stamp']).to eq(stamp_at(4))
      expect(Nokogiri::HTML(response.body).css('turbo-stream[action="replace"]').pluck('targets')).to include(end_with(' #conversation_after'))
      expect(after_field['value']).to eq('4')
      expect(response.headers['X-Conversation-Newer']).to be_nil
      # The line is the page's: no answer writes it.
      expect(response.body).not_to include('conversation_live_notice')
    end

    # A post that arrived by itself was drawn, not seen. A reply books a read up
    # to seen_up_to, so a live answer must not move it: a reader who scrolled
    # up and replied would have read what stood below the fold.
    it 'leaves seen_up_to alone in a live answer, and moves it for a click on "load new"' do
      write(ada, 'Zweite Nachricht')

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers
      expect(seen_up_to_field).to be_nil
      expect(Nokogiri::HTML(response.body).css('turbo-stream').pluck('targets')).not_to include(end_with(' #conversation_shown'))

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1), headers: stream_headers
      expect(Nokogiri::HTML(response.body).css('turbo-stream[action="replace"]').pluck('targets')).to include(end_with(' #conversation_shown'))
      expect(seen_up_to_field['value']).to eq(posts.last.id)
    end

    it 'books no read for a message that only arrived: the reply names what the reader had seen' do
      first = posts.first
      arrived = write(ada, 'Unter dem Rand angekommen')
      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers

      # The page's reply form still names the first post, as the live answer left it.
      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Antwort von oben' }, seen_up_to: first.id, after: after_field['value'] },
                   headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(read_mark(ben)).to eq(first.position)
      expect(read_mark(ben)).to be < arrived.position
      expect(row_of(ben)).to be_unread
    end

    # "Drawn, not seen" has to hold for every reply, not only for the first.
    # Until 2026-11-30 the answer to a reply named its own newest post as shown,
    # whatever stood between: the SECOND reply from a page that had only drawn
    # two messages booked a read past both.
    it 'keeps what the reader had seen in the reply field after a reply, so the next reply reads no more either' do
      first = posts.first
      arrived = write(ada, 'Unter dem Rand angekommen')
      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Erste Antwort von oben' }, seen_up_to: first.id, after: after_field['value'] },
                   headers: stream_headers

      expect(seen_up_to_field['value']).to eq(first.id)
      expect(after_field['value']).to eq('3')

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Zweite Antwort von oben' }, seen_up_to: seen_up_to_field['value'],
                             after: after_field['value'] },
                   headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(read_mark(ben)).to eq(first.position)
      expect(read_mark(ben)).to be < arrived.position
      expect(row_of(ben)).to be_unread
      expect(seen_up_to_field['value']).to eq(first.id)
    end

    # The page said it showed the message (conversation-read booked the read),
    # and the reply field still names the older post, because no answer of the
    # server moves it for a live arrival. The read mark is what counts.
    it 'names the newest post of the answer again once the read is booked up to what the page showed' do
      first = posts.first
      arrived = write(ada, 'Angekommen und gesehen')
      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers
      live_after = after_field['value']
      as(ben).patch read_organisation_conversation_path(organisation, conversation), params: { up_to: arrived.id }

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Antwort nach dem Lesen' }, seen_up_to: first.id, after: live_after },
                   headers: stream_headers

      expect(seen_up_to_field['value']).to eq(posts.last.id)
      expect(read_mark(ben)).to eq(arrived.position)
    end

    it 'names the newest post of the answer when the page had shown everything, as a reply always did' do
      first = posts.first

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Passt so.' }, seen_up_to: first.id, after: first.position }, headers: stream_headers

      expect(seen_up_to_field['value']).to eq(posts.last.id)
      expect(after_field['value']).to eq('2')
    end

    it 'names nothing as shown after a reply that said nothing about what its page showed' do
      write(ada, 'Zweite Nachricht')

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Von Hand geschickt' } }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(seen_up_to_field['value']).to be_blank
      expect(read_mark(ben)).to eq(0)
    end

    # A live load is the page's question, not the person's: it keeps no session
    # alive and does not say the person was here. (With Rack::Attack in front,
    # which loads the user first: spec/requests/conversation_live_throttle_spec.rb.)
    it 'leaves the session and the presence alone for a live load, and ends a session that timed out' do
      as(ben).get conversation_frame_path
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expires_at = response.parsed_body.fetch('expires_at')
      seen = ben.reload.last_seen_at

      travel 20.minutes
      get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers
      expect(response).to have_http_status(:ok)
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expect(response.parsed_body.fetch('expires_at')).to eq(expires_at)
      expect(ben.reload.last_seen_at).to eq(seen)

      # A click is the person's own, and counts.
      get timeline_organisation_conversation_path(organisation, conversation, after: 1), headers: stream_headers
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expect(Time.zone.parse(response.parsed_body.fetch('expires_at'))).to be > Time.zone.parse(expires_at)
      expect(ben.reload.last_seen_at).to be > seen

      travel ben.timeout_in + 1.second
      get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1),
          headers: stream_headers.merge('X-Requested-With' => 'XMLHttpRequest')
      expect(response).to have_http_status(:unauthorized)
    end

    # Without Rack::Attack in front (an instance may run without it, and in the public demo
    # its bucket loads nobody) the first to load the user is the controller of the
    # conversations. It has to leave the session clock alone as well: once the route of the
    # conversations loaded the user before the controller said so, and a live load kept an
    # abandoned page signed in.
    it 'leaves the session alone for a live load also without Rack::Attack in front' do
      allow(Rack::Attack).to receive(:enabled).and_return(false)
      as(ben).get conversation_frame_path
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expires_at = response.parsed_body.fetch('expires_at')

      travel 20.minutes
      get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers
      expect(response).to have_http_status(:ok)
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expect(response.parsed_body.fetch('expires_at')).to eq(expires_at)

      # A click is the person's own, and counts.
      get timeline_organisation_conversation_path(organisation, conversation, after: 1), headers: stream_headers
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expect(Time.zone.parse(response.parsed_body.fetch('expires_at'))).to be > Time.zone.parse(expires_at)
    end

    # A post a live load drew stands on screen, and the page books the read:
    # the page's request as well, said by the page (live=1). Until 2026-11-30
    # it was an ordinary request, and an open page nobody sat at stayed signed
    # in, and its person shown as being there, for as long as others wrote.
    it 'leaves the session and the presence alone for the read of a post that arrived by itself, and books the read' do
      as(ben).get conversation_frame_path
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expires_at = response.parsed_body.fetch('expires_at')
      seen = ben.reload.last_seen_at
      arrived = write(ada, 'Kam von selbst')

      travel 20.minutes
      patch read_organisation_conversation_path(organisation, conversation, live: 1),
            params: { up_to: arrived.id }, headers: stream_headers
      expect(response).to have_http_status(:ok)
      expect(read_mark(ben)).to eq(arrived.position)
      expect(row_of(ben).state).to eq('read')
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expect(response.parsed_body.fetch('expires_at')).to eq(expires_at)
      expect(ben.reload.last_seen_at).to eq(seen)

      # The read of what the person opened or asked for is theirs, and counts.
      patch read_organisation_conversation_path(organisation, conversation),
            params: { up_to: arrived.id }, headers: stream_headers
      get session_touch_path(check: 1), headers: { 'Accept' => 'application/json' }
      expect(Time.zone.parse(response.parsed_body.fetch('expires_at'))).to be > Time.zone.parse(expires_at)
      expect(ben.reload.last_seen_at).to be > seen

      travel ben.timeout_in + 1.second
      patch read_organisation_conversation_path(organisation, conversation, live: 1),
            params: { up_to: arrived.id }, headers: stream_headers.merge('X-Requested-With' => 'XMLHttpRequest')
      expect(response).to have_http_status(:unauthorized)
    end

    # The page's word decides the session clock and nothing else: who reads,
    # and up to where, is asked as for every read.
    it 'checks the read of a post that arrived by itself like every read' do
      first = posts.first

      as(dora).patch read_organisation_conversation_path(organisation, conversation, live: 1),
                     params: { up_to: first.id }, headers: stream_headers
      expect(response).to have_http_status(:not_found)

      as(ben).patch read_organisation_conversation_path(organisation, conversation, live: 1),
                    params: { up_to: SecureRandom.uuid }, headers: stream_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(read_mark(ben)).to eq(0)
    end

    # On a host of its own an organisation sends a page without a session to
    # the login hand-off: session/start, then the main host. A live load that
    # followed that walk ended on another host, failed like the network does,
    # and was asked again without end, each round with a new hand-off cookie.
    # The page asks as a script, and a script gets a plain 401.
    it 'answers a live load without a session 401 on an organisation host, and starts no hand-off' do
      allow(Organisations::Hosts).to receive(:parent_domain).and_return('example.test')
      OrganisationSubdomain.create!(organisation: organisation, subdomain: 'kunde')
      host! 'kunde.example.test'
      live = timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1)

      get live, headers: stream_headers.merge('X-Requested-With' => 'XMLHttpRequest')
      expect(response).to have_http_status(:unauthorized)
      expect(response.location).to be_nil

      # The same address without the word of a script is a page, and takes the walk.
      get live, headers: stream_headers
      expect(response.location).to eq("http://kunde.example.test#{session_handoff_start_path(to: live)}")
    end

    it 'says when more posts stand behind a live answer, and only then' do
      stub_const('Conversations::Timeline::DEFAULT_LIMIT', 2)
      Prosopite.pause { 3.times { |index| write(ada, "Nachricht #{index + 2}") } }

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers
      expect(stream.css('[data-conversation-post]').map { |item| item['data-position'].to_i }).to eq([2, 3])
      expect(response.headers['X-Conversation-Newer']).to eq('1')

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 3, live: 1), headers: stream_headers
      expect(response.headers['X-Conversation-Newer']).to be_nil

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1), headers: stream_headers
      expect(response.headers['X-Conversation-Newer']).to be_nil
    end

    it 'answers nothing when nothing came' do
      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/vnd.turbo-stream.html')
      expect(response.body.strip).to eq('')
    end

    it 'stamps the posts of the answer to a reply, and leaves the line to the page' do
      first = posts.first

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Passt so.' }, seen_up_to: first.id, after: first.position }, headers: stream_headers

      expect(stream.css('[data-conversation-post]').map { |item| item['data-conversation-live-stamp'] }).to eq([stamp_at(2)])
      expect(response.body).not_to include('conversation_live_notice')
    end

    it 'sends the signal after a reply, with the stamp of the new post' do
      ActionCable.server.pubsub.clear

      as(ben).post organisation_conversation_posts_path(organisation, conversation),
                   params: { post: { body: 'Passt so.' } }, headers: stream_headers

      sent = ActionCable.server.pubsub.broadcasts(Conversations::LiveSignal.stream(conversation.id))
      expect(sent.size).to eq(1)
      expect(sent.first).to include(stamp_at(2))
      expect(sent.first).not_to include('Passt so')
    end

    it 'answers the question of somebody whose participation ended 404' do
      write(ada, 'Nach dem Ausscheiden geschrieben')
      in_org { ConversationParticipant.where(conversation_id: conversation.id, user_id: ben.id).delete_all }

      as(ben).get timeline_organisation_conversation_path(organisation, conversation, after: 1, live: 1), headers: stream_headers

      expect(response).to have_http_status(:not_found)
      expect(controller.instance_variable_get(:@page)).to be_nil
    end
  end

  describe 'from the inbox' do
    # The row is no row of the inbox list; its address (a mail
    # carries it) leads to the list of the conversations with the conversation in the lane.
    it 'leads from the address of the row to the conversation in the lane of the list, and reads nothing on the way' do
      row = row_of(ben)

      as(ben).get open_organisation_notification_path(organisation, row)

      expect(response).to have_http_status(:see_other)
      expect(response.location).to end_with(organisation_conversations_path(organisation, conversation: conversation.id))
      expect(row.reload).to have_attributes(state: 'queued', read_at: nil)
      expect(read_mark(ben)).to eq(0)

      get response.location
      expect(response).to have_http_status(:ok)
      expect(page.at_css('turbo-frame#ticket_pane turbo-frame#ticket_display_frame')['src'])
        .to eq(conversation_path(frame: 'content', frame_id: 'ticket_display_frame'))
      # The frame the lane loads next reads nothing either: the page says what it showed.
      get conversation_path(frame: 'content', frame_id: 'ticket_display_frame'), headers: { 'Turbo-Frame' => 'ticket_display_frame' }
      expect(response).to have_http_status(:ok)
      expect(row.reload).to have_attributes(state: 'queued', read_at: nil)
      expect(read_mark(ben)).to eq(0)
    end

    it 'refuses the address of a row to somebody who left, and names no conversation' do
      row = row_of(ben)
      in_org { ConversationParticipant.where(conversation_id: conversation.id, user_id: ben.id).delete_all }

      as(ben).get open_organisation_notification_path(organisation, row)

      expect(response.location.to_s).not_to include(conversation.id)
      expect(response.location.to_s).not_to include('/conversations')
    end
  end

  # Ben is a member of Nord and of Süd, an organisation nobody switched conversations on
  # in: the navigation of both names the conversations.
  describe 'an organisation nobody switched on' do
    let(:sued_role) { in_org(other_organisation) { create(:admin_role, organisation: other_organisation) } }
    let(:sued_conversation) do
      Prosopite.pause do
        in_org(other_organisation) do
          create(:membership, user: ada, organisation: other_organisation, role: sued_role, active: true)
          create(:membership, user: ben, organisation: other_organisation, role: sued_role, active: true)
          result = Actors::StartConversation.call(
            organisation: other_organisation, current_user: ada,
            params: { title: 'Lager-Erdmännchen', body: 'Süd: die Lieferung kommt.', recipient_ids: [ben.id] }
          )
          result.success? ? result.resource : raise(result.errors.to_s)
        end
      end
    end

    before { sued_conversation }

    it 'names the conversations in the sidebar and on the "Mehr" page of both organisations' do
      nord_link = "a[href='#{organisation_conversations_path(organisation)}']"
      sued_link = "a[href='#{organisation_conversations_path(other_organisation)}']"

      as(ben).get organisation_notifications_path(organisation, state_filters: %w[read unread])
      expect(page.at_css(nord_link).text).to include(I18n.t('navigation.conversations'))
      as(ben).get organisation_mobile_more_path(organisation)
      expect(page.at_css(nord_link).text).to include(I18n.t('navigation.conversations'))

      as(ben).get organisation_notifications_path(other_organisation, state_filters: %w[read unread])
      expect(response).to have_http_status(:ok)
      expect(page.at_css(sued_link).text).to include(I18n.t('navigation.conversations'))
      as(ben).get organisation_mobile_more_path(other_organisation)
      expect(response).to have_http_status(:ok)
      expect(page.at_css(sued_link).text).to include(I18n.t('navigation.conversations'))
    end
  end

  # Nobody else reads the conversation (Conversation#state_for): a notice above the reply
  # field says who left, or names nobody, and the field is locked with the reason in its
  # hint line. The page and the actor ask the same question, so a reply sent anyway is
  # refused as before, its text kept. Every "alone" stands beside the same page drawn
  # open a moment before.
  describe 'a conversation nobody else reads' do
    # The word of the page the notice is drawn on: on the phone page its link to the
    # participants keeps it (ConversationsHelper#conversation_page_query).
    let(:page_query) { {} }

    def name_of(user) = user.display_name(mode: User::PreferenceStore::NAME_DISPLAY_DEFAULT)
    def notice_frame(doc = page, id = conversation.id) = doc.at_css("turbo-frame#alone_conversation_#{id}")
    def field(doc = page) = doc.at_css('#conversation_composer fieldset[data-conversation-head-target="field"]')
    def alone_text = I18n.t('services.actors.conversations.alone')
    def end_membership(user) = Membership.find_by!(user_id: user.id, organisation_id: organisation.id).destroy!
    def deactivate(user) = Membership.where(user_id: user.id, organisation_id: organisation.id).update_all(active: false)

    def expect_open(doc = page, id = conversation.id)
      expect(notice_frame(doc, id)['data-alone-state']).to eq('open')
      expect(notice_frame(doc, id).at_css('[data-conversation-alone]')).to be_nil
      expect(field(doc)['disabled']).to be_nil
      expect(field(doc).at_css('textarea#conversation_reply')).to be_present
      expect(field(doc).at_css('[data-conversation-alone-hint]').text.strip).to eq(alone_text)
    end

    def expect_alone(title_line, doc = page, id = conversation.id)
      frame = notice_frame(doc, id)
      expect(frame['data-alone-state']).to eq('alone')
      expect(frame.at_css('.inbox-lane-notice__title').text.strip).to eq(title_line)
      expect(frame.at_css('.inbox-lane-notice__body').text.strip)
        .to eq(I18n.t('views.organisations.conversations.alone.add_someone'))
      link = frame.at_css('a[data-conversation-alone-add]')
      expect(link.text.strip).to eq(I18n.t('views.organisations.conversations.head.add_person_label'))
      token = doc.at_css('[data-conversation-view]')['data-conversation-view']
      expect(link['href']).to eq(new_organisation_conversation_participant_path(organisation, id, conversation_view: token, **page_query))
      expect(link['data-turbo-frame']).to eq('_top')
      expect(link['data-turbo-stream']).to eq('true')
      expect(field(doc)['disabled']).not_to be_nil
      expect(field(doc).at_css('[data-conversation-alone-hint]').text.strip).to eq(alone_text)
      frame
    end

    { 'desk' => { frame: 'content' }, 'mobile' => { viewport: 'mobile' } }.each do |viewport, query|
      describe "drawn for the #{viewport}" do
        let(:page_query) { query.slice(:viewport) }

        def show(user, query) = as(user).get(conversation_path(**query))

        it 'names whose membership ended' do
          show(ada, query)
          expect_open

          in_org { end_membership(ben) }
          show(ada, query)

          expect(response).to have_http_status(:ok)
          expect_alone(I18n.t('views.organisations.conversations.show.system_entries.membership_ended', name: name_of(ben)))
        end

        it 'names who was removed by a participant' do
          show(ada, query)
          expect_open

          in_org do
            result = Actors::RemoveConversationParticipant.call(conversation: Conversation.find(conversation.id), person: ben,
                                                                current_user: ada)
            raise result.errors.to_s unless result.success?
          end
          show(ada, query)

          expect_alone(I18n.t('views.organisations.conversations.show.system_entries.membership_ended', name: name_of(ben)))
        end

        # A deactivation writes no entry and may be undone: the line names nobody, and the
        # head still lists the person.
        it 'names nobody when the other one is deactivated' do
          show(ada, query)
          expect_open

          in_org { deactivate(ben) }
          show(ada, query)

          frame = expect_alone(I18n.t('views.organisations.conversations.alone.nobody'))
          expect(frame.text).not_to include(ben.last_name)
          expect(page.at_css('#conversation_audience').text).to include(ben.last_name)
        end

        it 'shows neither while an invitation runs, and names nobody once its period here ended' do
          waiting = in_org do
            started = create(:conversation, creator: ada, title: 'Warte-Gnu')
            create(:conversation_participant, conversation: started, organisation: organisation, user: ada)
            invitation = create(:invitation, organisation: organisation, email: 'neu@example.com', sent_at: 1.hour.ago,
                                             conversation_only: true, inviter: ada)
            create(:conversation_invitation, conversation: started, invitation: invitation, sent_at: 1.hour.ago, added_by: ada)
            started
          end
          path = organisation_conversation_path(organisation, waiting, **query)

          as(ada).get path
          expect(page.at_css('[data-conversation-waiting]')).to be_present
          expect_open(page, waiting.id)

          in_org do
            ConversationInvitation.where(conversation_id: waiting.id).update_all(sent_at: (Invitation::VALIDITY + 1.minute).ago)
            Invitation.where(email: 'neu@example.com').update_all(sent_at: (Invitation::VALIDITY + 1.minute).ago)
          end
          get path

          expect_alone(I18n.t('views.organisations.conversations.alone.nobody'), page, waiting.id)
        end
      end
    end

    it 'shows neither to the other one, whose field is open' do
      as(ben).get conversation_frame_path

      expect_open
    end

    it 'refuses a reply sent anyway, keeps its text and draws the field locked again' do
      in_org { end_membership(ben) }
      as(ada).get conversation_frame_path
      expect_alone(I18n.t('views.organisations.conversations.show.system_entries.membership_ended', name: name_of(ben)))
      before = posts.size

      post organisation_conversation_posts_path(organisation, conversation),
           params: { post: { body: 'Hallo, noch da?' }, conversation_view: 'v1' }, headers: stream_headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(posts.size).to eq(before)
      answer = Nokogiri::HTML(response.body)
      expect(answer.at_css('#conversation-composer-error').text).to include(alone_text)
      expect(answer.at_css('textarea#conversation_reply').text.strip).to eq('Hallo, noch da?')
      expect(field(answer)['disabled']).not_to be_nil
    end

    # A deactivation sends no signal: a page drawn open learns it from the refusal,
    # which locks the field and says the reason once, above it.
    it 'says the reason once with the refusal of a reply from a page drawn open' do
      as(ada).get conversation_frame_path
      expect_open
      token = page.at_css('[data-conversation-view]')['data-conversation-view']

      in_org { deactivate(ben) }
      post organisation_conversation_posts_path(organisation, conversation),
           params: { post: { body: 'Noch da?' }, conversation_view: token }, headers: stream_headers

      expect(response).to have_http_status(:unprocessable_content)
      answer = Nokogiri::HTML(response.body)
      expect(field(answer)['disabled']).not_to be_nil
      expect(answer.at_css('#conversation-composer-error').text).to include(alone_text)
      expect(answer.at_css('[data-conversation-alone-hint]')).to be_nil
      expect(response.body.scan(alone_text).size).to eq(1)
    end

    # Somebody left while another one still read it; the other one was deactivated
    # later, which writes no entry. The departure did not leave the reader alone.
    it 'names nobody where somebody was deactivated after another one left' do
      in_org do
        create(:conversation_participant, conversation: Conversation.find(conversation.id), user: finn)
        end_membership(finn)
      end
      as(ada).get conversation_frame_path
      expect_open

      in_org { deactivate(ben) }
      as(ada).get conversation_frame_path

      expect_alone(I18n.t('views.organisations.conversations.alone.nobody'))
    end

    # Deleting an account ends its memberships first (the entry names the person),
    # then erases it. An erased account is named by nobody, as in the mail.
    it 'names nobody where the one who left erased the account afterwards' do
      User.find(ben.id).soft_delete_and_anonymize!
      as(ada).get conversation_frame_path

      expect_alone(I18n.t('views.organisations.conversations.alone.nobody'))
    end

    # The answer of a change of the people from somebody else draws the notice again
    # (_audience_updates); the reply field is no part of it, so its draft stays.
    it 'draws the notice into an open page with the entry that begins the spell, and leaves the field alone' do
      as(ada).get conversation_frame_path
      token = page.at_css('[data-conversation-view]')['data-conversation-view']
      shown = posts.last.position

      in_org { end_membership(ben) }
      get timeline_organisation_conversation_path(organisation, conversation, after: shown, live: 1, conversation_view: token),
          headers: stream_headers

      expect(response).to have_http_status(:ok)
      target = "[data-conversation-id='#{conversation.id}'][data-conversation-view='#{token}'] #alone_conversation_#{conversation.id}"
      stream = Nokogiri::HTML(response.body).css('turbo-stream').find { |each| each['targets'] == target }
      expect(stream['action']).to eq('replace')
      drawn = Nokogiri::HTML(stream.at_css('template').inner_html)
      expect(drawn.at_css('turbo-frame')['data-alone-state']).to eq('alone')
      expect(drawn.at_css('.inbox-lane-notice__title').text.strip)
        .to eq(I18n.t('views.organisations.conversations.show.system_entries.membership_ended', name: name_of(ben)))
      expect(response.body).not_to include('conversation_composer')
    end

    # Adding somebody from the panel answers with the head; the notice goes with it.
    it 'empties the notice with the answer of an add' do
      in_org { end_membership(ben) }
      as(ada).get conversation_frame_path
      token = page.at_css('[data-conversation-view]')['data-conversation-view']
      expect_alone(I18n.t('views.organisations.conversations.show.system_entries.membership_ended', name: name_of(ben)))

      post organisation_conversation_participants_path(organisation, conversation),
           params: { participant: { user_id: dora.id }, conversation_view: token }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      target = "[data-conversation-id='#{conversation.id}'][data-conversation-view='#{token}'] #alone_conversation_#{conversation.id}"
      stream = Nokogiri::HTML(response.body).css('turbo-stream').find { |each| each['targets'] == target }
      drawn = Nokogiri::HTML(stream.at_css('template').inner_html)
      expect(drawn.at_css('turbo-frame')['data-alone-state']).to eq('open')
      expect(drawn.at_css('[data-conversation-alone]')).to be_nil
      expect(in_org { Conversation.find(conversation.id).state_for(ada) }).to eq('open')
    end

    # "Erneut einladen" answers its own frame, the waiting line; an invitation sent again
    # runs, so the notice comes along as a stream inside that frame, for the opening that
    # sent it. A page draws no such stream.
    it 'empties the notice with the answer of "Erneut einladen"' do
      waiting, invitation = in_org do
        started = create(:conversation, creator: ada, title: 'Warte-Gnu')
        create(:conversation_participant, conversation: started, organisation: organisation, user: ada)
        sent = (Invitation::VALIDITY + 1.minute).ago
        invited = create(:invitation, organisation: organisation, email: 'neu@example.com', sent_at: sent,
                                      conversation_only: true, inviter: ada, role: Role.guest_for(organisation))
        create(:conversation_invitation, conversation: started, invitation: invited, sent_at: sent, added_by: ada)
        [started, invited]
      end
      as(ada).get organisation_conversation_path(organisation, waiting, frame: 'content')
      token = page.at_css('[data-conversation-view]')['data-conversation-view']
      expect_alone(I18n.t('views.organisations.conversations.alone.nobody'), page, waiting.id)
      line = page.at_css("turbo-frame#waiting_conversation_#{waiting.id}")
      expect(line.at_css('form input[name="conversation_view"]')['value']).to eq(token)
      expect(line.at_css('turbo-stream')).to be_nil

      post resend_organisation_conversation_invitation_path(organisation, waiting, invitation),
           params: { conversation_view: token }, headers: { 'Turbo-Frame' => "waiting_conversation_#{waiting.id}" }

      expect(response).to have_http_status(:ok)
      line = Nokogiri::HTML(response.body).at_css("turbo-frame#waiting_conversation_#{waiting.id}")
      expect(line.at_css('[data-conversation-waiting]').text).to include('neu@example.com')
      stream = line.at_css('turbo-stream')
      expect(stream['action']).to eq('replace')
      expect(stream['targets'])
        .to eq("[data-conversation-id='#{waiting.id}'][data-conversation-view='#{token}'] #alone_conversation_#{waiting.id}")
      drawn = Nokogiri::HTML(stream.at_css('template').inner_html)
      expect(drawn.at_css('turbo-frame')['data-alone-state']).to eq('open')
      expect(drawn.at_css('[data-conversation-alone]')).to be_nil
      expect(in_org { Conversation.find(waiting.id).state_for(ada) }).to eq('open')
    end

    # Above the organisations the conversation is drawn in the lane by the same partial,
    # inside its organisation.
    it 'shows the notice in the lane of the list above the organisations' do
      in_org(other_organisation) { create(:membership, user: ada, organisation: other_organisation, role: create(:role, organisation: other_organisation), active: true) }
      in_org { end_membership(ben) }
      as(ada).get all_conversations_path(conversation: conversation.id), headers: { 'Turbo-Frame' => 'ticket_pane' }
      expect(response).to have_http_status(:ok)
      source = page.at_css('turbo-frame#ticket_display_frame')['src']

      get source, headers: { 'Turbo-Frame' => 'ticket_display_frame',
                             'Referer' => "http://www.example.com#{all_conversations_path(conversation: conversation.id)}" }

      expect(response).to have_http_status(:ok)
      expect_alone(I18n.t('views.organisations.conversations.show.system_entries.membership_ended', name: name_of(ben)))
    end
  end

  # The handover list (?handover=1): the conversations in which, without the reader, at
  # most one other person would stay (Conversation.short_without, behind the rule).
  # Ben and Ada are the two of `conversation`; in `long` Finn reads as well.
  describe 'the handover list' do
    let!(:long) do
      in_org do
        Actors::StartConversation.call(
          organisation: organisation, current_user: ada,
          params: { title: 'Gruppe-Lama', body: 'Alle drei.', recipient_ids: [ben.id, finn.id] }
        ).then { |result| result.success? ? result.resource : raise(result.errors.to_s) }
      end
    end
    # A conversation Ben does not take part in, and short without him as well: Dora's
    # participation ended, so Ada alone reads it. It stands in Ada's list, never in his.
    let!(:foreign) do
      in_org do
        Actors::StartConversation.call(
          organisation: organisation, current_user: ada,
          params: { title: 'Fremd-Yak', body: 'Nur wir.', recipient_ids: [dora.id] }
        ).then { |result| result.success? ? result.resource : raise(result.errors.to_s) }
         .tap { |started| ConversationParticipant.where(conversation_id: started.id, user_id: dora.id).delete_all }
      end
    end

    def list_path(**query) = organisation_conversations_path(organisation, **query)
    def rows = page.css('[data-conversation-row]').pluck('data-conversation-row')
    def crumb = page.at_css('[data-section-crumb]')
    def sentence = page.at_css('[data-handover-sentence]')&.text&.squish
    def tabs = page.at_css('[data-conversation-list-tabs]')
    def panel = page.at_css('[data-conversation-people-panel]')
    def handover_key(key) = "views.organisations.conversations.handover.#{key}"

    it 'shows the crumb, the sentence and the short conversations in place of the tabs, rows ending in "Übergeben …"' do
      as(ben).get list_path
      expect(tabs).to be_present
      expect(rows).to contain_exactly(conversation.id, long.id)

      get list_path(handover: 1)

      expect(response).to have_http_status(:ok)
      expect(tabs).to be_nil
      expect(crumb.at_css('a')['href']).to eq(list_path)
      # The way back names the section as every other crumb of it does.
      expect(crumb.at_css('a').text.squish).to end_with(I18n.t('views.organisations.conversations.shared.section'))
      expect(crumb.text.squish).to include(I18n.t(handover_key('crumb'), organisation: 'Nord GmbH'))
      expect(sentence).to eq(I18n.t(handover_key('sentence')))
      expect(rows).to eq([conversation.id])
      row = page.at_css("#conversation_row_#{conversation.id}")
      expect(row.at_css('[data-handover-action]').text.squish).to eq(I18n.t(handover_key('action')))
      expect(Rack::Utils.parse_query(URI(row.at_css('a')['href']).query))
        .to include('handover' => '1', 'conversation' => conversation.id)
      # The link names itself (aria-label): the action of the row is part of its name.
      expect(row.at_css('a')['aria-label']).to end_with(", #{I18n.t(handover_key('action'))}")

      get list_path
      expect(page.at_css("#conversation_row_#{conversation.id} a")['aria-label'])
        .not_to include(I18n.t(handover_key('action')))
    end

    it 'shows the empty line where nothing is short, and the address names nobody: each reader gets their own list' do
      as(finn).get list_path(handover: 1)

      expect(response).to have_http_status(:ok)
      expect(rows).to be_empty
      expect(page.at_css('[data-handover-empty]').text.squish).to include(I18n.t(handover_key('empty_title')))
      expect(tabs).to be_nil

      as(ben).get list_path(handover: 1)
      expect(rows).to eq([conversation.id])

      as(ada).get list_path(handover: 1)
      expect(rows).to contain_exactly(conversation.id, foreign.id)
    end

    it 'on a phone: the crumb and the sentence, a row leads to the page of the conversation with the panel asked for' do
      as(ben).get list_path(handover: 1, viewport: 'mobile')

      expect(response).to have_http_status(:ok)
      expect(crumb).to be_present
      expect(sentence).to eq(I18n.t(handover_key('sentence')))
      href = page.at_css("#conversation_row_#{conversation.id} a")['href']
      expect(URI(href).path).to eq(conversation_path)
      expect(Rack::Utils.parse_query(URI(href).query)).to include('people' => '1', 'viewport' => 'mobile')
    end

    it 'keeps the mode when the open list asks for its rows again' do
      as(ben).get list_path(handover: 1)
      live_url = page.at_css('[data-conversation-list-live-url-value]')['data-conversation-list-live-url-value']
      expect(Rack::Utils.parse_query(URI(live_url).query)).to include('handover' => '1', 'live' => '1')

      get live_url

      expect(response).to have_http_status(:ok)
      expect(rows).to eq([conversation.id])
      get list_path(live: 1)
      expect(rows).to contain_exactly(conversation.id, long.id)
    end

    it 'opens the participants panel by default only in the handover list' do
      as(ben).get list_path(handover: 1, conversation: conversation.id)
      src = page.at_css("turbo-frame##{Inbox::ObjectFrame::FRAME_ID}")['src']
      expect(Rack::Utils.parse_query(URI(src).query)).to include('people' => '1', 'frame' => 'content')

      get list_path(conversation: conversation.id)
      src = page.at_css("turbo-frame##{Inbox::ObjectFrame::FRAME_ID}")['src']
      expect(Rack::Utils.parse_query(URI(src).query)).not_to have_key('people')
      expect(Rack::Utils.parse_query(URI(src).query)).to include('frame' => 'content')
    end

    it 'draws the participants panel with the conversation asked with people=1, on its page and in the frame' do
      as(ben).get conversation_path(viewport: 'mobile')
      expect(response).to have_http_status(:ok)
      expect(panel).to be_nil

      get conversation_path(people: 1, viewport: 'mobile')
      expect(panel).to be_present
      expect(panel.css('[data-conversation-participant]').pluck('data-conversation-participant'))
        .to contain_exactly(ada.id, ben.id)

      get conversation_path(people: 1, frame: 'content')
      expect(panel).to be_present
    end

    it 'draws the panel whatever the mark says: the mark decides nothing' do
      as(ben).get conversation_path(people: 1, frame: 'content')
      expect(panel).to be_present

      in_org { Conversation.find(conversation.id).update_column(:frozen_at, Time.current) }
      get conversation_path(people: 1, frame: 'content')

      expect(response).to have_http_status(:ok)
      expect(panel).to be_present
      expect(panel.css('[data-conversation-participant]').pluck('data-conversation-participant'))
        .to contain_exactly(ada.id, ben.id)
    end

    it 'loses the row once somebody was added: the answer makes the open list ask again' do
      as(ben).get list_path(handover: 1)
      expect(rows).to eq([conversation.id])

      post organisation_conversation_participants_path(organisation, conversation),
           params: { participant: { user_id: finn.id } }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(response.headers[ConversationHead::CHANGED_HEADER]).to be_present
      get list_path(handover: 1, live: 1)
      expect(rows).to be_empty
    end

    it 'is offered as "Übergabe vorbereiten" in the "···" of the list head' do
      as(ben).get list_path

      entry = page.css('.list-tab-bar .more-menu a').find { |link| link.text.squish == I18n.t(handover_key('prepare')) }
      expect(entry).to be_present
      expect(entry['href']).to eq(list_path(handover: 1))
    end

    it 'wins over the archive where the address names both, and lists an archived conversation' do
      in_org do
        [conversation, long].each do |archived|
          ConversationParticipant.find_by!(conversation_id: archived.id, user_id: ben.id).update!(archived_at: Time.current)
        end
      end
      as(ben).get list_path(archived: 1)
      expect(rows).to contain_exactly(conversation.id, long.id)

      get list_path(archived: 1, handover: 1)

      expect(crumb).to be_present
      expect(rows).to eq([conversation.id]) # `long` is archived as well, but Finn reads it beside Ada
      get list_path
      expect(rows).to be_empty
    end

    # A read booked from the handover list draws its row again in that list (the page
    # the read was asked from names the mode), and from the list without it, without.
    it 'keeps the mode in the row a read draws again, where the read came from the handover list' do
      scope = "#{'c0ffee' * 5}ab"
      newest = in_org { ConversationPost.where(conversation_id: conversation.id).order(:position).last.id }
      drawn = lambda do |**query|
        patch read_organisation_conversation_path(organisation, conversation),
              params: { up_to: newest, list_scope: scope },
              headers: stream_headers.merge('Referer' => "http://www.example.com#{list_path(conversation: conversation.id, **query)}")
        expect(response).to have_http_status(:ok)
        target = "[data-conversation-list-scope='#{scope}'] #conversation_row_#{conversation.id}"
        stream = Nokogiri::HTML5.fragment(response.body).css('turbo-stream').find { |each| each['targets'] == target }
        Nokogiri::HTML5.fragment(stream.at_css('template').inner_html).element_children.first
      end
      as(ben)

      row = drawn.call(handover: 1)
      expect(row.at_css('[data-handover-action]')).to be_present
      expect(Rack::Utils.parse_query(URI(row.at_css('a')['href']).query))
        .to include('handover' => '1', 'conversation' => conversation.id)

      row = drawn.call
      expect(row.at_css('[data-handover-action]')).to be_nil
      expect(Rack::Utils.parse_query(URI(row.at_css('a')['href']).query)).not_to have_key('handover')
    end

    it 'leads a phone from an address of the mode to the page of the conversation with the panel asked for' do
      as(ben).get list_path(handover: 1, conversation: conversation.id, viewport: 'mobile')

      expect(response).to be_redirect
      expect(URI(response.location).path).to eq(conversation_path)
      expect(Rack::Utils.parse_query(URI(response.location).query)).to include('people' => '1', 'viewport' => 'mobile')

      get list_path(conversation: conversation.id, viewport: 'mobile')
      expect(response).to be_redirect
      expect(URI(response.location).path).to eq(conversation_path)
      expect(Rack::Utils.parse_query(URI(response.location).query)).not_to have_key('people')
    end

    it 'has no such mode above the organisations, beside the mode in the list of the organisation' do
      second = create(:organisation, name: 'Ost GmbH')
      ActsAsTenant.with_tenant(second) do
        create(:membership, user: ben, organisation: second, role: create(:role, organisation: second), active: true)
      end
      as(ben).get list_path(handover: 1)
      expect(crumb).to be_present

      get all_conversations_path(handover: 1)

      expect(response).to have_http_status(:ok)
      expect(crumb).to be_nil
      expect(tabs).to be_present
      expect(rows).to contain_exactly(conversation.id, long.id)
      expect(response.body).not_to include(I18n.t(handover_key('sentence')))
    end
  end
end
