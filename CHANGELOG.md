# Changelog

What changes from release to release, for the people who run Lalabase. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

**Versions are dates:** `YEAR.MONTH.PATCH`, the month without a leading zero
(`2026.11.0`, `2027.1.0`). A release usually comes once a month; a second one in the
same month, typically a security fix, counts up the last number (`2026.11.1`).

**`main` is what our hosted service runs. To run your own instance, install a release**
(a tag), not `main`.

Every release has **Upgrade notes**: what you have to do when you update (a new
environment variable, a task that runs once, a new system dependency). Read them before
you update. Migrations and the data backfills run by themselves when the container
starts (`db:prepare lalabase:data_backfills`). Without Docker, run
`bin/rails db:migrate lalabase:data_backfills` after each update.

## [Unreleased]

### Added

- Internal services can track approvals, build attempts and activation history for
  search indexes, and can search, fill and inspect one such index at a time, through
  OpenAI, Google Vertex AI and compatible endpoints. The AI settings can show a changed
  search model, estimate what a new index takes and ask for a confirmation. All of this is
  disabled in the application. Upgrading keeps the current search settings, the models of
  the current index and the package choice, and starts no rebuild.

- Run `bin/rails "embeddings:preflight[ORGANISATION_ID]"` to check local search inputs,
  coverage and the estimated cost of a new index for one organisation. The report
  shows gaps even when AI is off. It sends no content and starts no work.
  Use `LOCALE=en` for English explanations.

- Messages can carry files. The reply field and the form that starts a conversation take
  several files at once, by the "+" at the left edge of the text field, by dropping them on
  the form or by pasting a picture; a message may consist of files alone. A chosen picture
  shows as a small tile of itself before the message is sent. A message takes at most 20
  files, each at most 50 MB, and everything sent with it, files and text, may be at most
  116 MB, the limits of tickets and comments. A message that is refused keeps its chosen
  files in the form, so nobody has to pick them again. The files show below the text of the
  message for everybody who reads the conversation.
- The person who sent a file can take it back later, one file at a time, after a question.
  The file is gone for everybody in the conversation; the message, its text and its other
  files stay, and the message says that a file was removed, without its name. Nobody is
  notified. A copy somebody downloaded before stays with them.
- "+ Person" in the head of a conversation takes an e-mail address as well. Below the
  members to add, a member whose role takes a seat types one address and invites it into
  the conversation. The person joins the organisation as a guest when they accept, and then
  reads everything written so far. While the invitation waits, the conversation says until
  when, as for an invitation sent with a new conversation. An address has one such line per
  conversation, however often it is typed: a period that runs starts again, and an
  invitation that ran out is sent again. (An invitation whose role an admin changed on the
  members page keeps its period.) Somebody who was alone in the conversation can write
  again while the invitation runs. Nobody is notified and the conversation gets no entry
  before the person accepts. A person sends at most 20 invitations from conversations an
  hour, counted together with those of a new conversation and "Invite again". A guest has
  no such field, and neither has the public demo.
- The REST API lists the meetings of one organisation across its projects, as "Alle
  Meetings" does on the web: `GET /api/v1/organisations/:organisation_id/meetings` with
  search and pages like the list of a project, and `mine=1` for the meetings the token's
  owner created or takes part in with their account. Each row names its project (`project`
  with `id` and `name`) and says whether it is the owner's own (`mine`). The list holds the
  meetings `GET /api/v1/meetings/:id` opens for the same token. Capability
  `organisation_meetings.list`, API version 1.28.0.
- The mail about new messages names the files of each message, in their order, with their
  number and a line that they open in Lalabase. It carries no file, no picture and no link
  to a file. A file taken back before the mail leaves is a number in it, never a name.
- The token API (version 1.29.0) lists the files of every message (`files`: id, name, type,
  size and whether there is a small picture; `withdrawn_files`, a number) and
  `last_message.files_count`, and hands a file and the small picture of an image out at
  `GET /api/v1/conversations/:conversation_id/posts/:post_id/files/:id` and `.../preview`.
  Every read asks again whether the person reads the conversation; a read-only token reads.
  A file that is missing, closed or taken back answers one JSON 404. Only the web page
  takes a file back, and MCP shows none.
- API 1.30.0 accepts multipart `files[]` when starting a conversation or replying
  (`conversations.upload`) and when commenting on a ticket (`posts.upload`). The limits
  are the same as on the web. Comments still require text. Retry unchanged uploads
  with the same `Idempotency-Key` to receive the original answer.
- The projects of an organisation have a page of their own, "Projekte" in the sidebar: a
  table of every project the reader may see, with its open and overdue tickets, the hours
  not billed yet, the last activity and a dot for unread notifications. The tabs "Alle",
  "Angepinnt" and "Mit offenen Tickets" narrow it, a search finds a project by its name,
  and every column head sorts. Pinned projects come first, then by last activity. The pin
  in front of a project's name puts it into the sidebar or takes it out, as the pin there
  does. The page shows the same figures as the project table of the overview.
- A microphone button beside the fields people write in: what somebody says is written at the
  cursor while they speak. It stands at the reply field and the new message of a
  conversation, at the comment and the description of a ticket, and in the assistant. Before
  the first time, the page names the provider that will listen and waits for a yes. Lalabase
  stores no recording, and a dictation ends by itself after ten minutes or after a minute
  without a word. "Send" and "Translate" wait for the last words. The button is always there;
  where no speech recognition is set up, a click says why. See the upgrade notes.

### Changed

- The menu of the admin area is a sidebar beside the page, so the lists get the whole height.
  On a phone a button opens it as a drawer; the button of the old menu opened nothing there.
  The dashboard shows the three newest organisations, the three newest users, the five mails
  sent last and the deployment that runs, instead of repeating the menu as tiles.
- Eight more pages of the admin area have the layout of the organisations and the users. The
  accounts of the admin area, the e-mail dashboard, the AI credentials, the AI packages and
  the chat personas are lists with a search, filters and columns to choose, and open a row in
  a panel beside the list. The deletion register and the deleted users are such lists without
  a panel, and the system settings are one page of plain sections. The list of the AI
  credentials offers "delete" and "disable" only where they are possible, and the panel says
  why where they are not.
- The pages of one organisation, one user, one set of AI credentials and one AI package in the
  admin area have the layout of its settings: one column of sections, each with what can be
  changed in it. The page of an organisation adds its AI limit up while it is typed. The page
  of a user lists the rights in single projects by what the person may write, read and not
  see, and an account is deleted in the last section of that page instead of a dialog; the
  address still has to be typed. The page of AI credentials names the packages that use them
  and says why they cannot be deleted.
- The security events in the admin area are a list with a search, a filter by the kind of
  event and a panel with everything the log holds about one event, the reason of a failed
  sign-in included. Accounts with 3 and IP addresses with 5 failed sign-ins within 24 hours
  stand above the list. The column for the severity is gone: it showed the same for nearly
  every event.
- The activities of all users and those of one user are lists of the same kind. They go back
  as far as the log does, 25 rows a page; before, they ended after the newest 100. The list
  of all users is searched by name, e-mail address or IP address, and both are filtered by
  activity, category, status and date. The CSV export holds what the list is narrowed to,
  every page of it.
- The users in the admin area have the list of the organisations: search by name or address,
  filters for the state and the organisation, columns to choose, and a panel beside the list
  that switches an account on or off and takes somebody out of an organisation. The list
  says when an account is locked, unconfirmed or about to be deleted. Deleted accounts are
  no longer in it; they keep their own page, linked from the statistics.
- Open a role beside the organisation's role list or edit its permissions in the
  comparison. Both views keep the same draft. The list shows how many members
  and pending invitations use each role. Move them and choose a new default
  before deleting a role that is still in use.
- The archived projects are a tab of the page "Projekte", "Archiviert", for account admins,
  with the search of that page. The section "Archiv" of the management area is gone; its
  old address leads to the tab. On a phone the projects page links to it.
- The sidebar names the projects with its row "Projekte" instead of a label above the
  project list. The plus for a new project stands at the end of that row and is always
  shown; a dashed line sets the project list apart. After a project is created, deleted
  or refused, the page that follows is the list of the projects instead of the overview.
- Tickets, comments and documents take files up to a limit; before, they had none of their
  own. A file may be at most 50 MB. One save of a ticket or of a comment takes at most 20 new
  files, a document version is one file, and everything sent with one save, files and text,
  may be at most 116 MB. Over a limit nothing is stored and the answer names the limit: a
  comment stays in its field with what was typed and chosen, a new ticket or document keeps
  its text in the form. A message beside the form stands until it is closed or the next form
  is sent. Without JavaScript a save over 116 MB ends on a page that says the request is too
  large. Files that are stored already stay as they are, larger ones too. The codebase
  import, pictures inside a text and profile pictures keep the limits they had.
- The page of the app seats says more plainly what happens when a seat is taken away: the
  person can go on for up to 7 days, because the app also works without a network, and with
  a network it usually ends sooner. It also says that a seat and a subscription of one's own
  from Apple are paid for twice, and that only that person can cancel the subscription.
- The API tokens of an account are a table like the other lists: scope, state, end and last
  use of a token stand under heads of their own, and renaming and revoking are behind
  "···". What tokens are for is explained in a lane beside the list. Whoever closes it
  does not see it again until they open it with the "?" of the page.
- Every page stands on the background of the lists, and the sidebar alone on its own tone.
  The overview, the choice of an organisation, "Mein Konto", the help, and the dashboard and
  settings of a project had the tone of the sidebar.
- Dates, numbers and amounts follow the language of the interface on every page: "8,0 h",
  "80 %" and "3. März" in German, "8.0 h", "80%" and "€1.00" in English. The customer export
  of a billing writes its dates and its file name in that language as well.
- The CSV files of the mail log and of the user activities in the admin area have German head
  lines, as the admin area is German. If you read such a file by program, go by the position
  of a column, which did not change, not by its name.
- What the AI writes for people comes in the language of the person who asked for it: the
  summaries of tickets, documents and meetings, the analyses of a meeting, ticket
  suggestions, customer descriptions and the AI answer in a ticket. Somebody who uses
  Lalabase in English gets them in English, also from a German source; work that runs in the
  background keeps the language of the person who started it. Before, they were always
  German. A summary that is kept (of a ticket, a document, a meeting) is written in the
  language of whoever caused it and is the same for every reader. The assistant still
  answers in the language of its chat. Texts that exist stay as they are.
