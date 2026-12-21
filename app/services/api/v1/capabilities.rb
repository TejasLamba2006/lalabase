# frozen_string_literal: true

# What this server's REST API offers, for a client that decides from it which
# features to show (cli_rest_plan D4), the way the terminal client reads MCP
# tools/list today. GET /api/v1/me hands it out with API_VERSION.
#
# ONE list. spec/requests/api/v1/capabilities_spec.rb pins it against the
# routes both ways: every endpoint capability has its route, every /api/v1
# route is named here. A new endpoint therefore adds its line here or turns
# that spec red.
#
# Entry point: names
module Api
  module V1
    module Capabilities
      # Minor for an additive change (a new endpoint, field or capability), major
      # never: an existing name, field or meaning does not change. 1.2.0 added
      # the People API; 1.3.0 added the REST ticket view (R1); 1.4.0 adds
      # time_sessions.book (R6); 1.5.0 adds posts.plain (R3a); 1.6.0 adds
      # knowledge.search (R2); 1.7.0 adds tickets.changes (R3b); 1.8.0 adds a
      # comment's attachments (R7), a field and no capability: a client takes
      # its presence as the signal; 1.9.0 adds meetings.create and the field
      # meeting_inbox on projects.list; 1.10.0 adds meetings.list and meetings.show
      # (R8); 1.11.0 adds terms.list, the working terms of an organisation's
      # glossary (K4c); 1.12.0 adds meetings.glossary_replacements, the list of
      # what a device replaced from the glossary, on meetings.create and
      # meetings.show (K4d); 1.13.0 adds token.kind and token.ends_at on me.show,
      # fields and no capability: a device token (kind app_session) lives while
      # it is used, until ends_at; 1.14.0 adds app_sessions: this server signs a
      # device in with e-mail and password at POST /api/auth/v1/app_sessions (a
      # door of its own, outside /api/v1) and keeps its token alive while used;
      # 1.15.0 adds app_session.revoke: a client signs out by revoking the token
      # it calls with; 1.16.0 adds notifications.arrival: arrived_at on the rows of
      # notifications.list, when a row's latest event reached the inbox (later than
      # its last_event_at when the delivery ran late), and the cursor
      # arrived_since, which cuts and orders on it; last_event_at and since keep
      # their meaning; 1.17.0 adds notifications.mark_as_unread (a read row back to
      # unread, an archived one stays archived; unlike the web's row menu it never
      # brings an archived row back) and notifications.filters:
      # organisation_ids[], kinds[] and q on notifications.list narrow the rows and
      # every counter after the rights; without them every answer is as before.
      # A patch narrows who is answered and changes no name, field or meaning:
      # 1.16.1 opens tickets.list, tickets.create and
      # projects.ticket_attribute_definitions through the project gate of the other
      # project doors (404 for a project the token's owner cannot open, where it was
      # 403 or, for a role that reads every project, an answer), hands the ticket
      # fields and meta.available_statuses only to a reader of the project's tickets
      # (empty otherwise), and answers meetings.create for a named project its owner
      # cannot open as 404, whatever state the project is in.
      # 1.18.0 adds the conversations of the token's owner: conversations.list
      # (above the organisations), conversations.show, conversations.posts,
      # conversations.read and conversations.post, only where conversations are
      # switched on and for a token that reaches the organisation with every
      # project; the field conversations_enabled on organisations.list, a field
      # and no capability; and notifications.listed_elsewhere: listed_elsewhere=exclude
      # on notifications.list leaves out the rows about a conversation where
      # conversations are on, in the rows and in every counter. Without it every
      # answer is as before. The field state of a conversation is open or alone.
      # 1.19.0 adds the people above the organisations of the token's owner:
      # all_people.list and all_people.show, read only, merged as the web's /people
      # merges them for that person, from the organisations the token reaches with
      # every project and where its owner holds the people right.
      # 1.20.0 adds a new conversation over a token: conversations.recipients,
      # whom the owner may write to in one organisation (the people of the web
      # form, q and pages), and conversations.create, a conversation with its
      # first message, origin `token`, behind the doors of the conversations and
      # with the same-key lock of conversations.post.
      # 1.21.0 adds tickets.embeds: include_embeds=true on tickets.attachments also
      # lists the files attached to the description and to the comments the reader
      # may read whose node there still verifies, one row per file and text with
      # embed_sgid and embed_sgids, the sgids of its nodes in description_html or
      # body_html, a signed url like every row, and on every row url_expires_at,
      # width, height and decode_refused. Without it the rows have the fields they
      # had. The url of a row is the same within a slot of five minutes from here
      # on, with and without the switch (SlotSignedUrl).
      # 1.22.0 adds notifications.bundles: bundle=subject on notifications.list
      # answers one row per subject with the counts of its bundle, the list the
      # web inbox shows (Notifications::SubjectBundle), and on the three row
      # actions lets the row stand for its subject. Without it every answer is
      # as before.
      # 1.23.0 adds notifications.lines: every row of notifications.list carries
      # `line` (text, detail, quiet), the short line under the subject in the
      # reader's language (Notifications::RowLine), and every `bundle` carries
      # `quiet`. `message` now names the values a ticket's sentence asks for
      # instead of falling back. Without it the rows have the fields they had.
      # 1.25.0 adds `preferences` beside `data` and `permissions` on tickets.show
      # and tickets.by_number, with and without pages: `timeline_order` is
      # newest_first or oldest_first, the order the reader chose for a ticket's
      # timeline on the web (User::PreferenceStore). A field and no capability:
      # a client takes its presence as the signal; without it oldest first.
      # 1.26.0 adds push_subscription.show, .update and .destroy: the Web Push
      # address (RFC 8030) where the client of the calling token hears about new
      # notifications, one per token and one per address, on a host of
      # LALABASE_PUSH_HOSTS; and the field `push` on me.show (enabled: the
      # instance sends push at all, hosts: the hosts an address may name), the
      # same for every token like this list: whether a write is refused is
      # token.read_only.
      # 1.27.0 adds `picture` to every person with an account that REST names
      # (Api::V1::PersonRef): the creator, assignees and comment authors of a
      # ticket, the creator of a time booking, the actor of an activity and of a
      # notification, the people and authors of a conversation, the recipients,
      # the rows and cards of the directory and of all_people, the creator of a
      # meeting. { url, version } or null: url is the signed
      # address of the picture the web shows (96x96, square), the same within a
      # slot of ActiveStorage.urls_expire_in; version stays while the picture does.
      # A field and no capability; null for a contact and without a picture. me.show
      # and the MCP tools carry none.
      # 1.27.1 answers conversations_enabled on organisations.list as true for every
      # organisation: conversations are on in every one. The field stays, a value
      # that no longer varies, and listed_elsewhere=exclude on notifications.list
      # leaves out the rows about a conversation in every organisation.
      # 1.28.0 adds organisation_meetings.list: the meetings of one organisation
      # across its projects, the rows of meetings.list with `project` (id, name)
      # and `mine` on each, q and pages as there, and mine=1 for the meetings the
      # token's owner created or takes part in with the account. It holds the
      # meetings meetings.show opens for the same token.
      # 1.29.0 names the files of a message: `files` on every post of
      # conversations.posts and conversations.post (id, filename, content_type,
      # byte_size, preview), `withdrawn_files` (a count) and
      # `last_message.files_count`; and two reads, conversations.file (the file,
      # with byte ranges and a validator) and conversations.file_preview (the
      # small picture of an image). `preview` says the instance makes such a
      # picture of the file's kind; the request may still answer 404 (bytes gone,
      # an image it does not decode). One 404 for every refusal, a read-only
      # token reads.
      # 1.30.0 adds multipart files[] to conversations.create and
      # conversations.post (conversations.upload) and posts.create (posts.upload).
      # 1.30.1 holds conversations.read to its Idempotency-Key, as every other
      # write: a request that comes again with its key gets the stored first
      # answer, and a key that comes again with another post is refused (422
      # idempotency_key_reused). Since 1.20.0 the key was ignored there; the mark
      # itself was safe to send again all along. No name, field or meaning changes.
      API_VERSION = '1.30.1'

      # name => [verb, path as the router spells it]
      ENDPOINTS = {
        'me.show' => ['GET', '/api/v1/me'],
        'app_session.revoke' => ['DELETE', '/api/v1/app_session'],
        'push_subscription.show' => ['GET', '/api/v1/push_subscription'],
        # Rails routes an update as PATCH and PUT; a client sends PUT.
        'push_subscription.update' => ['PATCH', '/api/v1/push_subscription'],
        'push_subscription.destroy' => ['DELETE', '/api/v1/push_subscription'],
        'organisations.list' => ['GET', '/api/v1/organisations'],
        'people.list' => ['GET', '/api/v1/organisations/:organisation_id/people'],
        'people.show' => ['GET', '/api/v1/organisations/:organisation_id/people/:id'],
        'meetings.create' => ['POST', '/api/v1/organisations/:organisation_id/meetings'],
        'organisation_meetings.list' => ['GET', '/api/v1/organisations/:organisation_id/meetings'],
        'terms.list' => ['GET', '/api/v1/organisations/:organisation_id/terms'],
        'projects.list' => ['GET', '/api/v1/projects'],
        'projects.ticket_attribute_definitions' => ['GET', '/api/v1/projects/:id/ticket_attribute_definitions'],
        'knowledge.search' => ['GET', '/api/v1/projects/:project_id/knowledge'],
        'meetings.list' => ['GET', '/api/v1/projects/:project_id/meetings'],
        'meetings.show' => ['GET', '/api/v1/meetings/:id'],
        'tickets.list' => ['GET', '/api/v1/projects/:project_id/tickets'],
        'tickets.create' => ['POST', '/api/v1/projects/:project_id/tickets'],
        'tickets.by_number' => ['GET', '/api/v1/projects/:project_id/tickets/number/:number'],
        'tickets.show' => ['GET', '/api/v1/tickets/:id'],
        'tickets.update' => ['PATCH', '/api/v1/tickets/:id'],
        'tickets.changes' => ['POST', '/api/v1/tickets/:id/changes'],
        'tickets.activities' => ['GET', '/api/v1/tickets/:id/activities'],
        'tickets.attachments' => ['GET', '/api/v1/tickets/:id/attachments'],
        'posts.create' => ['POST', '/api/v1/tickets/:ticket_id/posts'],
        'posts.show' => ['GET', '/api/v1/tickets/:ticket_id/posts/:id'],
        'time_sessions.list' => ['GET', '/api/v1/tickets/:ticket_id/time_sessions'],
        'time_sessions.create' => ['POST', '/api/v1/tickets/:ticket_id/time_sessions'],
        'time_sessions.open' => ['GET', '/api/v1/time_sessions/open'],
        'notifications.list' => ['GET', '/api/v1/notifications'],
        'notifications.mark_as_read' => ['POST', '/api/v1/notifications/:id/mark_as_read'],
        'notifications.archive' => ['POST', '/api/v1/notifications/:id/archive'],
        'notifications.mark_as_unread' => ['POST', '/api/v1/notifications/:id/mark_as_unread'],
        'notifications.mark_all_as_read' => ['POST', '/api/v1/notifications/mark_all_as_read'],
        'conversations.list' => ['GET', '/api/v1/conversations'],
        'conversations.show' => ['GET', '/api/v1/conversations/:id'],
        'conversations.read' => ['POST', '/api/v1/conversations/:id/read'],
        'conversations.posts' => ['GET', '/api/v1/conversations/:conversation_id/posts'],
        'conversations.post' => ['POST', '/api/v1/conversations/:conversation_id/posts'],
        'conversations.recipients' => ['GET', '/api/v1/organisations/:organisation_id/conversation_recipients'],
        'conversations.create' => ['POST', '/api/v1/organisations/:organisation_id/conversations'],
        'conversations.file' => ['GET', '/api/v1/conversations/:conversation_id/posts/:post_id/files/:id'],
        'conversations.file_preview' => ['GET', '/api/v1/conversations/:conversation_id/posts/:post_id/files/:id/preview'],
        'all_people.list' => ['GET', '/api/v1/people'],
        'all_people.show' => ['GET', '/api/v1/people/:id']
      }.freeze

      # Abilities that are not one endpoint: `idempotency` (the Idempotency-Key
      # header on every write, D7), `error_codes` (`code` on every error body, D6),
      # `tickets.paging` (the opt-in pages of comments and attachments on
      # tickets.show and tickets.by_number, R1), `time_sessions.book`
      # (shared duration/date validation and actor-backed booking, R6), and
      # `posts.plain` (posts.create takes post[format] html or plain, by the
      # rule the MCP tool post_comment writes by, Posts::Comment; R3a), and
      # `meetings.glossary_replacements` (meetings.create takes the list
      # meeting[glossary_replacements] of what the sender replaced from the
      # glossary, meetings.show hands it back; K4d), `app_sessions` (the
      # sign-in door /api/auth/v1 hands out device tokens, kind app_session,
      # whose expiry moves with their use; no /api/v1 endpoint of its own), and
      # `notifications.arrival` (notifications.list names arrived_at on every row
      # and takes the cursor arrived_since, the one to poll by: a row the fanout
      # writes late keeps the old time of its event in last_event_at), and
      # `notifications.filters` (notifications.list takes organisation_ids[], kinds[]
      # and q, Notifications::InboxQuery and Notifications::Kinds), and
      # `notifications.listed_elsewhere` (notifications.list takes
      # listed_elsewhere=exclude, Inbox::ListedElsewhere: a client that shows
      # conversations in a place of their own lists and counts them there only),
      # `tickets.embeds` (tickets.attachments takes include_embeds=true,
      # Tickets::EmbeddedFiles: a client that draws description_html and body_html
      # itself gets a signed address for every file attached to that text whose
      # node there still verifies; a node naming a file of another text, or signed
      # with a key no longer accepted, gets none, on purpose), and
      # `notifications.bundles` (notifications.list takes bundle=subject and
      # answers one row per subject with `bundle` on every row; mark_as_read,
      # archive and mark_as_unread take it and answer `bundle` too,
      # Notifications::SubjectBundle), and `notifications.lines` (every row of
      # notifications.list carries `line` with text, detail and quiet, and a
      # bundle says whether it is quiet, Notifications::RowLine: a client draws
      # its own card from them instead of the sentence in `message`).
      FEATURES = %w[idempotency error_codes tickets.paging time_sessions.book posts.plain
                    meetings.glossary_replacements app_sessions notifications.arrival
                    notifications.filters notifications.listed_elsewhere tickets.embeds
                    notifications.bundles notifications.lines conversations.upload posts.upload].freeze

      def self.names
        (ENDPOINTS.keys + FEATURES).sort
      end
    end
  end
end
