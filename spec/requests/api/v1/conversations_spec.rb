# frozen_string_literal: true

require 'rails_helper'

# What:  the conversations of a token's owner over /api/v1 (API 1.18): the list
#        above the organisations, one conversation, and the read of what a
#        client showed.
# Why:   a conversation is correspondence between the people in it. Over a
#        token it is read by the same rule as in the web (Conversation.visible_to),
#        and only by a token that reaches its organisation with every project.
#        Everything else is one 404: an
#        answer that told a foreign conversation from a missing one, or a number
#        that counted one, would be the leak.
RSpec.describe 'API V1 conversations', :ci_guard, type: :request do
  include_context 'with conversations over a token'

  describe 'GET /api/v1/conversations' do
    def list(pat = token_for, **params)
      get '/api/v1/conversations', params: params, headers: bearer(pat)
    end

    let!(:offer) { start_conversation(north, title: 'Angebot Musterprojekt', body: 'Guten Morgen.') }
    let!(:plan) { start_conversation(south, title: nil, body: 'Wann passt es?', to: [reader, third]) }

    it 'lists what the owner reads in every organisation, the newest post first' do
      write(offer, body: 'Zweite Nachricht.')

      list

      expect(response).to have_http_status(:ok)
      expect(data.pluck('id')).to eq([offer.id, plan.id])
      expect(data.first.except('people')).to eq(
        'id' => offer.id, 'title' => 'Angebot Musterprojekt',
        'organisation' => { 'id' => north.id, 'name' => 'Nordwerk Beispiel' },
        'last_post_at' => in_org(north) { Conversation.find(offer.id).last_post_at.iso8601 },
        'last_message' => { 'text' => 'Zweite Nachricht.', 'author' => { 'id' => author.id, 'name' => 'Ada Autorin', 'picture' => nil }, 'own' => false,
                            'files_count' => 0 },
        'unread' => 2
      )
      expect(data.first['people']).to contain_exactly({ 'id' => author.id, 'name' => 'Ada Autorin', 'picture' => nil },
                                                      { 'id' => reader.id, 'name' => 'Lea Leserin', 'picture' => nil })
      expect(data.second).to include('title' => nil, 'unread' => 1)
      expect(data.second['people'].pluck('name')).to contain_exactly('Ada Autorin', 'Lea Leserin', 'Ben Dritter')
    end

    it 'names the picture of every person and of the author of the last message, in one go (API 1.27.0)' do
      give_picture(author)
      give_picture(third)
      write(offer, body: 'Zweite Nachricht.')

      list

      people = data.flat_map { |row| row['people'] }
      expect_picture_of(people.find { |entry| entry['id'] == third.id }['picture'], third)
      expect(people.select { |entry| entry['id'] == author.id }.pluck('picture').uniq.size).to eq(1)
      expect(people.select { |entry| entry['id'] == reader.id }.pluck('picture')).to all(be_nil)
      expect_picture_of(data.first.dig('last_message', 'author', 'picture'), author)
    end

    it 'counts conversations with something unread, per organisation and in all, and names every organisation it reads' do
      write(offer, body: 'Zweite Nachricht.')
      start_conversation(north, title: 'Eigene', from: reader, to: [author], body: 'Von mir.')

      list

      expect(meta).to eq(
        'page' => 1, 'per_page' => 25, 'total' => 3, 'unread_conversations' => 2,
        'by_organisation' => [{ 'id' => north.id, 'name' => 'Nordwerk Beispiel', 'unread_conversations' => 1 },
                              { 'id' => quiet.id, 'name' => 'Stillbach Probe', 'unread_conversations' => 0 },
                              { 'id' => south.id, 'name' => 'Suedhof Muster', 'unread_conversations' => 1 }]
      )
    end

    it 'marks the last message the owner wrote as their own' do
      write(offer, from: reader, body: 'Meine Antwort.')

      list

      expect(data.first['last_message']).to eq('text' => 'Meine Antwort.', 'own' => true, 'files_count' => 0,
                                               'author' => { 'id' => reader.id, 'name' => 'Lea Leserin', 'picture' => nil })
    end

    describe 'who is listed' do
      let!(:foreign) { start_conversation(north, title: 'Ohne die Leserin', to: [third], body: 'Vertraulich-Okapi.') }

      it 'leaves out a conversation the owner does not take part in, from the rows and from every number' do
        list

        expect(response.body).not_to include(foreign.id, 'Ohne die Leserin', 'Okapi')
        expect(meta['total']).to eq(2)
        # The counterpart: the participant of that conversation gets it.
        list(token_for(third))
        expect(data.pluck('id')).to include(foreign.id)
      end

      it 'leaves out a conversation whose participation ended, and counts it no longer' do
        list
        expect(data.pluck('id')).to include(offer.id)
        expect(meta['unread_conversations']).to eq(2)

        leave!(offer)
        list

        expect(data.pluck('id')).to eq([plan.id])
        expect(meta).to include('total' => 1, 'unread_conversations' => 1)
      end

      it 'leaves out an organisation in which the owner is no active member any more' do
        deactivate!(north)

        list

        expect(data.pluck('id')).to eq([plan.id])
        expect(meta['by_organisation'].pluck('id')).to eq([quiet.id, south.id])
      end

      it 'lists only the organisations the token reaches' do
        list(token_for(organisations: [south]))

        expect(data.pluck('id')).to eq([plan.id])
        expect(meta).to include('total' => 1, 'unread_conversations' => 1)
        expect(meta['by_organisation'].pluck('id')).to eq([south.id])
      end

      # Without a named organisation the list reader finds the organisations by
      # itself, a moment after the token's were chosen. What it read is held
      # against the choice, so an organisation the owner joins in between is not
      # listed for a token that does not reach it.
      describe 'when the owner becomes an active member of another organisation while the list is read' do
        def join_after_the_choice(organisation)
          asked = 0
          allow(Conversations).to receive(:organisations_for).and_wrap_original do |original, *arguments, **options|
            found = original.call(*arguments, **options).load
            Membership.where(organisation_id: organisation.id, user_id: reader.id).update_all(active: true) if (asked += 1) == 1
            found
          end
        end

        it 'lists the one organisation of the token, and the other only for a token that reaches it' do
          deactivate!(south)
          join_after_the_choice(south)

          Prosopite.pause { list(token_for(organisations: [north])) }

          expect(data.pluck('id')).to eq([offer.id])
          expect(meta['total']).to eq(1)
          expect(meta['by_organisation'].pluck('id')).to eq([north.id])
          list
          expect(data.pluck('id')).to contain_exactly(offer.id, plan.id)
        end

        it 'lists the two organisations of the token, and the third only for a token that reaches it' do
          hidden = start_conversation(quiet, title: 'Im stillen Haus')
          deactivate!(quiet)
          join_after_the_choice(quiet)

          Prosopite.pause { list(token_for(organisations: [north, south])) }

          expect(data.pluck('id')).to contain_exactly(offer.id, plan.id)
          expect(meta['total']).to eq(2)
          expect(meta['by_organisation'].pluck('id')).to eq([north.id, south.id])
          list
          expect(data.pluck('id')).to contain_exactly(offer.id, plan.id, hidden.id)
        end
      end

      # The other direction: an organisation that leaves the list (the
      # membership) between the choice and the read. The reader knows it
      # no longer. Only a request that named it is answered 404.
      describe "when the owner's membership of an organisation ends while the list is read" do
        before do
          asked = 0
          allow(Conversations).to receive(:organisations_for).and_wrap_original do |original, *arguments, **options|
            found = original.call(*arguments, **options).load
            deactivate!(south) if (asked += 1) == 1
            found
          end
        end

        it 'lists what is left for a request that names no organisation, never a 404' do
          Prosopite.pause { list }

          expect(response).to have_http_status(:ok)
          expect(data.pluck('id')).to eq([offer.id])
          expect(meta).to include('total' => 1, 'unread_conversations' => 1)
          expect(meta['by_organisation'].pluck('id')).to eq([north.id, quiet.id])
        end

        it 'answers 404 for a request that names it, and lists the other one that is named' do
          Prosopite.pause { list(organisation_ids: [south.id]) }
          expect_not_found

          list(organisation_ids: [north.id])
          expect(data.pluck('id')).to eq([offer.id])
        end
      end

      it 'gives a token limited to some projects of an organisation none of its conversations' do
        project = in_org(north) { create(:project, organisation: north, name: 'Kiefernweg') }
        limited = token_for(organisations: [north, south], project_scopes: { north => [project] })

        list(limited)

        expect(data.pluck('id')).to eq([plan.id])
        expect(meta['by_organisation'].pluck('id')).to eq([south.id])
      end

      it 'answers a token that reaches no organisation with every project an empty list, not a 404' do
        project = in_org(north) { create(:project, organisation: north, name: 'Kiefernweg') }

        list(token_for(organisations: [north], project_scopes: { north => [project] }))

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq('data' => [], 'meta' => { 'page' => 1, 'per_page' => 25, 'total' => 0,
                                                                     'unread_conversations' => 0, 'by_organisation' => [] })
      end
    end

    describe 'organisation_ids[]' do
      it 'narrows the rows and every number to the organisations named' do
        list(organisation_ids: [south.id])

        expect(data.pluck('id')).to eq([plan.id])
        expect(meta).to eq('page' => 1, 'per_page' => 25, 'total' => 1, 'unread_conversations' => 1,
                           'by_organisation' => [{ 'id' => south.id, 'name' => 'Suedhof Muster', 'unread_conversations' => 1 }])
      end

      it 'reads several named organisations as one list in the order of the whole list' do
        late = start_conversation(quiet, title: 'Dritte Organisation')

        list(organisation_ids: [quiet.id, north.id])

        expect(data.pluck('id')).to eq([late.id, offer.id])
        expect(meta).to include('total' => 2, 'unread_conversations' => 2)
        expect(meta['by_organisation'].pluck('name')).to eq(['Nordwerk Beispiel', 'Stillbach Probe'])
      end

      it 'answers an organisation that is unknown, out of the token or left as one 404' do
        stranger = create(:organisation, name: 'Fremdland Muster')
        project = in_org(south) { create(:project, organisation: south, name: 'Eschenallee') }

        Prosopite.pause do
          [SecureRandom.uuid, stranger.id].each do |id|
            list(organisation_ids: [north.id, id])
            expect_not_found
          end
          list(token_for(organisations: [north]), organisation_ids: [south.id])
          expect_not_found
          list(token_for(organisations: [north, south], project_scopes: { south => [project] }), organisation_ids: [south.id])
          expect_not_found
          deactivate!(south)
          list(organisation_ids: [south.id])
          expect_not_found
          # The counterpart: the same request with an organisation of the list answers.
          list(organisation_ids: [north.id])
          expect(response).to have_http_status(:ok)
        end
      end

      it 'refuses what is no list of UUIDs with 400' do
        each_request([{ organisation_ids: north.id }, { organisation_ids: ['kein-uuid'] }, { organisation_ids: [{ id: north.id }] }]) do |params|
          list(**params)
          expect(response).to have_http_status(:bad_request)
          expect(response.parsed_body).to include('error' => 'bad_request', 'code' => 'invalid_input')
        end
        # The counterpart: blank entries are no filter.
        list(organisation_ids: [''])
        expect(response).to have_http_status(:ok)
        expect(meta['total']).to eq(2)
      end
    end

    describe 'paging' do
      let!(:more) do
        (1..3).map { |number| start_conversation(north, title: "Weitere #{number}") }
      end

      it 'cuts by page and per_page and keeps the total' do
        list(per_page: 2, page: 2)

        expect(data.pluck('id')).to eq([more.first.id, plan.id])
        expect(meta).to include('page' => 2, 'per_page' => 2, 'total' => 5)
      end

      it 'pages a list merged from several named organisations the same way' do
        start_conversation(quiet, title: 'Dritte Organisation')

        list(organisation_ids: [north.id, south.id], per_page: 2, page: 2)

        expect(data.pluck('id')).to eq([more.first.id, plan.id])
        expect(meta).to include('page' => 2, 'per_page' => 2, 'total' => 5)
      end

      it 'answers a page past the end with the last page and says which page that is' do
        list(per_page: 2, page: 9)

        expect(data.pluck('id')).to eq([offer.id])
        expect(meta).to include('page' => 3, 'total' => 5)
      end

      it 'refuses a page or a size it cannot read, 101 included, instead of cutting it' do
        each_request([{ per_page: 101 }, { per_page: 0 }, { per_page: 'viele' }, { page: 0 }, { page: [1] }]) do |params|
          list(**params)
          expect(response).to have_http_status(:bad_request)
          expect(response.parsed_body).to include('error' => 'bad_request', 'code' => 'invalid_input')
        end
        # The counterpart: the largest size is answered.
        list(per_page: 100)
        expect(response).to have_http_status(:ok)
        expect(meta['per_page']).to eq(100)
      end
    end

    it 'answers 401 without a token' do
      get '/api/v1/conversations'

      expect(response).to have_http_status(:unauthorized)
    end

    it 'reads the list with a read-only token' do
      list(token_for(read_only: true))

      expect(response).to have_http_status(:ok)
      expect(data.pluck('id')).to eq([plan.id, offer.id])
    end
  end

  describe 'GET /api/v1/conversations/:id' do
    def show(conversation_id, pat = token_for)
      get "/api/v1/conversations/#{conversation_id}", headers: bearer(pat)
    end

    let(:project) { in_org(north) { create(:project, organisation: north, name: 'Kiefernweg') } }
    let!(:offer) { start_conversation(north, title: 'Angebot Musterprojekt', body: 'Guten Morgen.', project: project) }

    it 'names the pictures of its people and of the author of its last message (API 1.27.0)' do
      give_picture(author)
      conversation = start_conversation(north, title: 'Mit Bild', body: 'Hallo.')

      show(conversation.id)

      expect(response).to have_http_status(:ok)
      expect_picture_of(data['people'].find { |entry| entry['id'] == author.id }['picture'], author)
      expect(data['people'].find { |entry| entry['id'] == reader.id }['picture']).to be_nil
      expect_picture_of(data.dig('last_message', 'author', 'picture'), author)
    end

    it 'answers the head of a conversation the owner reads' do
      write(offer, body: 'Zweite Nachricht.')
      in_org(north) { grant_project_access(reader, project, :tickets, 'read_only') }

      show(offer.id)

      expect(response).to have_http_status(:ok)
      expect(data['people']).to contain_exactly({ 'id' => author.id, 'name' => 'Ada Autorin', 'picture' => nil },
                                                { 'id' => reader.id, 'name' => 'Lea Leserin', 'picture' => nil })
      expect(data.except('people')).to eq(
        'id' => offer.id, 'title' => 'Angebot Musterprojekt',
        'organisation' => { 'id' => north.id, 'name' => 'Nordwerk Beispiel' },
        'last_post_at' => in_org(north) { Conversation.find(offer.id).last_post_at.iso8601 },
        'last_message' => { 'text' => 'Zweite Nachricht.', 'author' => { 'id' => author.id, 'name' => 'Ada Autorin', 'picture' => nil }, 'own' => false,
                            'files_count' => 0 },
        'unread' => 2, 'project' => { 'id' => project.id, 'name' => 'Kiefernweg' },
        'read_position' => 0, 'last_post_position' => 2, 'state' => 'open'
      )
    end

    it 'names the project only to a reader who may see that project' do
      show(offer.id)

      expect(data['project']).to be_nil
      expect(response.body).not_to include('Kiefernweg')
    end

    it 'says open or alone with the mark set, as without it: frozen is never a state' do
      in_org(north) { Conversation.where(id: offer.id).update_all(frozen_at: Time.current) }
      show(offer.id)
      expect(data['state']).to eq('open')

      deactivate!(north, author)
      show(offer.id)
      expect(data['state']).to eq('alone')
    end

    # Actors::PostToConversation takes a message while somebody invited into the
    # conversation can still accept: the state says what the next message gets.
    it 'says open while an invitation into it can still be accepted, and alone once its period there ended' do
      deactivate!(north, author)
      link = in_org(north) do
        invitation = create(:invitation, organisation: north, email: 'gast.neu@example.com', inviter: author,
                                         conversation_only: true, role: Role.guest_for(north), sent_at: 1.hour.ago)
        create(:conversation_invitation, conversation: Conversation.find(offer.id), invitation: invitation, added_by: author)
      end

      show(offer.id)
      expect(data['state']).to eq('open')
      expect(write(offer, from: reader, body: 'Bis bald.')).to be_present

      in_org(north) { ConversationInvitation.where(id: link.id).update_all(sent_at: (Invitation::VALIDITY + 1.hour).ago) }
      show(offer.id)
      expect(data['state']).to eq('alone')
    end

    describe 'a conversation the token does not open' do
      # Each example shows the 404 and, in the same block, the answer the same
      # request gets once the one thing that closed it is put right.
      it 'is 404 for somebody who does not take part' do
        show(offer.id, token_for(third))
        expect_not_found

        show(offer.id)
        expect(response).to have_http_status(:ok)
      end

      it 'is 404 once the participation ended' do
        leave!(offer)
        show(offer.id)
        expect_not_found

        in_org(north) { create(:conversation_participant, conversation: Conversation.find(offer.id), user: reader) }
        show(offer.id)
        expect(response).to have_http_status(:ok)
      end

      it 'is 404 while the membership is not active' do
        deactivate!(north)
        show(offer.id)
        expect_not_found

        Membership.where(organisation_id: north.id, user_id: reader.id).update_all(active: true)
        show(offer.id)
        expect(response).to have_http_status(:ok)
      end

      it 'is 404 for a token that does not reach its organisation, or only some of its projects' do
        show(offer.id, token_for(organisations: [south]))
        expect_not_found
        show(offer.id, token_for(organisations: [north], project_scopes: { north => [project] }))
        expect_not_found

        show(offer.id, token_for(organisations: [north]))
        expect(response).to have_http_status(:ok)
      end

      it 'is the same 404 for an id that names nothing and for one that is no id' do
        each_request([SecureRandom.uuid, 'kein-uuid']) do |id|
          show(id)
          expect_not_found
        end

        show(offer.id)
        expect(response).to have_http_status(:ok)
      end

      it 'never answers 403: an account admin who does not take part gets the 404 too' do
        admin = create(:user)
        in_org(north) do
          role = Role.find_by!(organisation_id: north.id, title: Role::ACCOUNT_ADMIN_TITLE)
          create(:membership, user: admin, organisation: north, role: role, active: true)
        end

        show(offer.id, token_for(admin, organisations: [north]))
        expect_not_found

        show(offer.id)
        expect(response).to have_http_status(:ok)
      end

      it 'answers 404 when the policy says no after the lookup said yes (the access went in between)' do
        allow_any_instance_of(ConversationPolicy).to receive(:show?).and_return(false)

        show(offer.id)

        expect_not_found
      end
    end
  end

  describe 'POST /api/v1/conversations/:id/read' do
    def read(conversation_id, up_to, pat = token_for, **headers)
      post "/api/v1/conversations/#{conversation_id}/read", params: { up_to: up_to }.to_json, headers: json_headers(pat, **headers)
    end

    let!(:offer) { start_conversation(north, title: 'Angebot Musterprojekt', body: 'Erste.') }
    let!(:plan) { start_conversation(south, title: 'Planung', body: 'Wann passt es?') }
    let!(:second) { write(offer, body: 'Zweite.') }
    let!(:third_post) { write(offer, body: 'Dritte.') }
    let(:first) { posts_of(offer).first }

    it 'reads up to the post named and answers the mark and both counts as they stand then' do
      read(offer.id, second.id)

      expect(response).to have_http_status(:ok)
      expect(data).to eq('id' => offer.id, 'read_position' => 2, 'unread' => 1, 'unread_conversations' => 2)
      expect(read_mark(offer)).to eq(2)
    end

    it 'counts the conversation no longer once everything in it is read' do
      read(offer.id, third_post.id)

      expect(data).to eq('id' => offer.id, 'read_position' => 3, 'unread' => 0, 'unread_conversations' => 1)
    end

    it 'never moves the mark back: an older post after a newer one changes nothing' do
      read(offer.id, third_post.id)
      read(offer.id, first.id)

      expect(response).to have_http_status(:ok)
      expect(data).to include('read_position' => 3, 'unread' => 0)
      expect(read_mark(offer)).to eq(3)
    end

    it 'answers the same when it is sent again, with and without an Idempotency-Key' do
      Prosopite.pause do
        read(offer.id, second.id)
        first_answer = response.parsed_body
        read(offer.id, second.id)
        expect(response.parsed_body).to eq(first_answer)

        token = token_for
        2.times do
          read(offer.id, third_post.id, token, 'Idempotency-Key' => 'read-key-0001')
          expect(response).to have_http_status(:ok)
          expect(data).to include('read_position' => 3)
        end
      end
      expect(read_mark(offer)).to eq(3)
    end

    # The example above holds without any key handling: the mark is safe to send
    # again by itself. These two tell the stored answer from a second run. The
    # controller declares `idempotent` twice (read, then create), and the second
    # declaration once took the key handling away from the first.
    it 'answers a request that comes again with its key the stored first answer, not the counts of the moment' do
      token = token_for
      Prosopite.pause do
        read(offer.id, third_post.id, token, 'Idempotency-Key' => 'read-key-0002')
        first_answer = response.parsed_body
        expect(first_answer['data']).to include('unread' => 0, 'unread_conversations' => 1)

        write(offer, body: 'Vierte.')
        read(offer.id, third_post.id, token, 'Idempotency-Key' => 'read-key-0002')
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq(first_answer)

        # The counterpart: without the key the same request counts the new message.
        read(offer.id, third_post.id, token)
        expect(data).to include('unread' => 1, 'unread_conversations' => 2)
      end
    end

    it 'refuses a key that comes again with another post, and moves nothing' do
      token = token_for
      Prosopite.pause do
        read(offer.id, second.id, token, 'Idempotency-Key' => 'read-key-0003')
        read(offer.id, third_post.id, token, 'Idempotency-Key' => 'read-key-0003')
      end

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('error' => 'idempotency_key_reused', 'code' => 'invalid_input')
      expect(read_mark(offer)).to eq(2)
    end

    it 'refuses a post that is not one of this conversation, and writes nothing' do
      foreign_post = posts_of(plan).first

      each_request([foreign_post.id, SecureRandom.uuid, 'kein-uuid', nil]) do |up_to|
        read(offer.id, up_to)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include('error' => 'invalid_post', 'code' => 'refused', 'reason' => 'invalid_post')
      end
      expect(read_mark(offer)).to eq(0)
      # The counterpart: a post of the conversation is read.
      read(offer.id, first.id)
      expect(response).to have_http_status(:ok)
      expect(read_mark(offer)).to eq(1)
    end

    it 'refuses a read-only token with 403 read_only and writes nothing' do
      read(offer.id, second.id, token_for(read_only: true))

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq('error' => 'forbidden', 'code' => 'read_only')
      expect(read_mark(offer)).to eq(0)
      # The counterpart: the same request with a writing token reads.
      read(offer.id, second.id)
      expect(response).to have_http_status(:ok)
    end

    it 'answers the read-only refusal for every id alike, so it tells nothing about a conversation' do
      token = token_for(read_only: true)

      each_request([offer.id, SecureRandom.uuid]) do |id|
        read(id, second.id, token)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to eq('error' => 'forbidden', 'code' => 'read_only')
      end
    end

    it 'counts the unread conversations of the organisations the token lists, and no other' do
      each_request([[token_for(organisations: [north]), 0], [token_for(organisations: [north, south]), 1]]) do |token, counted|
        read(offer.id, third_post.id, token)

        expect(response).to have_http_status(:ok)
        expect(data).to include('unread' => 0, 'unread_conversations' => counted)
      end
    end

    it 'never answers 403 forbidden: somebody who left between the lookup and the write gets the 404' do
      allow(Actors::MarkConversationRead).to receive(:call).and_wrap_original do |original, **arguments|
        leave!(offer)
        original.call(**arguments)
      end

      read(offer.id, second.id)

      expect_not_found
      # The counterpart: a conversation nobody left is read through the same wrapped actor.
      read(plan.id, posts_of(plan).first.id)
      expect(response).to have_http_status(:ok)
      expect(read_mark(plan)).to eq(1)
    end

    it 'answers 404, not 403, when the policy says no after the lookup said yes' do
      allow_any_instance_of(ConversationPolicy).to receive(:read?).and_return(false)
      read(offer.id, second.id)

      expect_not_found
      expect(read_mark(offer)).to eq(0)

      allow_any_instance_of(ConversationPolicy).to receive(:read?).and_call_original
      read(offer.id, second.id)
      expect(response).to have_http_status(:ok)
      expect(read_mark(offer)).to eq(2)
    end

    it 'answers an unexpected failure as production does, without the text of the exception' do
      allow(Rails.application.config.x.actors).to receive(:reraise_unexpected).and_return(false)
      allow(Notifications::RowEvents).to receive(:read_up_to!).and_raise(StandardError, 'Interner Wortlaut')

      read(offer.id, second.id)

      expect(response).to have_http_status(:internal_server_error)
      expect(response.parsed_body).to eq('error' => 'internal_error', 'code' => 'refused', 'reason' => 'internal_error')
      expect(response.body).not_to include('Interner Wortlaut')
      expect(read_mark(offer)).to eq(0)
    end

    it 'is 404 for a conversation the token does not open, and reads nothing' do
      read(offer.id, second.id, token_for(third))
      expect_not_found
      read(offer.id, second.id, token_for(organisations: [south]))
      expect_not_found
      expect(read_mark(offer)).to eq(0)

      read(offer.id, second.id)
      expect(response).to have_http_status(:ok)
    end
  end

  # The answers above are right also for a read that loads every organisation of
  # the owner and drops most of them afterwards. This pins the read itself: the
  # organisations are narrowed to the reach of the token where they are found
  # (Organisation.reached_with_every_project), so nothing of another one is
  # loaded or searched.
  describe 'a token that reaches one organisation with every project, one with one project and one not at all' do
    let(:project) { in_org(south) { create(:project, organisation: south, name: 'Kiefernweg') } }
    let!(:pat) { token_for(organisations: [north, south], project_scopes: { south => [project] }) }
    let!(:offer) { start_conversation(north, title: 'Angebot Musterprojekt', body: 'Erste.') }
    let!(:plan) { start_conversation(south, title: 'Planung', body: 'Wann passt es?') }
    let!(:hidden) { start_conversation(quiet, title: 'Im dritten Haus', body: 'Bis morgen.') }

    # The Organisation records a request loaded and the organisations in which
    # it read a table of the conversations.
    def observed(&request)
      loaded = nil
      searched = organisation_ids_searched_for_conversations { loaded = organisation_ids_loaded(&request) }
      [loaded.uniq, searched]
    end

    it 'lists the conversations of the first alone, and loads and searches only that organisation' do
      loaded, searched = observed { get '/api/v1/conversations', headers: bearer(pat) }

      expect(response).to have_http_status(:ok)
      expect(data.pluck('id')).to eq([offer.id])
      expect(meta).to eq('page' => 1, 'per_page' => 25, 'total' => 1, 'unread_conversations' => 1,
                         'by_organisation' => [{ 'id' => north.id, 'name' => 'Nordwerk Beispiel', 'unread_conversations' => 1 }])
      expect(response.body).not_to include(plan.id, hidden.id, south.id, quiet.id, 'Planung', 'Im dritten Haus')
      expect([loaded, searched]).to eq([[north.id], [north.id]])
    end

    it 'lists all three for a token that reaches all three with every project (the counterpart)' do
      whole = token_for
      loaded, searched = observed { get '/api/v1/conversations', headers: bearer(whole) }

      expect(data.pluck('id')).to contain_exactly(offer.id, plan.id, hidden.id)
      expect(loaded).to contain_exactly(north.id, south.id, quiet.id)
      expect(searched).to contain_exactly(north.id, south.id, quiet.id)
    end

    # The other rule, side by side: a grant for one project does reach the organisation
    # (PersonalAccessTokens::ReachListing, the rows of this door and of the MCP tool
    # list_organisations). It only opens nothing that covers the whole of it.
    it 'still names the second organisation among the organisations of the token, as reached with some projects' do
      get '/api/v1/organisations', headers: bearer(pat)

      expect(data.map { |row| row.slice('id', 'scope', 'conversations_enabled') }).to contain_exactly(
        { 'id' => north.id, 'scope' => 'all_projects', 'conversations_enabled' => true },
        { 'id' => south.id, 'scope' => 'selected_projects', 'conversations_enabled' => true }
      )
    end

    it 'narrows the named organisations inside the reach: one outside it is the 404, and is neither loaded nor searched' do
      each_request([south.id, quiet.id]) do |id|
        loaded, searched = observed { get '/api/v1/conversations', params: { organisation_ids: [id] }, headers: bearer(pat) }

        expect_not_found
        expect([loaded, searched]).to eq([[north.id], []]), id
      end
      get '/api/v1/conversations', params: { organisation_ids: [north.id] }, headers: bearer(pat)
      expect(data.pluck('id')).to eq([offer.id])
    end

    it 'opens a conversation of the first on every door' do
      Prosopite.pause do
        loaded, searched = observed { get "/api/v1/conversations/#{offer.id}", headers: bearer(pat) }
        expect(data).to include('id' => offer.id, 'unread' => 1)
        expect([loaded, searched]).to eq([[north.id], [north.id]])

        get "/api/v1/conversations/#{offer.id}/posts", headers: bearer(pat)
        expect(data.pluck('text')).to eq(['Erste.'])
        post "/api/v1/conversations/#{offer.id}/read", params: { up_to: posts_of(offer).first.id }.to_json, headers: json_headers(pat)
        expect(data).to include('read_position' => 1, 'unread' => 0, 'unread_conversations' => 0)
        post "/api/v1/conversations/#{offer.id}/posts", params: { body: 'Antwort.' }.to_json, headers: json_headers(pat)
        expect(response).to have_http_status(:created)
      end
    end

    it 'answers 404 on every door for a conversation of the other two, and looks for it in neither' do
      doors = [
        ->(id) { get "/api/v1/conversations/#{id}", headers: bearer(pat) },
        ->(id) { get "/api/v1/conversations/#{id}/posts", headers: bearer(pat) },
        ->(id) { post "/api/v1/conversations/#{id}/read", params: { up_to: SecureRandom.uuid }.to_json, headers: json_headers(pat) },
        ->(id) { post "/api/v1/conversations/#{id}/posts", params: { body: 'Darf nicht ankommen.' }.to_json, headers: json_headers(pat) }
      ]

      each_request([plan, hidden].product(doors)) do |conversation, door|
        loaded, searched = observed { door.call(conversation.id) }

        expect_not_found
        expect([loaded, searched]).to eq([[north.id], [north.id]]), conversation.title
      end
      # Nothing was written: each still holds the one post it started with.
      positions = Prosopite.pause { [plan, hidden].flat_map { |conversation| posts_of(conversation).map(&:position) } }
      expect(positions).to eq([1, 1])
      # The counterpart: a token that reaches the three with every project opens both.
      each_request([plan, hidden]) do |conversation|
        get "/api/v1/conversations/#{conversation.id}", headers: bearer(token_for)
        expect(data).to include('id' => conversation.id)
      end
    end

    it 'searches nothing at all for a token that reaches no organisation with every project' do
      limited = token_for(organisations: [south], project_scopes: { south => [project] })

      each_request([offer, plan, hidden]) do |conversation|
        loaded, searched = observed { get "/api/v1/conversations/#{conversation.id}", headers: bearer(limited) }

        expect_not_found
        expect([loaded, searched]).to eq([[], []]), conversation.title
      end
      loaded, searched = observed { get '/api/v1/conversations', headers: bearer(limited) }
      expect(response.parsed_body).to eq('data' => [], 'meta' => { 'page' => 1, 'per_page' => 25, 'total' => 0,
                                                                   'unread_conversations' => 0, 'by_organisation' => [] })
      expect([loaded, searched]).to eq([[], []])
    end

    it 'leaves out the first once its membership is deactivated, and then loads and searches nothing' do
      deactivate!(north)

      loaded, searched = observed { get '/api/v1/conversations', headers: bearer(pat) }
      expect(data).to eq([])
      expect([loaded, searched]).to eq([[], []])

      loaded, searched = observed { get "/api/v1/conversations/#{offer.id}", headers: bearer(pat) }
      expect_not_found
      expect([loaded, searched]).to eq([[], []])
    end
  end

  # The token a device signs in with reaches every organisation of its owner
  # without naming one (all_organisations), and it writes.
  describe 'a token of the whole account' do
    let!(:offer) { start_conversation(north, title: 'Angebot Musterprojekt', body: 'Erste.') }

    it 'lists, opens, pages, reads and answers' do
      Prosopite.pause do
        token = device_token

        get '/api/v1/conversations', headers: bearer(token)
        expect(data.pluck('id')).to eq([offer.id])
        expect(meta['by_organisation'].pluck('id')).to eq([north.id, quiet.id, south.id])
        get "/api/v1/conversations/#{offer.id}", headers: bearer(token)
        expect(data).to include('id' => offer.id, 'state' => 'open', 'unread' => 1)
        get "/api/v1/conversations/#{offer.id}/posts", headers: bearer(token)
        expect(data.pluck('position')).to eq([1])
        post "/api/v1/conversations/#{offer.id}/read", params: { up_to: posts_of(offer).first.id }.to_json, headers: json_headers(token)
        expect(data).to include('read_position' => 1, 'unread' => 0, 'unread_conversations' => 0)
        post "/api/v1/conversations/#{offer.id}/posts", params: { body: 'Vom Gerät.' }.to_json, headers: json_headers(token)
        expect(response).to have_http_status(:created)
        expect(data).to include('position' => 2, 'origin' => 'token', 'text' => 'Vom Gerät.')
      end
    end
  end

  describe 'the doors of the controllers' do
    def after_action_filters(controller_class)
      controller_class._process_action_callbacks.select { |callback| callback.kind == :after }.map(&:filter)
    end

    it 'keeps the Pundit tripwire of the base controller in both' do
      [Api::V1::ConversationsController, Api::V1::ConversationPostsController].each do |controller|
        expect(after_action_filters(controller)).to include(:verify_authorized, :verify_policy_scoped)
      end
    end

    # Whether both writes run the key handling is asked of the callback chain by
    # spec/architecture/api_v1_writes_idempotent_guard_spec.rb: idempotent_actions
    # named `read` all the while the second declaration had taken it away.
  end
end