- A person who signs up without a name for the organisation gets one in the language of the
  form, "Organisation von ..." in German.
- Before AI is switched on, the overview names where the organisation's content would go
  under its current settings: one line per recipient, with the tasks it would serve (chat and
  analyses, the helper tasks, search, indexing, dictation). A recipient is named by its
  provider and the public label of the access, a compatible endpoint by that label and its
  host. A task without a usable access has no line. Nothing is sent to a provider to draw
  the list. The fixed sentence that named OpenAI and Anthropic in the USA is gone.
- The public demo switches its AI on only through a published package named by
  `LALABASE_DEMO_AI_PACKAGE_ID`. Without one, or when the package is withdrawn or cannot
  serve chat and search, the demo starts each night with AI, the assistant and the indexing
  off.

### Fixed

- Clearing a permission in the role editor now revokes it on save. Previously
  an unchecked box could leave the permission in effect.
- When a file of a comment was refused, the comment was saved without it and without a word.
  It is not saved at all now, and a comment that could not be saved stays in its field:
  before, its text was gone, and a failed edit ended in an error.
- A new ticket was saved although one of its files was refused, and the form came back
  without a word, so the ticket was easily created a second time. The files are checked
  before the ticket is saved now. Where a file is refused only after that, the answer says
  that the ticket is saved and its files are not.
- The form of a ticket that could not be saved lost the chosen assignees and tags and the
  files marked for removal. It comes back with them now. An edit that ended in an unexpected
  error was answered as saved; the form says now that something went wrong. A message that
  arrives while the form is open stands in front of it; before, it lay behind the form. And
  after a save that failed, the form asks before it closes with what was typed.
- A form sent in the first moments of a page, or after the page had stood idle, could go
  nowhere without a word: a filter did not filter, a reply stayed in its field, a button did
  nothing. The page checks the session in that moment; the form waits for the check now and is
  sent right after it.
- After "Delete conversation", the page could end at the address of the conversation that was
  just deleted, without the line that says so, when it asked for new messages in the same
  moment. It leads to the list now.
- On a phone, a list that opened in its desktop layout took taps for a moment before the
  phone's layout replaced it, and they were lost. It is replaced at once now.
- The preview of a mail in the e-mail dashboard opens again; an error in the script of the
  page had stopped it. The sections for the registration and the deletion of accounts in the
  system settings show what was saved after every save, not only after the first one. The text
  beside the deletion says what the job does: it deletes overdue accounts once a night, not
  once an hour.
- The CSV export of the security events in the admin area works again; its link led to an
  address without an answer. The page also opens again when one of its events belongs to a
  deleted account; before, it ended in an error. The same holds for the export of the
  activities and for a single activity.
- The admin area can take a user out of an organisation again. The removal failed with an
  error for every organisation that has an admin. The last active admin of an organisation
  still cannot be removed.
- Many texts were written in one language only and showed in both: buttons, filters, notices,
  lines of the notification mails, the summary of the AI indexing. They follow the language of
  the interface now. Where a German page said "3 days ago" or "March", it speaks German.
- The form for an API token names the day the token ends by the period that was chosen.
  Before, the line stayed at 30 days.
- Two kinds of notification mails showed internal ids below the text. They are gone.
- A request to OpenAI or a compatible endpoint carries only the key and the organisation ID of
  the access it was made for. An organisation ID set for the process
  (`OPENAI_ORGANIZATION_ID`) went along with every request whose access named none, the
  endpoints of other providers included. Requests to Anthropic no longer take an address or
  headers from `ANTHROPIC_BASE_URL` and `ANTHROPIC_CUSTOM_HEADERS`, and a redirect to another
  host is refused before the request would be sent there.
- The token API ignored the `Idempotency-Key` of `POST /api/v1/conversations/:id/read` since
  version 1.20.0: a request sent again with its key answered the counts of that moment, and a
  key reused with another message was not refused. The read mark itself was never wrong. A
  repeated request gets the stored first answer now and a reused key is refused, as on every
  other write. API version 1.30.1.

### Upgrade notes

- The limits for the files of tickets, comments and documents are part of the code, there is
  no setting for them. A reverse proxy of your own has to let a request of 116 MB through,
  otherwise it refuses first, with a page of its own (nginx: `client_max_body_size`, 1 MB
  unless you set it). The Caddy of `compose.yml` sets no limit, there is nothing to do.
  The codebase import sends its archive, up to 1 GB, to `/rails/active_storage/`: leave that
  path a larger limit if you use the import. Every refusal writes one line to the log,
  `[UploadLimits] upload refused: ...`, with the numbers and without the name of the file.
- The microphone button needs a speech recognition, and none is set up by the update. In the
  admin area, under the AI credentials, create one with the purpose "Speech recognition (live)";
  the preset "Mistral (EU)" of that purpose fills in the endpoint and the model, the key and the
  price per hour of audio are yours. OpenAI works as well. The credential serves every
  organisation without a key of its own whose chat credential (or package) it keeps in the EU
  where that one is: an organisation that chats on an EU credential is not heard by a service
  outside it. An organisation with its own OpenAI or Mistral key is heard on that key. The button works over https only, and a reverse proxy must not forbid the
  microphone (`Permissions-Policy: microphone=()`). A dictation runs over the WebSocket of
  `/cable` and runs in the web process, in a thread of its own; a process takes 25 at once.
- `OPENAI_ACCESS_TOKEN`, `OPENAI_ORGANIZATION_ID`, `ANTHROPIC_BASE_URL` and
  `ANTHROPIC_CUSTOM_HEADERS` are no longer read. Set up the AI access in the admin area under
  the AI credentials, with its organisation ID there where the account needs one. Check an
  instance that sent its AI requests through a gateway named in one of these variables.
- A public demo (`LALABASE_DEMO=1`) with AI needs `LALABASE_DEMO_AI_PACKAGE_ID`, the id of a
  published package with a usable default tier and embedding access, in the environment of
  the setup task and of the process that runs the nightly reset. Without it the demo has no AI.

## [2026.12.2] - 2026-12-12

<!-- drafted from 1b40cbb604d1efa30bb68dd185a17fc8a279dbd4 -->

### Added

- Messages: members of an organisation write to each other, for instance an agency and its
  client. "Nachrichten" / "Messages" is a place of its own in the sidebar, with a list, the
  conversation opened beside it and a count of the conversations with something unread. A
  person in several organisations has one list of all of them at `/conversations`. An open
  conversation shows new messages without a reload, and the date stands once per day.
  Every organisation has it, there is no switch. Only the people who take part in a
  conversation read it; an account admin who takes no part does not (#308), (#310), (#339),
  (#343), (#349), (#352), (#436).
- A translate button under the fields a message is written in: it puts the writer's own draft
  into another language through the organisation's AI, and names the provider before the
  click. A message somebody else wrote in another language has a translate button of its own;
  the translation is kept at the message, so every later reader of that language gets it
  without asking the AI again (#336), (#355), (#356), (#365).
- The head of an open conversation has its rarer actions: "···" gives the conversation a
  title or a project label, mutes it (no notification and no mail about it) and archives it,
  with the way back for both; "+ Person" shows who takes part, adds a person, who then reads
  everything written so far, and removes one. The creator is never removed, and nobody
  removes themselves. The lists of the conversations have "All" and "Archived"; a new
  message takes a conversation out of the archive unless the person muted it (#396).
- A conversation can invite somebody by e-mail address. "To" of a new conversation is a
  people field that suggests people while typing, like "To" of a mail program, and offers a
  full address that matches nobody as an invitation as a guest. The person joins the
  organisation as a guest when they accept and reads that conversation. Only a member whose
  role takes a seat invites. An invitation runs per conversation; while it waits, the
  conversation says until when, and offers "Invite again" once it ran out. The field needs
  JavaScript (#397), (#413).
- A guest of a conversation starts at the list of the conversations, finds Notifications and
  Messages in the sidebar, and is marked "(Gast)" / "(guest)" in the lists and the head of a
  conversation (#398).
- A mail about new messages: one mail per participant and conversation that collects what
  they have not read, after a wait. The setting "E-Mail bei neuen Nachrichten" / "Email about
  new messages" on the notification settings page answers never, only while I am not in
  Lalabase (the default) or always, and the mail has an unsubscribe link. A muted
  conversation sends none. A line under one's own newest message says when the others will
  be told. A reply to the mail goes to a noreply address, not to the sender of the instance
  (#395), (#400).
- Somebody left alone in a conversation (the last other reader left, was removed or
  deactivated, or an invitation ran out) sees a notice above the reply field instead of
  writing into the void, with "Add person", and gets one mail about it (#416).
- Before a member leaves, they can hand their conversations over. "Prepare handover" in
  the "···" of the list shows the conversations in which at most one person would be left
  without them, and each row opens the participants to add somebody. An account admin can ask
  a member to do so on the members page; the member gets a notification that leads to that
  list. The admin learns neither which conversations those are nor how many (#418).
- An account admin can propose a successor for the conversations in which somebody is alone
  (members page, "···"). The person who is alone agrees or declines, above the reply field; a
  mail tells them about it. Whoever joins reads the whole history. The admin gets no answer
  about the conversations, their number or the outcome (#421).
- A conversation can be deleted, by the person who started it, while they take part. Once
  that person is no active member of the organisation any more, everybody who takes part may.
  The messages are gone for everybody in it, and nobody is told (#430).
- A conversation whose last reader was removed, deactivated or erased is kept, with its
  messages, and nobody reaches it. A deactivated person who is active again reads it as
  before (#429).
- While the assistant works on an answer, three pulsing dots and "Thinking…" stand under
  the last message, and the dots alone while the answer streams in (#412).
- An organisation with an AI access of its own chooses its chat model from a list of the
  models its key can use, at any time and without typing the key again. The form of the
  access shows the fields of the chosen provider only (#431).
- Push notifications for clients. A client names a Web Push address (RFC 8030) for its
  access token with `PUT /api/v1/push_subscription`, reads it back with `GET` and removes it
  with `DELETE`: one address per token, and an address that a token of another person names
  moves over to that token. The address has to be https, on a host of `LALABASE_PUSH_HOSTS`,
  and lead to public addresses; the answer names its host only. A comment on a ticket, a
  message in a conversation (a second one into a conversation still unread too), an
  assignment to the reader and a mention send one push to each subscription of the reader;
  the reader's own actions, quiet edits and every other notification send none. Everything is
  asked again when the push goes out: the switch, the token, whether the person may still
  sign in and still reads the notification, whether it is still unread, whether the address
  still leads outward. `GET /api/v1/me` names `push` with `enabled` and `hosts`.
  Capabilities `push_subscription.show`, `push_subscription.update` and
  `push_subscription.destroy`, API version 1.26.0 (#420).
- "Push notifications" in the admin settings switches push off and on for the instance. Off,
  the API refuses a new subscription and nothing is sent (#420).
- The REST API names the profile picture of every person with an account it lists, so a
  client can show the picture the web shows beside the name: tickets (creator, assignees,
  comment authors, activity actors), comments, time bookings (creator), notifications
  (actor), conversations (people, authors), recipients, the people directory,
  `GET /api/v1/people` and meetings (creator).
  Each carries `picture` with `url`, a signed address of the 96×96 picture that needs no
  session and stays the same for a while, and `version`, which changes only with the
  picture; `null` for a contact and for a person without a picture. A field and no
  capability; `GET /api/v1/me` and the MCP tools are as before. API version 1.27.0 (#427).
- The REST API names the order a reader chose for a ticket's timeline on the web
  (preferences, tickets): `GET /api/v1/tickets/:id` and `GET
  /api/v1/projects/:project_id/tickets/number/:number` carry `preferences.timeline_order`,
  `newest_first` or `oldest_first`, beside `data` and `permissions`, so a client shows the
  comments in the same order. A field and no capability; `data` and `permissions` are as
  before. API version 1.25.0 (#419).
- Invitations name a role and a language. The invited person joins with that role, and the
  mail and the page behind its link come in that language. Role and language of a pending
  invitation can be changed without sending a new link (#334), (#335), (#337).
- The admin e-mail log lists every mail the instance sends: invitations, confirmation,
  password reset and unlock as well, not only notifications. These rows store no body,
  because their links work as keys (#331).
- The participant field of a meeting offers the people of the directory ("Personen"); a person
  picked there is linked to the meeting (#360).
- Every notification of `GET /api/v1/notifications` (and of the MCP tool
  `list_notifications`) carries `line`, a short line for a client to draw under the
  subject, in the reader's language: `text` says who did what, without the ticket's number
  or title; `detail` adds the excerpt of a public comment or is `null`; `quiet` marks an
  edit that tells less than a comment or an assignment (the description, the title, the
  fields, the watchers, a general change of the ticket), which a client may draw quieter.
  An assignment names its person to the other readers and says "you" only to that person;
  a deleted person, or one an assignment of another organisation named, is named to no
  one. Every type of notification has words of its own in both languages, a bulk change of
  tickets and the code index too, never the name of the type. With `bundle=subject` every
  `bundle` adds `quiet`: true when every unread notification in it is quiet, or, with none
  unread, when the row shown is. The names are read once per page. Capability
  `notifications.lines`, API version 1.23.0, MCP server version 0.21.0 (#415).
- The notifications of an access token can be read bundled, as the inbox in the browser
  shows them. `GET /api/v1/notifications?bundle=subject` answers one row per subject (a
  ticket, a project, a conversation) instead of one per notification: the row is the
  subject's newest event and carries `bundle` with `total` (the notifications it stands
  for), `unread` (how many of them are unread) and `arrived_at` (the newest arrival among
  them, what the bundles are ordered by). `meta.total` counts bundles then, `unread_total`
  and `by_organisation` keep counting notifications. A bundle is made of the rows the other
  parameters let through (`status`, the filters, `listed_elsewhere`); together with `since`
  or `arrived_since` the parameter is refused. On `mark_as_read`, `archive` and
  `mark_as_unread` the same `bundle=subject` lets the row stand for its subject: read and
  archive take every notification of the token's owner about that subject along, unread
  brings only the named row back, and the answer adds `bundle` with `total`, `unread` and
  `unread_before`. Without the parameter every answer is as before. Capability
  `notifications.bundles`, API version 1.22.0 (#402).
- The images inside a ticket's description and comments can be loaded with an access
  token. `GET /api/v1/tickets/:id/attachments?include_embeds=true` also lists the files
  embedded in the description and in the comments the reader may read, one row per file
  and text, each with a signed `url` like every row, with `embed_sgid`, the `sgid` of its
  first `action-text-attachment` node in that text's `description_html` or `body_html`,
  and `embed_sgids`, the `sgid` of every node of that file there; an attached file names
  both as null. A file that two texts hold (an image copied from the description into a
  comment) is a row under each, with the same `embed_sgid`: a client finds the row of a
  node by `attached_to`, `parent_id` and the sgid, not by the sgid alone. With the
  parameter every row also names `url_expires_at`, the moment its `url` stops opening the
  file (5 to 10 minutes after the call), and `width`, `height` and `decode_refused`: the
  canvas of an image as far as the file's record names it (null when it does not), and
  whether the server itself refuses to decode it, where the web shows a placeholder. The
  record holds the server's measurement or what the uploader sent, so the canvas is a
  hint; a canvas with a side above 2147483647 is not named, but still refused. The
  `url` is the original file, never a reduced picture, so a client still bounds what it
  decodes. The file behind an `id` never changes: a client keeps what it loaded by `id`
  and needs a fresh `url` only for a file it has not loaded yet. `include_embeds` without
  a value switches too, `true` and `false` count in any case; anything else is refused in
  the language of the token's owner. Without the parameter the rows have the fields they
  had. Capability `tickets.embeds`, API version 1.21.0 (#401), (#405).
- A conversation can be started with an access token. `GET
  /api/v1/organisations/:organisation_id/conversation_recipients` lists whom the token's
  owner may write to in that organisation (the people the form of a new conversation
  offers: the members they may see and the account admins, never themselves), by name,
  with a search (`q`, a part of the name in any case) and pages (`page`, `per_page` up to
  100, 25 by default); a row has an id and a name only. `POST
  /api/v1/organisations/:organisation_id/conversations` starts a conversation with
  `recipient_ids[]`, its first message (`body`, plain text) and optionally `title` and
  `project_id`, and answers its head as `GET /api/v1/conversations/:id` does. The
  recipients are notified as from the browser. With an `Idempotency-Key` a retry starts
  no second conversation. Only for a token that reaches the organisation with all its
  projects; everything else answers 404, a read-only token may list but not start.
  Capabilities `conversations.recipients` and `conversations.create`, API version 1.20.0
  (#379).
- The assistant reads a whole meeting: notes and transcript in pages, and a search that
  answers the passages holding the words, where it read only the first 8,000 characters of
  each before (#385).
- A billing account can book seats for the mobile app, and its owner and account admins
  give them to people on the page `/billing/:id/app_seats`. This is bookkeeping: the core
  writes no seat contract and unlocks nothing. A seat names the organisation it was given
  through, and an account admin sees and releases only the seats of their own organisations.
  The page says what a seat is for in the mobile app: recording, and writing in tickets.
  Notifications, messages and reading tickets work without a seat (#388), (#407), (#409),
  (#438).
- The people above the organisations can be read with an access token. `GET /api/v1/people`
  lists the people of every organisation of the token's owner as one list, merged the way
  the page `/people` merges them for that person, with a search (`q`), one organisation
  (`organisation_id`) and pages (`page`, `per_page` up to 100; a page beyond the end has no
  rows); a row has no contact details.
  `GET /api/v1/people/:id` answers the card of one person: every value with the
  organisations that hold it, the notes of each source and the last contact. The id is the
  address of one of the person's sources, and the address of every source opens the same
  card, which names the person by its first source. Read only, only from organisations the
  token reaches with all their projects and where its owner may see the people directory;
  everything else answers 404. Capabilities `all_people.list` and `all_people.show`, API
  version 1.19.0 (#357), (#362), (#363).
- Conversations can be read and answered with an access token. `GET /api/v1/conversations`
  lists the conversations of the token's owner above the organisations, with the unread
  counts; `GET /api/v1/conversations/:id` answers one, `GET
  /api/v1/conversations/:conversation_id/posts` its messages in pages, `POST
  /api/v1/conversations/:id/read` marks what was shown as read, and `POST
  /api/v1/conversations/:conversation_id/posts` writes a message. Only for the
  people in the conversation, and only with a token that reaches the organisation with all
  its projects; everything else answers 404. Capabilities `conversations.list`,
  `conversations.show`, `conversations.posts`, `conversations.read` and `conversations.post`,
  API version 1.18.0 (#354).
- `GET /api/v1/organisations` names `conversations_enabled` on every organisation. It is
  always `true`, for clients that ask it before they show conversations. API version 1.27.1
  (#436).
- `GET /api/v1/notifications` takes `listed_elsewhere=exclude`: the notifications about a
  conversation are left out, in the list and in every count. For a client that shows
  conversations in a place of their own. Without the parameter nothing changes. Capability
  `notifications.listed_elsewhere`.
- The token inbox narrows its list. `GET /api/v1/notifications` takes `organisation_ids[]`
  (some of the organisations the token reaches), `kinds[]` (`mention`, `assignment`,
  `comment`, `status`, `meeting`) and `q`, a search over the ticket title, the ticket number
  and the organisation name. A number matches whole, with or without `#`: `#12` finds ticket
  12, not 120. Only tickets are searched by title; a notification about a document, a note or
  a meeting is found by its organisation name only. The counts of the answer (`total`,
  `unread_total`, `meta.by_organisation`) follow the same choice. Malformed filters, unknown
  kinds and conflicting organisation selectors return 400 `invalid_input`, with a message in
  the token owner's language. A missing or unreachable organisation returns 404. Capability
  `notifications.filters` (#347).
- `POST /api/v1/notifications/:id/mark_as_unread` makes a read notification unread again. An
  unread or archived notification stays as it is, and the answer names its state. Unlike the
  web inbox, it never brings an archived notification back. Capability
  `notifications.mark_as_unread`, API version 1.17.0 (#347).

### Changed

- One word per thing: the list of what the system tells you is "Mitteilungen" /
  "Notifications" everywhere (it was "Inbox", "Benachrichtigungen" and "Meldungen"), and the
  place where people write to each other is "Nachrichten" / "Messages" (#323), (#326).
  A conversation is listed under Messages only, not among the notifications (#346).
- The sidebar inside an organisation starts with a search field, then Overview,
  Notifications, Messages and the Assistant; the search can no longer be pinned as a second
  bar (#329).
- The notification settings open beside the list of the notifications on a wide screen, and
  each change is saved at once. Every section says whether it holds for all organisations or
  for this one. An on/off setting is a checkbox like everywhere else, and it shows what
  applies: a channel nobody set is drawn as its default (#417), (#424), (#425).
- A notification about a meeting opens the meeting beside the list, and one about a ticket
  that was created in a project or moved in or out opens that ticket. Both opened a card
  with a link before. A change of many tickets at once opens a card that says what was done
  (#435), (#437).
- The signed `url` of a row of `GET /api/v1/tickets/:id/attachments` is the same in every
  answer within one slot of five minutes (counted from the full hour), where every call
  used to sign another one for the same file. This holds on the Disk service, the
  default; S3 and the other cloud services still sign another address per call.
  It opens the file to the end of the following five minutes, so for 5 to 10 minutes
  instead of exactly 5. A client that keeps its downloads by address no longer loads every
  file again per call (#405).
- The default overview of an organisation opens with "Today": the viewer's open tickets
  that are overdue, due today, due this week or of high priority, each once, their
  unread mentions, their meetings of the last two weeks that still hold open ticket
  suggestions, and their open to-dos (ticked right there), in one list whose groups show
  only when they hold something. A ticket
  that waits on another stands at the end of its group. While the list is short, other
  open tickets of the organisation fill it. "My open tickets" and "Mentions" leave the
  default; both stay in the editor, and a layout someone saved keeps them. Organisation
  figures are no longer part of it. The editor offers how many entries a group of "Today"
  shows (#345), (#371), (#382), (#384), (#434).
- A new account created from an invitation needs a first and a last name (#344).
- On the page `/people`, the other organisations of a person open in the same line, and an
  organisation chip shows a building before its name instead of a colour square (#364),
  (#366), (#369).
- The overview of an organisation opens with one sentence under its head: the greeting
  (now by the viewer's own time zone), then how many of their tickets are overdue (in
  red), how much is unread for them and their hours this week, each only when it is above
  zero; with none of them, "Nothing is pressing." and the number of their open tickets.
  It stands above every layout, also a saved one. The widgets of the overview now end at
  1230 px instead of running across a wide screen (#386).
- Where the assistant can answer (the person may use it, and chat has an AI route), the
  overview offers three questions under that sentence ("What happened since yesterday?",
  "What should I start with today?", "Summarise my week."), and so does the empty
  assistant lane. A click opens the lane and asks the question in a new conversation;
  a draft already in the lane's field is kept and nothing is sent (#387), (#404).
- The project table of the overview shows per project its open tickets, its overdue
  tickets (in red), the hours not invoiced yet (one column for both kinds, with time
  access only) and the last activity. Each number of a project opens the list of exactly
  those tickets or hours. The last activity is marked when a project has open tickets and
  none of them moved for 10 days. The project with the most overdue tickets comes first.
  The unread column is gone; "with entries" now also keeps a project with open tickets
  (#389), (#404).
- The default overview shows "Time and billing" beside "Today" (with time access only),
  in place of "My week" and "Billing". It holds the person's hours this week with the
  average of the four full weeks before and, for somebody who books on most weekdays, one
  bar per weekday (a weekday before today without an entry is drawn as an outline). Below
  them the organisation's hours not invoiced yet that the person may see, and the part of
  them older than 30 days. Each number opens the time list with exactly those hours.
  "My week", the week chart and "Billing" stay in the editor's picker, and a stored layout
  keeps them (#394).
- The default overview of an organisation has three rows: "Today" and "Time and billing",
  the project table and "Follow up", "Recently edited" and "Since your last visit". The
  three new lists are in the editor's picker as well. The key figures and the event feed
  leave the default; both stay in the picker, and a stored layout keeps them.
  - "Follow up" lists the open tickets a person follows (a ticket they create they follow
    by default) that are assigned to somebody else and were not touched for 5 days, the one
    silent longest first, with who has it and for how many days. A ticket the person muted
    or no longer follows is left out. Shown with access to tickets only.
  - "Since your last visit" says per project what others did since the person's last look
    at the overview before a break of 8 hours or more, 14 days back at most: new and
    finished tickets, comments, notes, documents and meetings, each only where the person
    may read that area, a private comment only for those who may read it. The moment it
    counts from stands in its head and stays the same through a working day. A row opens
    the activities of its project.
  - "Recently edited" lists the tickets, notes, documents and meetings the person last
    worked on themselves, each once, the newest first.

  The editor offers the length of each of the three lists (#406), (#411).
- An overview of an organisation that stays open draws its widgets again when the person
  comes back to it: when the tab is looked at again or the page is shown again from the
  history (and once the browser is back online, when that return found no network), and only
  when the widgets were drawn 5 minutes ago or more. Nothing is asked by the clock or while
  the editor is open, and the head of the page stays as it is. The person came back, so
  "Since your last visit" counts it as a visit, as a reload does (#434).
- Active Storage thumbnails and inline previews show a placeholder when the source image
  exceeds 64 megapixels or 256 MB of decoded pixels, or its header cannot be read.
  Rich-text image captions and filenames link to the original download. Document-version
  previews that display the original file directly continue to do so.
  The server logs `[MediaLimits] image not decoded` with the reason and blob ID once per
  measured refusal and on each request for an unreadable image (#358), (#359).
- A webhook delivery of GitHub or GitLab that arrives twice (the same delivery id) is
  processed once (#353).
- The address field of an AI credential document refuses a value with a space or a line
  break in it (#350).
- The rules of a ticket field are checked when the field is saved. Stored rules are read as
  before, so every field behaves as it did until it is saved again; a checkbox field is never
  required, because an unticked box sends nothing (#307).
- A person invited to a conversation joins the organisation as a guest: a role without
  rights that takes no seat, named "Gast" / "Guest", and the conversation names their arrival.
  The form that sends such an invitation is described above (#374), (#397).
- The pages before sign-in stand on the turquoise ground of the website (#408).
- Three addresses of an organisation's inbox are gone. No page, no script and no client
  asked them, each was reached only by typing it: the statistics page
  (`/org/:id/inbox/stats`), the JSON answer that marked a group of rows read
  (`/org/:id/inbox/:id/mark_group_read`) and the lines of a popover no page opens
  (`/org/:id/inbox/:id/activities`). Each answers 404 now. The token API and MCP never
  had them (#446).
- The connection test of an AI access sends one fixed sentence to the configured model, where
  it only listed the provider's models before and stayed green while every chat was refused.
  A refusal is named: a rejected key, a reached limit, or the provider's own words; an
  endpoint an organisation typed gets a fixed text. While an AI package is chosen, "Save and
  check" of an own access says that the access was saved and not checked (#428).

### Fixed

- Every chat through Anthropic failed: the provider refuses a request that carries a sampling
  setting such as `temperature`. None is sent any more (#428).
- An OpenAI or OpenAI-compatible access said "an unexpected error" for every request the
  provider refused with another status than 400, 401 or 429: a chat on a model the key does
  not reach (404), a used-up balance (402), a region or project the key may not use (403).
  Such an answer now reads as refused, as an Anthropic access already said it: the chat
  names the access to check, and the connection test quotes the provider's status and its
  own sentence. "Ask the AI" quotes them where the access is the organisation's own, and
  the log has them. For an endpoint an organisation typed itself, "Ask the AI" and the log
  give the status alone, and the connection test keeps its fixed text. A 404 and a 422 of a
  Vertex access read as refused too, where they read as a failed call before (#444).
- The tooltip of a failed indexing at a note or a meeting says that the AI provider did not
  fulfil the request, with the HTTP status, where the provider answered with an error. It
  quoted the error of the HTTP client before, with the address of the provider. The
  provider's own sentence is in the log (#444).
- The status of a repository index, the history of its runs and the mail about a failed
  index say the same sentence where the AI provider failed. They quoted the error before,
  for a Vertex access with Google's own answer. Where the failure came without an answer
  of the provider (a rejected service account, at a note or a meeting also a credential
  that is not set up), these places say that the request to the AI failed and that the
  server's log says why. The status of a repository index names three states of the
  organisation itself, where it showed the name of an error class before: a used-up AI
  quota in the words of the chat, an AI access that is not set up with whom to ask, and
  AI that was switched off while the index ran with the text an index gets when AI is off
  at its start, so the index runs again once the AI is switched on. The history of the
  runs shows such a sentence whole; it cuts a technical text after 120 characters, as it
  cut every text before (#444).
- An Anthropic access said "an unexpected error" for the answers 402, 408, 409 and 413 of
  the provider, and the status of a repository index quoted Anthropic's answer for them.
  A 402 and a 413 read as refused now, a 408 and a 409 as a failed call that can be tried
  again, and the index says the sentence above (#444).
- A notification setting that was saved twice in the same moment (two tabs, a second click)
  left two rows for one event and channel. The settings page could then show another answer
  than the one a notification was delivered by, and a later save of that setting was refused
  ("already exists") or changed nothing and said "saved". Every reader goes by the row
  written last now, the admin's view of a person and the page behind the unsubscribe link of
  a mail included, and a save keeps that row and removes the other. The button of that page
  does so too; it ended in an error while two rows stood (#443).
- The comment line of a ticket opened the editor without the cursor in it, so the first words
  went nowhere, and at the foot of a long ticket "Send" stood out of sight. The cursor goes
  into the field, and the field is shown whole. The same holds for "Add description" in the
  form of a project (#447).
- A summary of the assistant over recent activity ("Summarise my week.") links every ticket it
  names. Only five were linked, and a number two projects share could lead to the wrong
  ticket; such a number is not linked now (#423).
- In the ticket form a member without a name stood as an empty line at the end of the
  assignee list and could not be found. People are named there like everywhere else (#341).
- The cards of the overview named a ticket's status by its stored value (`in_progress`)
  instead of its label (#371).
- On the members page, the count of pending invitations jumps to them again (#372).
- Notification mails and the mails about a changed password, a changed e-mail address and an
  unlocked account had English bodies, and the subject of a delivered notification mail was
  English too. Every mail is now written in its recipient's language, subject included (#377).
- Texts typed into the interface showed in German on English pages: the tooltips of a time
  entry and of a comment, the close buttons of the filter form and of the phone filter drawer,
  the notice after removing a member, and others. The members page named every role
  "Mitglied" in English (#374), (#375), (#376).
- The German sentence of a notification about a ticket (`message` in
  `GET /api/v1/notifications` and in the MCP tool `list_notifications`) fell back to the
  general sentence for a public comment, an assignment, a change of status and a change of
  priority: it now names the comment's excerpt, the ticket and the new status the event
  stored. The English sentences name the ticket alone and did not fall back (#415).
- While the assistant worked on an answer, the asker saw the notice that the answer relies
  on content they may not read, until the first words arrived (#399).
- In the Pop theme the selection box of a ticket row stood as dark as the box in the head of
  the list and turned lighter under the pointer. It is quiet at rest again (#403).
- The overview (the open tickets, "my open tickets") and the cockpit above the
  organisations decide whether a ticket is open by the statuses of its own project. They
  pooled the statuses of every project: a status that means done in one project hid the
  tickets in the same status of another project, where it means in progress (#382).
- On a phone or a tablet a tapped row kept its hover tint and read as selected, and the
  edit and delete buttons of a time booking showed only after a tap on their row. Hover
  styles now apply only where a mouse can hover, and those buttons show on a touch screen
  from the start (#380).
- On the page `/people`, a row and the card of the same person could name different
  organisations first, for instance when one organisation held a detail twice, once with a
  label and once without. Both now count the values the card shows, each field by one rule
  over all sources of the person: beside a phone number `01 234` and `012 34` are one value,
  beside an email two spellings that differ only in case are one. So the organisation named
  first can change. The last contact of a person, and the organisation named first when two
  hold as many values, now follow the time of the contact, not only its day.
- On the card of a person on the page `/people`, a detail labelled with the name of its kind
  in another language (`Telefon` for an English reader, `Phone` for a German one) stood apart
  from the same detail without a label. The name of a kind in any language now joins that
  kind, so the card and the organisation named first are the same in every language.
- A search term (`q`) stood in full in the request log. It is now filtered there like a
  password, in every part of the application, also in the line of a redirect (#361).
- A notification archived at the moment it was marked read could come back as read. Marking
  read, marking unread and archiving through the API, the MCP tool `mark_notification_read`
  and marking one notification read in the web inbox now decide on the row as it is under a
  row lock.
- Archiving an archived notification through the API again changed its archive time. It now
  leaves the notification as it is.

### Maintenance

- Notification views and components that nothing rendered are removed, with their texts
  (#378). Test tooling updated (#390). GitHub Actions and gems updated (#391), (#392).
- commonmarker 3.0.0. It turned the GitHub extensions of Markdown off by default; strikethrough,
  links, task lists and line breaks are named again, so Markdown renders as before (#393),
  (#410).
- Refactorings without a change for the reader, tests and the notes for contributors (#422),
  (#426), (#433), (#439), (#441), (#442), (#445).

### Security

- The token surfaces (REST `/api/v1` and MCP) open a project only for its owner's access to
  it. Three ticket doors of REST asked a wider rule, the fields and status keys of a
  project's tickets went to anybody who could open the project for another area, and sending
  a meeting to a named project told which ids are projects and which are archived. No ticket,
  comment, document or meeting content was readable (#324). An MCP client is told which
  answers hold text other people wrote, and which tools write (#325).
- A member deactivated in an organisation is treated like a stranger there wherever an
  organisation is chosen (address, session, the start after sign-in) (#353).
- rack 3.2.9 and websocket-driver 0.9.2, for GHSA-58mf-c3jj-277p (CPU use in the multipart
  parser) and CVE-2026-140015 (memory use after a WebSocket close) (#327).
- Stricter reading of the sign-in forms: the admin login takes only its own form (another
  content type is answered 415), the throttles read the same parameters the controllers
  read, and a parameter of the wrong shape counts as not sent at the sign-in, password and
  invitation pages (#303), (#304), (#306). `/api/mcp` refuses a JSON-RPC batch by the value
  it would run (#305).
- When a membership ends (the member is removed, the account erased), the person's
  participations in the conversations of that organisation end with it, and each
  conversation says that they no longer take part. Before, a person removed and invited back
  later read their old conversations again, with their history (#414).

### Upgrade notes

- Seventeen migrations: the wider e-mail log, role and language of an invitation, the table
  `webhook_deliveries`, the kept translations of messages, the conversations of an invitation
  with the guest role, the seats of the mobile app and their organisation, the read marks of
  people who left a conversation, the period of an invitation per conversation, what the mail
  about new messages has carried, two indexes for it (built concurrently), the proposed
  successors of a conversation, the table `push_subscriptions`, and a switch of conversations
  per organisation that one migration adds and the last one removes again. They run by
  themselves when the container starts (#374), (#388), (#395), (#396), (#397), (#409), (#420),
  (#421), (#440).
- Conversations are on in every organisation after the update, and nothing switches them off.
  Members find "Nachrichten" / "Messages" in the sidebar. A member whose role takes a seat can
  invite an address into a conversation as a guest (a new membership with the guest role, which
  takes no seat), and a draft or a message can be translated by the organisation's AI where AI
  is set up. `LALABASE_CONVERSATIONS`, which 2026.12.0 told you not to set, is no longer read;
  remove it if it stands in your environment (#436).
- The people in a conversation get a mail about new messages, by default only while they are
  not in Lalabase. Each person can turn it off in the notification settings (#395).
- New, optional: `MAILER_NOREPLY_ADDRESS`, the `Reply-To` of the mail about new messages.
  Give an address that reaches nobody. Unset, it is `noreply@` the host of the links in mails
  (#400).
- Three new recurring jobs in `config/recurring.yml`, run by Solid Queue like the others:
  `conversation_mail_sweep` (every ten minutes), `conversation_alone_sweep` (hourly) and
  `push_subscription_purge` (daily). The last one removes the push subscriptions whose token
  ended and those whose address failed for 14 days in a row (#395), (#414), (#416), (#420).
- Push is **on** after the update. What leaves the server: for a new notification that
  pushes, one `POST` without a body to the address a client named, with the headers
  `TTL: 86400`, `Urgency: high` and `Topic:` the id of the notification without its dashes.
  Nothing of the notification's text, its people or its subject goes along. It goes only to
  the hosts of `LALABASE_PUSH_HOSTS`, by default `push.lalabase.com`, and only once a client
  has signed up for push. To send nothing, switch "Push notifications" off in the admin
  settings (`push_delivery_enabled`). To use another push relay, set the new, optional
  `LALABASE_PUSH_HOSTS` to its host (a comma list, `host` or `host:port`); an address on a
  host no longer listed gets nothing. An empty value means the default host, so it does not
  switch push off (#420).
- `push.lalabase.com` is the push relay of the Lalabase project. It passes the push on to
  Apple's push service (APNs). The relay sees the IP address of the server, the device
  address, the time and the id of the notification; Apple sees the device address, the time
  and the id. Neither sees anything of its content.
- Push connects directly to the relay host on port 443, never through an outgoing HTTP proxy.
  On a server whose environment sets `https_proxy`, no push arrives; let the server reach the
  relay host directly, or switch push off.
- Pushes go out one at a time for the whole instance, in the worker threads of the other jobs
  (`config/queue.yml`). A relay that does not answer holds one thread; the other pushes wait.
- The OpenAI client no longer writes the error answers of a provider to standard output
  (`log_errors` in `config/initializers/open_ai.rb`): the whole answer stood there, also
  the characters of a key that a provider quotes when it refuses one. The application's
  log names the provider, the HTTP status and the provider's sentence instead (for a
  refused key and for an endpoint an organisation typed, the status alone) (#444).

## [2026.12.1] - 2026-11-30

<!-- drafted from d7b4800c30907b7036a43d14c45602f7e6cbffd0 -->

### Security

- The form of a new saved filter looks the project named in its address up as an id. It
  handed the value to a database query as the condition itself, so a signed-in member of an
  organisation could put SQL of their own into that query, before the form asked for any
  right, and read what the database holds with it, other organisations included. Every
  release up to 2026.12.0 is affected: update now. A request for
  `/org/.../smart_folders/new` with `project_id[]` in its address in your logs was an
  attempt (#299).

### Upgrade notes

- None.

## [2026.12.0] - 2026-11-30

<!-- drafted from e1d64af2d0cbb08034e051e2c1c1f0ca9e66f7ed -->

### Added

- A Tags section in the management area, for account admins: every tag of the organisation
  with how many tickets, notes, documents and time entries carry it, with search, sorting and
  pages. A tag is renamed, merged into another or deleted from there. Renaming and merging
  rewrite the saved filters on that tag in the same step; a rename used to leave them empty.
  On a phone it is under More → Management (#272).
- Error pages. A wrong address, an expired form, a server error and a browser that is too old
  get a page with the code, one sentence in German and English and a link home. `public/` was
  never shipped, so an instance answered all of them with an empty page. An error answered to
  a request for a part of a page replaces the whole page (#280), (#286).
- `ROADMAP.md` names what is in progress and what comes next, linked from the README (#253).

### Changed

- Customer descriptions of time sessions are written by `gpt-6-luna` instead of
  `gpt-5-nano`, which OpenAI shuts down on 11 December 2026. Nothing to change on an
  instance: the model is fixed in the code, not chosen in the admin area (#282), (#291).
- Every inbox and every list of notifications orders a row by its latest event, no longer by
  the moment the row was created. The row shows that time, and the period filter and the
  headings Today, Yesterday, This week and Older count it there. The token inbox (REST, MCP)
  already did. A notification that reaches its row late, because a job was delayed or
  retried, stands at the moment it arrived: it no longer hides between older rows, and a
  client that polls the token inbox with `since` no longer misses it (#273), (#278).
- A saved set of filter conditions is called a filter everywhere ("Filter", "Gespeicherte
  Filter"). It went by five names, among them view, folder and smart folder (#271).
- Only account admins rename and delete tags; the person who created a tag could do so
  before. A tag still comes into being by tagging something. The four old tag pages, which
  nothing linked to, are gone (#272).
- On a phone a page is named once, in the fixed head at the top. The page's own head below it
  keeps its buttons and drops the title it repeated. The start page is "Overview"
  ("Übersicht") everywhere. The settings, ticket exceptions and statistics of the inbox and the
  full-page forms of a saved filter take the head of their section, with a crumb line back
  (#269), (#270).
- The pages before sign-in set their headings in Geist, shipped with the application under
  `public/fonts/lalabase/` (SIL Open Font License). On a phone, sign-in and sign-up show only
  the form. On the other pages a panel that states a fact, such as how long a reset link is
  valid, stays below the form (#255), (#256).

### Fixed

- "Create ticket" in the empty list of a project without tickets opens the ticket form. It did
  nothing in every release up to 2026.11.1 (#259), (#260).
- A double click on the "+" that opens the ticket form opens it, and a double click on a link to
  a ticket, note, document or time page opens that page. Both did nothing (#262), (#265).
- On a phone the pencil of a booking in the time list opens its edit form instead of "Content
  missing" (#263), (#267).
- Two job runs that notify about the same record at the same moment fold their notifications
  into one row again instead of writing two. Two such runs that waited for each other no longer
  fail and retry a minute later. An earlier event that reaches a row late no longer moves the
  row's time back (#274), (#281).
- The "Usage (30d)" tile of an AI credential in the admin area shows the usage. It showed 0 for
  every credential (#254).

### Security

- `/api/view_states` checks the CSRF token for JSON requests as well. It skipped the check for
  them, so a page on another host under the same domain could write into the saved list
  settings of a signed-in person (#249).
- Puma 8.1.2, for two advisories against 8.1.1. GHSA-rhww-p99c-hgj9 concerns the JRuby parser
  and does not reach Lalabase; GHSA-4v6q-hvv7-49h9 concerns only an instance where Puma itself
  terminates TLS (#264).

### Upgrade notes

- A migration adds the column `notifications.happened_at`, and a second one builds an index
  on it concurrently. Restart the job workers right after migrating, all of them at once:
  stop every worker of the old release before a worker of this release starts. Until it
  restarts, an old worker fails its notification fanouts and retries them later; one that
  runs beside a new worker can leave a notification showing the time of an earlier event.
  With Docker, `docker compose up -d` does this by itself (#278).
- OpenAI shuts down `gpt-5`, `gpt-5-mini`, `gpt-5-nano`, `gpt-5-pro`, `o3` and `o3-pro` on
  11 December 2026. If an OpenAI credential in the admin area, or an organisation's own AI
  access, names one of them, change the model before that day, after this update: to
  `gpt-6.1-terra` or `gpt-6-luna`. An earlier release cannot use a GPT-6 model at all. Do not
  take `gpt-6.1-sol` yet: it accepts no tools the way Lalabase sends them, so the assistant
  fails on it. On the other two the assistant runs without the model's reasoning (#288), (#289).
- Migrations add the tables of a feature that is not finished yet: conversations between the
  members of an organisation. Nothing reads or writes them while the feature is off, and it
  is off unless `LALABASE_CONVERSATIONS` is set. Do not set it: this release supports no part
  of the feature, and its data may change shape before it does (#276), (#287), (#290), (#292),
  (#293), (#294), (#295), (#296).

## [2026.11.1] - 2026-11-19

<!-- drafted from 499f88148db1fe89ae460f12379df4c2b93e47cc -->

### Added

- A glossary for each organisation: terms in their right spelling and the forms in which
  speech recognition heard them wrong, on a page of its own reached from the meetings pages.
  Two new role rights decide who may see and who may keep it, see the upgrade notes
  (#113), (#114), (#140), (#145).
- A misheard word in a meeting's transcript is corrected in place, only there or everywhere
  in the meeting, and the correction is learnt for the glossary with its speaker and project.
  Without the right to keep the glossary it is a proposal there, which works nowhere until
  someone with the right confirms it (#121). A meeting shows what a recording device replaced from the glossary (#127).
- The glossary takes a pasted list of terms, checked line by line before the import (#128),
  and suggests terms from tickets, public comments, notes and documents that the person who
  starts it may read, with the organisation's AI model and a review list where a person accepts, merges or dismisses each one (#129), (#130).
- Sub-tasks can have sub-tasks, to any depth. The ticket head shows the trail of its parents
  (#97). A sub-task added in the ticket shows in the ticket list beside it at once (#100).
- An organisation chooses an inbox project for meetings. Programs create meetings over
  `POST /api/v1/organisations/:organisation_id/meetings` and the MCP tool `create_meeting`;
  without a project they land in the inbox. API version 1.9.0, MCP 0.16.0 (#105), (#106).
- A program that creates a meeting can send what it replaced from the glossary before
  sending (`meeting[glossary_replacements]`: heard form, term, count, at most 500 rows). A
  list that does not fit is refused as a whole as `invalid_input`. `GET /api/v1/meetings/:id`
  gives the list back. Capability `meetings.glossary_replacements`, API version 1.12.0 (#127).
- The MCP tool `get_meeting` reads one meeting whole: its head with the participants, and the
  summary, notes and transcript in pages (`part`, `offset`). MCP 0.17.0 (#112).
- An inbox above all organisations at `/inbox`: the notifications of every organisation a
  person belongs to in one list, with unread counts per organisation, actions on a row and on
  several rows at once, kept current while open. Tickets, notes, project events and documents
  open in its lane (#166), (#167), (#168), (#169), (#173), (#174), (#175).
- The inbox of an organisation has actions named in words on every row, a search while
  typing, a "Read" view, a period filter and its views as tabs (#135), (#136), (#138), (#139).
- The REST API reads meetings: `GET /api/v1/projects/:project_id/meetings` with search and
  pages, and `GET /api/v1/meetings/:id` with participants, summary, notes and transcript.
  API version 1.10.0 (#111).
- The REST API and the MCP server read the glossary of an organisation:
  `GET /api/v1/organisations/:organisation_id/terms` and the tool `get_glossary` give its
  confirmed terms with the heard forms speech recognition wrote instead, how often and by
  whom, in pages. A token limited to some projects gets every term, but the heard forms of
  its projects only; speakers are named only with the right to the people directory.
  API version 1.11.0, MCP 0.18.0 (#124).
- `TRADEMARKS.md` says what forks and hosts may do with the name and the logo: talk about
  Lalabase, run it and build on it, but not call their own version or service Lalabase or
  make it look official. The AGPL covers the code, not the name (#102).
- Access tokens have a kind. A token made on the token page is `personal`, as every existing
  token is. The new kind `app_session` is the token of a device that signed in through an
  app: it reaches the whole account, may write, and expires 90 days after its last use, at
  the latest a year after it was made. The token page marks such a device and revokes it,
  but does not rename it. `GET /api/v1/me` names `token.kind` and `token.ends_at`, and the
  data export lists the kind. No token changes by this update: nothing hands out a device
  token yet. API version 1.13.0 (#193).
- A client signs a person in with e-mail address and password:
  `POST /api/auth/v1/app_sessions` answers a device token (kind `app_session`) once, and
  `GET /api/auth/v1/methods` tells a client beforehand whether the instance offers this
  sign-in. The password is checked and never stored; the person sees the device on the token
  page and revokes it there. The door tells no more than the web sign-in: an unknown address,
  a wrong password and a locked account read the same, failed attempts count towards the same
  lock, and web and app share the limit of 5 attempts a minute per IP and per address. An
  account keeps at most 10 live devices; one more signs out the device unused longest. The
  door takes JSON of at most 4 KB and is closed in demo mode. `GET /api/v1/me` names the
  capability `app_sessions`. API version 1.14.0 (#194).
- A client signs out: `DELETE /api/v1/app_session` revokes the token the request came with,
  a device token or a personal one, and no other. A read-only token gets 403 and stays
  alive; a second call with the same token gets 401, and a retry with the same
  `Idempotency-Key` reads the first answer again. The sign-out is noted in the activity
  of the account. Revoking no longer fails for a token whose only organisation is gone, on
  the token page and for a sign-out. `GET /api/v1/me` names the capability
  `app_session.revoke`. API version 1.15.0 (#195).
- A list of the people of all organisations at `/people`, beside the inbox above the
  organisations: one search over every organisation a person may see the people of, an
  organisation to narrow to, and one row for a member with the same account in two
  organisations. A click opens the card of the person in a lane, in two modes: "Contact"
  shows every value once, "Sources" names the organisation at a value they do not share.
  Rows of different organisations can be merged into one person, for the reader only, and
  taken apart again. The sidebar's inbox and people rows lead there with a globe for people
  in two or more organisations (#187), (#192), (#196), (#197), (#206), (#236), (#238).
- A contact without an account can be taken over into another organisation of the reader,
  with the fields the reader ticks; the note stays behind (#184).
- A link whose text is the address of a ticket, meeting, person, note or document of the
  same organisation shows as a chip with its title, in comments, descriptions and notes,
  for readers who may see the object. The stored text keeps the plain link (#189).
- Organisations can be shown on a subdomain of their own (`client.example.com`), set by the
  instance admin. Off unless `LALABASE_TENANT_DOMAIN` is set, see the upgrade notes. The
  host never grants access: a person signs in on the main host only and is handed over to
  the organisation's host with a single-use token. Signing out ends the session on every
  host (#188), (#190).

### Changed

- The inbox has the list-and-lane design of the other list pages (#132), (#133).
- A click on a ticket description no longer opens its editor and the text no longer reacts to
  hover; edit it with the pencil (#104).
- The inbox of an organisation opens on "All" (unread and read) instead of "Unread" (#136).
- A saved ticket keeps its parent. `PATCH /api/v1/tickets/:id` used to drop `parent_id` and
  answer 200; another parent or an empty value is now a 422 `validation_failed`, the current
  parent is no change. A web `PATCH` with `ticket[parent_id]` is refused as well. A script
  that brings over a tree creates the parents before the children (#97).
- The list pages share one look: the bar of the ticket list with views as tabs and the search
  on the right on the inbox, people and glossary, one view switch in the page head, one column
  head, the main action outermost in every head (#137), (#139), (#141), (#142), (#143),
  (#145), (#146), (#165).
- The management area has its own navigation in the sidebar, a section head with a crumb on
  each page, and the AI section a tab row (#147), (#148), (#149), (#150), (#151), (#153),
  (#154), (#156), (#160).
- The level above the organisations and the account pages have sidebars of their own, and
  the header with the organisation switcher shows on every level. For people in several
  organisations the logo leads to the organisation select page (#155), (#163), (#177),
  (#178), (#179).
- The account page has three tabs: personal data, password, delete account. The picture
  and the shown email moved to the profile. The preferences are one page with an outline
  that saves every change at once (#152), (#158), (#159), (#161), (#162).
- The sign-in, sign-up and password pages have the design of the public website (#122).
- The news entry is out of the account menus while no news are written (#157).
- The organisation a session returns to follows the pages a person opens, not every request
  in the background (#172).
- Hard shadows are kept to the main action and the clickable card (#131).
- The demo world (`LALABASE_DEMO=1`) holds two contacts, a glossary, a chain of sub-tasks, a
  meeting linked to its ticket and a second organisation, the client's, where the published
  login is a member and has two tickets. The demo login now lands in two organisations (#185).
- Synced documentation pages show their images from your instance. The sync copies them
  out of the repository, and they are served behind the right to read the documentation,
  so a reader no longer contacts the repository host and images from private repositories
  show. An image that cannot be served shows as its alt text, one with a full address
  becomes a link. SVG is not shown yet. Limits: 5 MB per image, 200 images per set (#107).
- The assistant's time report over a whole organisation reads the rights once and sums in
  one query, instead of three queries and a sum for every project (#120).
- The REST API refuses a `page` or `per_page` it cannot read with the same wording on every
  list that refuses one (people, knowledge, meetings and the glossary), in the language of
  the token's owner and naming the refused value. Before, people, knowledge and meetings
  answered in English only, in two different wordings. Status codes and error codes stay as
  they were (#125).
- The project and member activity pages, the list of saved views and the results of a saved
  view show as many rows as "Items per page" in the preferences says (20 unless changed), like
  the other lists. They showed 25 whatever it said. On the results of a saved view `?items=`
  comes before `?per_page=`, and a page holds at most 100 results. The list length a person
  saves is at most 200 (#221).
- The `pagination` object in the JSON answers of the saved views (`/smart_folders.json`,
  `/smart_folders/:id.json`) keeps `count`, `page`, `limit`, `offset`, `last`, `from`, `to`,
  `in`, `prev` and `next` and adds `pages`. It no longer carries `vars`, `outset` and
  `overflow`, and on the results its numbers follow the page size really used (#221).
- The assistant's writing zone is calmer: the AI notice sits in the panel head, style and
  length moved to the panel's settings, and the topic row shows one summary chip whose list
  floats above the transcript (#242), (#244).
- Every list row has one inset: its surface ends at the list's lines and its content stands
  12 px inside. The sidebar head and the dashboards' heads lost their frames and the `//`
  marker (#237), (#239), (#240), (#241), (#245).
- The in-app news page is gone. News about Lalabase are published on the website (#186).

### Fixed

- The meeting and note edit forms ask before they delete (#170).
- A delete link that asks first deletes again after "OK". In some browsers (Chrome on
  Linux) the question came, and nothing happened after it (#191).
- Cancelling or deleting in the note editor of the inbox keeps the editor's frame (#176).
- A note mention in a rich text draws its chip again (#182).
- A file opened without a login leads to the login page (#103).
- A project event reaches everyone who may read it, and a run that created notifications and
  failed halfway is rolled back and retried in full instead of leaving people out (#99).
- Expired cache entries are swept every hour, and the file cache has its own directory (#115).
- A person in two or more organisations who opens the bare domain, leaves the account area
  without a way back, or is refused an action in the demo lands in the organisation they
  joined first. It used to be whichever had the smaller random id (#185).
- Input that answered a 500 on `/api/v1` and MCP is answered now. The ticket list takes the
  search together with a tag filter, and ignores a date bound with a year PostgreSQL cannot
  store, like any other unusable one. A page no list has, or a page sent as a list, is a 400
  on the ticket list and both time session lists, and invalid input in `list_tickets`. A
  `time_session` that is no object is a 400 (#118).
- The provisioning endpoint answers a body that is no JSON in its error envelope (#118).
- A list asked for a page number it cannot show (zero, text, a list, a number beyond any
  page) answers a page instead of a 500, and a page behind the end links back to the last
  one. The "entries per page" select works on the activity pages, the saved views and their
  results, the member activities and the admin mail log have a readable pagination bar, and
  the tag list opens again (#221).
- Back on the people list above the organisations loads the page again instead of a stale
  copy, and a long word wraps in its function column (#192).

### Security

- Ruby 4.0.10. The Docker image and `.ruby-version` move from 4.0.7, which is affected by
  the Regexp and String vulnerabilities of the ruby-lang.org advisory of 2026-11-18: heap
  buffer overflows, a double free and out-of-bounds reads in Regexp and in String case
  conversion, several with remote code execution stated as possible. Update soon (#243).
- The search of the ticket list in `/api/v1` and in the MCP tool `list_tickets` (`q`) no
  longer matches the text of comments. It matched every comment, private ones the reader may
  not read included, so a hit told the searcher what a private comment said. It now searches
  title and description, as `list_tickets` describes it. The search on the web pages was not
  affected (#117).
- `/api/mcp` refuses a JSON-RPC batch (an array of calls) before any call in it runs. Each
  call was carried out, and the per-token rate limit counted the request once (#118).
- `create_ticket` and `create_meeting` over MCP answer an unexpected failure with a fixed
  text instead of the exception message, as the other write tools do. `search_code_symbols`
  no longer passes on the message of a credential or embedding error, which named internal
  ids (#118).
- The code tools of the assistant (`search_code_symbols`, `get_symbol_details`) neutralise
  code fences in the name and path of a symbol, which come from the repository (#118).
- `PATCH /api/v1/tickets/:id` writes and answers under a lock on the ticket in the project
  it was authorized in. A ticket moved to another project in between used to be written
  there, where the caller may not write, and its answer could show data of that project.
  It is a 404 now, as if never found. A concurrent change to another attribute is no
  longer written back with its old value (#119).
- Password reset, confirmation resend, unlock and sign-in no longer tell whether an
  address has an account (Devise's paranoid mode). The three forms said "not found" for an
  unknown address, and sign-in said an account was locked even after a wrong password. A
  locked person now reads "Invalid email or password" like everybody else and learns of the
  lock from the unlock mail; the warning before the last attempt is gone for the same
  reason. The sign-up form still says when an address is taken (#180).
- The unlock form has a rate limit of its own, 3 requests per minute and IP address, like the
  password reset and the confirmation resend. It mails an arbitrary address on request (#180).
- The sign-up closes for a day to a client address that was told five times in a day that an
  email address already has an account (429, at the form and at the provisioning endpoint,
  there per visitor). The form still gives that answer, because a new account is signed in at
  once and a taken address cannot be; with a password too short on purpose it gave it 20
  times an hour without writing anything. An instance that wants the answer gone closes
  registration: then no address is looked at (#181).
- Updated dependencies: rack 3.2.8 (#98), addressable 2.9.2 (#109), Rails 8.1.4.1 with
  nokogiri 1.19.7, loofah 2.25.3 and rails-html-sanitizer 1.7.2 (#116), together closing more
  than 40 published advisories.
- View output that was marked as safe HTML by hand now goes through Rails' own escaping or
  through `sanitize`: translations with markup, the rendered changelog entries, the style
  guide and the preview of the email log. No known hole is closed by it; it is a second line
  behind the inputs (#171).
- A `mailto:` link built from a stored address percent-encodes what would change the
  address. A valid email with `?bcc=` in its local part added a recipient in the reader's
  mail program (people card, members, the import page, the admin's account page)
  (#206), (#233).
- Updated dependencies, among them redis 6, image_processing 2 (with
  ruby-vips now named in the Gemfile), anthropic 2 and ruby-openai 8. The npm package
  `copyfiles` and its 43 dependencies are gone (`npm audit`: 0) (#198), (#201), (#204),
  (#212), (#217), (#218), (#229), (#232).

### Upgrade notes

- Run `bin/rails documentation:resync_all` once after updating (with Docker:
  `docker compose exec web bin/rails documentation:resync_all`). Until then a page keeps
  its old image addresses, unless its repository receives a new commit (#107).
- No existing role gets the new rights `view_glossary` and `manage_glossary`. Account admins
  need neither; for everyone else, grant them in the roles of the organisation. Glossary
  suggestions need an AI model configured for the organisation.
- The Rails cache moves to `tmp/cache/store`, and an hourly job deletes its expired entries
  (#115). With Docker, `compose.yml` has a new volume `cache`, mounted in `web` and `worker`:
  if you changed your `compose.yml`, compare it with this one first. Without the shared
  volume the worker never sweeps what the web container wrote. The cache starts empty once,
  so rate limit counters start from zero.
- Without Docker, the old cache entries stay in `tmp/cache/` in directories named by three
  hex digits and are read by nobody. Remove them once, in your shared `tmp/cache`:
  The directory is the `tmp/cache` your app server uses (with Capistrano `shared/tmp/cache`,
  which `current/tmp/cache` links to; `-H` follows that link):
  `find -H tmp/cache -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9A-F]{3}' -exec rm -rf {} +`
  (GNU `find`; with BSD `find` on macOS write `find -E -H tmp/cache ... -regex '.*/[0-9A-F]{3}'`
  without `-regextype`).
- If you build the image yourself (`compose.build.yml`), rebuild it: the Dockerfile changed
  and creates the new cache directory (#115).
- API clients: `PATCH /api/v1/tickets/:id` with another or an empty `parent_id` now answers
  422 `validation_failed` instead of 200 and an unchanged parent (#97).
- Do not run production with `RAILS_LOG_LEVEL=debug`. The new sign-in for clients
  (`/api/auth/v1`) receives a password in its body; a body Rails cannot read as JSON is
  written to the log at that level, and it may hold the password. At the default level
  no body and no parameter of that sign-in reaches the log. Serve the instance over TLS
  only: the password travels in the request.
- Everybody is signed out once by this update: the session cookie has a new name, and a
  session without the new session version ends. A remember-me cookie signs a person in
  again without the password (#190).
- Without Docker: install Ruby 4.0.10 before updating, and with it the Bundler version named
  under `BUNDLED WITH` in `Gemfile.lock` (`gem install bundler -v 2.6.6`). A newer Bundler
  rewrites the lock's platforms (#243).
- Organisation subdomains stay off until you set `LALABASE_TENANT_DOMAIN` to the instance's
  own host (`example.com`, organisations one label below). They need a wildcard DNS entry
  and certificate, and a proxy that passes the requested host on (`X-Forwarded-Host`).
  Unset, nothing changes (#188), (#190).
- No new required environment variables. `LALABASE_TENANT_DOMAIN` is new and optional.

## [2026.11.0] - 2026-10-31

<!-- drafted from d31c38282b6a52e09e33ebbe4195546d11421234 -->

### Added

- A Docker image for each release, `ghcr.io/lalabase/lalabase:<version>`, for linux/amd64
  and linux/arm64. It boots and passes the install check before it is pushed, and carries a
  signed record of where it was built (`gh attestation verify oci://ghcr.io/lalabase/lalabase:<version> --owner lalabase`).
  `compose.yml` of a release pulls the image of that release instead of building it, and
  `compose.build.yml` still builds the image from the checkout (#48).
- A people directory for each organisation: members appear on their own, contacts without a
  login are added by hand, with a salutation and up to ten labelled details (a second phone, a
  website, an address). A person shows their last contact and their meetings, and a meeting
  participant can point to a person. Two new role rights decide who may see and who may keep the
  list, see the upgrade notes (#50), (#51), (#54), (#59), (#61), (#64), (#65), (#70), (#74).
- The assistant looks people up in the directory, and the directory can be read over MCP and
  `/api/v1`, by the same rights (#73), (#77).
- A member chooses which email the others see: the login address (the default, as before), a
  separate contact address, or none, under **Profile** (#82), (#88).
- A meeting can move to another project, with its booked time, under the new role right
  `move_meetings` (#45).
- A meeting linked to a ticket opens beside the ticket in a read-only panel that fits the
  width of the page, and the assistant is offered both (#40), (#42), (#43).
- Search hits show their date, and their labels are translated (#66).
- MCP server 0.15 with 19 tools, five more than 2026.10.1. `list_organisations` and
  `list_projects`: an agent now finds the ids the other tools ask for itself, instead of taking
  them from the address bar. `summarize_time_sessions`, and `find_people` and `get_person` for
  the directory. `get_ticket` lists the files of a comment (#71), (#77), (#89), (#90), (#93), (#94), (#95).
- `/api/v1` is now fit for programs (API 1.8.0, the Lalabase CLI uses it): an error `code` next
  to `error`, an `Idempotency-Key` on every write, `api_version` and `capabilities` in
  `GET /api/v1/me`, the ticket view with pages and by number, time booking, plain text comments,
  a project's knowledge, `POST /api/v1/tickets/:id/changes`, and the files of a comment
  (#72), (#76), (#78), (#81), (#83), (#85), (#87), (#89).

### Changed

- The page with name, login address and password is now called **Account**, and the page with
  the picture, the shown email and the name spelling **Profile** (#86).

### Fixed

- AI answers no longer run short because the model spent its output limit on thinking
  (Gemini 2.5 and OpenAI reasoning models). An answer cut off at the limit is an error for
  meeting summaries and analyses, not a result (#49).
- Building the image yourself no longer fails on the first `up --build` with Docker 29:
  only the web service builds, and the worker runs the image it built (#48).
- An MCP write with an `idempotency_key` that cannot be stored is refused before it writes.
  It used to write, fail, and write again on every retry (#84).
- `bundle install` works on Ubuntu 26.04, for installs without Docker (#41).

### Security

- The rate limit of `/api/v1` and `/api/mcp` no longer writes access tokens in plain text
  into the cache. It counts per digest of the token. With the default file cache, tokens
  that were in use stood in file names under `tmp/cache` (#92).
- An email a member keeps from the others is held back everywhere: pages, search, the
  assistant, MCP and `/api/v1`. Activities no longer store login addresses, and the addresses
  they stored, with their copies in notifications and outbox events, are removed when you
  update (#82).
- The meetings shown on a ticket are checked against the project each meeting is in. After a
  ticket moved to another project, its page could show titles and dates of meetings the reader
  had no rights to (#39).
- An unexpected failure while booking time or commenting over `/api/v1` no longer returns the
  text of the exception (#78), (#81).
- Backups kept in the repository directory stay out of an image you build yourself (#60).
- Updated dependencies: crass 1.0.8 for GHSA-pq4g-8rxf-4g29 (#46), ViewComponent 4.14.0 for
  GHSA-8qw7-6phv-7q6p (#47), mcp 1.8.2 for GHSA-4m5j-jjfc-97gx (#52).

### Maintenance

- Tests and CI, with no effect on a running instance (#53), (#67), (#68), (#69), (#75), (#79), (#80).
- Repository documentation: invited contributions may also be licensed under Apache-2.0, the
  README names the terminal client, and `ops/backup` says it describes our servers, not a
  self-hosting guide (#44), (#62), (#63), (#91).

### Upgrade notes

- Take a backup first. Six migrations run when the container starts, and a data backfill
  (`activities:drop_stored_emails`) removes stored login addresses for good. Both run by
  themselves; without Docker, run `bin/rails db:migrate lalabase:data_backfills` as usual. The
  backfill reads the activities, notifications and outbox events at each start.
- `compose.yml` no longer builds the image: it pulls `ghcr.io/lalabase/lalabase` in the
  version of the release you checked out. Update with `git fetch --tags && git checkout 2026.11.0`,
  then `docker compose pull && docker compose up -d`. If you changed your `compose.yml`,
  compare it with this one first.
- To keep building the image on your server, add `COMPOSE_FILE=compose.yml:compose.build.yml`
  to `.env`, and update with `docker compose up -d --build`, now and for later releases.
  In this setup `docker compose pull` stops with an error, and `docker compose up -d`
  without `--build` goes on running the old image and says nothing.
- Leave `LALABASE_VERSION` out of `.env`. Set, it pins the image, and a release checked out
  later keeps running the pinned version.
- Unless you keep building the image, the image `lalabase:local` that earlier releases built
  is no longer used: `docker image rm lalabase:local` removes it.
- Access tokens in `tmp/cache` (#92). With Docker the directory lives in the container and
  goes when the update replaces it, unless you mounted a volume there. Otherwise empty its
  contents once after updating. If that directory is part of a backup, or someone you do not
  trust could read it, replace your access tokens.
- No existing role gets the new rights `view_people`, `manage_people` and `move_meetings`.
  Account admins need none of them; for everyone else, grant them in the roles of the
  organisation.
- The members page now shows only the email a member chose, to organisation admins as well.
  The login address stays visible in the instance admin area. For API and MCP clients, the
  `email` of a member can be the contact address or `null`.
- API clients: an unexpected failure of `POST /api/v1/tickets/:ticket_id/time_sessions` or
  `POST /api/v1/tickets/:ticket_id/posts` now answers 500 instead of 422. A write on `/api/v1`
  with an `Idempotency-Key` over 255 bytes is refused with 422.
- No new required environment variables. `LALABASE_VERSION` and `COMPOSE_FILE` are optional,
  see above.

## [2026.10.1] - 2026-10-21

<!-- drafted from d03168b613c25580924a59815580a512c0b95666 -->

### Added

- "Alle Meetings" works like the meetings page of a project: the shared filter bar with saved
  views and search, a filter by project, the column picker, and the detail lane on the right
  for opening a meeting or creating a new one with a project select (#5, #7, #8, #11).
- `bin/rails rich_text_embeds:resign_sgids` brings back the images and note mentions of rich
  texts after a new `SECRET_KEY_BASE` (run it with `DRY_RUN=1` first). It needs no old key.
  See "Moving to a new server or cloning a server" in the self-hosting docs (#23, #24, #25).
- A demo mode for a public demo instance, behind `LALABASE_DEMO=1`: a shared, published
  login, an invented example company, a reset every night, limits on uploads and AI requests.
  The nightly reset deletes all data of the instance. Do not set `LALABASE_DEMO` on a normal
  instance; without it nothing changes (#18, #21, #26, #28, #30, #33).

### Changed

- The API list of a ticket's files (`GET /api/v1/tickets/:id/attachments`) loads them in one
  query. The files of comments now come in the order of the comments' ids (#1).

### Fixed

- Images in rich texts are kept when an instance gets a new `SECRET_KEY_BASE`, for example
  after moving to a new server or cloning one. Until now, editing such a text afterwards
  detached its images and deleted the files (#23).
- Escape closes only the topmost menu or dialog. Before, a filter menu or the "+" dialog
  could also close the detail lane behind it, together with an unsaved edit (#9).
- The "+" on a project's meetings page opens the new-meeting form as its own state: the
  previously open meeting is no longer marked, and a reload shows the form again (#16).
- The dates in the knowledge list follow the language of the interface (#10).

### Security

- IDs taken from a request are now always checked against the organisation: the Kanban
  attribute of a view, the user mapping of the codebase user import, the recipient of a
  private comment through the API, and the users in smart folder rules (#3).
- A custom OpenAI-compatible AI endpoint is checked by the addresses its name resolves to,
  on saving and again on every request, and only public addresses are accepted. The
  connection test no longer shows raw network errors (#20, #22).
- Cloning a connected repository writes symbolic links as plain files, so documentation
  sync and code indexing cannot read files outside the repository (#19).
- The client address behind a reverse proxy comes from `X-Forwarded-For` only. A
  `Forwarded` header sent by a client is ignored, so it can no longer change the address
  that the sign-in and other request limits count (#27).

### Upgrade notes

- If the `SECRET_KEY_BASE` of your instance was ever changed (moved to a new server, cloned
  from another one), run `bin/rails rich_text_embeds:resign_sgids` once, first with
  `DRY_RUN=1` (in Docker: `docker compose exec web bin/rails rich_text_embeds:resign_sgids`).
  It reattaches images and note mentions that show as missing.
- Behind a reverse proxy, the client address now comes from `X-Forwarded-For` only. Caddy
  (as in `compose.yml`) and nginx set it. A proxy that sends only a `Forwarded` header makes
  every visitor count as the proxy, so all of them share one request limit: configure it to
  set `X-Forwarded-For`.

## [2026.10.0] - 2026-10-12

<!-- drafted from 4622099a2ca151fbe8fa3995108ca320a2d3cbee -->

### Added

- First public release. Lalabase has been developed since October 2024 (more than 2,300 commits,
  about 970 pull requests) and has run in production for customers since September 2025. The earlier
  history stays private: it holds customer data and details of our servers.

### Upgrade notes

- None.
