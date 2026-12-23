# Map: app/services/lalabase (as of 2026-12-18)

AI/RAG domain (product name “Lalabase”): everything related to LLM calls, embeddings and
codebase understanding.

* `llm/` — **Provider factory & gated seams**: `OpenAI::Client`/`Anthropic::Client` may be instantiated ONLY
  in the allowlisted seams (guard:
  `spec/services/lalabase/llm/direct_client_guard_spec.rb`). Reason: the GDPR opt-in gate
  (`organisation.ai_enabled`) + BYOK routing through `AiCredential` must not be bypassed.
  The factory resolves the account per request. Keep tokens, organisation IDs and
  endpoints out of process defaults. OpenAI and compatible endpoints share one
  client builder. The latter retain their connection checks. Anthropic uses an
  explicit API origin, isolated headers and refuses redirects to another origin.
  `spec/services/lalabase/llm/provider_isolation_spec.rb` captures the HTTP requests
  with competing process settings, including probes and embeddings.
  Before opt-in, `Factory.activation_recipients` resolves chat, utility work, search
  on the serving space, indexing on the configured space and dictation without
  making requests. Show only public labels and hosts. During a switch the search
  and indexing recipients can differ.
  The public demo reset reads `LALABASE_DEMO_AI_PACKAGE_ID`. Set it for both setup
  and the scheduled worker to opt in with a published package. Without a usable
  selection the demo starts with AI, the assistant and embedding backfill off.
* `tools/` — tool classes for Chat/MCP; convention `Klass.execute(args:, context:)`,
  sets (`:assistant`, `:assistant_with_code`, `:mcp`; `Registry::SETS` is the single list of all
  sets) in `tools/registry.rb`, guard `spec/services/lalabase/tools/registry_spec.rb`.
  Three read Lalabase's OWN help (`search_help`, `help_contents`, `get_help_page`,
  parent class `HelpTool`, only `:assistant`): no project, no coverage, language from
  `language_preference`, citation type `help_page` without an area (the answer remains unredacted),
  link `/hilfe/<slug>` through `CitationLink`. Links in the page text become “(help page <slug>)”,
  never `/hilfe` links: a link copied by the model opened inside the chat frame. Empty
  table = “unavailable” error, never “no page”. `help_contents` takes no arguments:
  `GoogleVertexProvider` sends such a tool without `parameters` because Gemini rejects an OBJECT with
  empty `properties` (the spec checks every chat tool). Plan: `doc/product_knowledge_plan.md`.
  Two read the people directory (`find_people`, `get_person`, parent class `PeopleTool`,
  `:assistant` and `:assistant_with_code`, People S3): no project and no coverage like
  the help, but a right of their own. `PersonPolicy.view_allowed?` is asked inside the tool
  BEFORE anything is read, else `refused` (a deactivated member too). They read through
  `People::Lookup` only (over `People::Directory`), never `Person.where`/`find`. The id is the
  format of `Meetings::ParticipantLinkChoice` (`person:<uuid>` for a contact, `member:<uuid>`
  for a member); unknown, foreign and invisible ids give the same `not_found`. Which fields
  reach the provider is decided only in `People::Lookup.row`/`.card` (never `notes`, E2; the
  last contact as date and kind, E3). Both cite type `person` (area `people`, no project, a content
  type): a contact by its row, a member by the account (`member_id`, the page sends it on to
  the row). `find_people` cites its first five rows, or an answer drawn on the list alone
  would carry no area and stay unredacted for others.
  `get_meeting` on `:mcp` is a twin as well (`McpGetMeeting`, R9, MCP 0.17.0), for a program
  behind a token such as Claude Code beside a meeting in the terminal client. Its gate is
  `Meetings::Readable`, the one `GET /api/v1/meetings/:id` asks (moved there from the REST
  controller when this second door came): missing, malformed, beyond the token, foreign or
  unreadable all answer `kind: empty` with one text, word for word. Unlike the assistant's
  read it carries the generated summary and has no search. It gives summary, notes and
  transcript whole, in pages (`Meetings::TextPage`, 40,000 characters, cut at a line break near
  the end): Claude Code cuts a tool answer above about 25,000 tokens without saying so. Without
  `part` each part's first page is a third of a page, so the three stay within one; `part` and
  `offset` read on, `next_offset` is null at the end. Offsets count code points, as Ruby's
  String does; a page may end inside a grapheme cluster, which the next one continues.
  The assistant's `get_meeting` (since 2026-12-07) pages the same way, in the same shape
  (`TextPage.part`), over notes and transcript only (half a page each without `part`), and
  searches with `query` (`Meetings::TextSearch`: words and word starts, `ä`/`ae` and `ß`/`ss`
  alike, the best passages with their offsets). Until then it cut each text at 8,000
  characters and no call reached the rest; what bounds a long read now is the Runner's budget
  per answer. Its arguments are checked before the meeting is looked up. The ticket suggestion
  runs keep the 8,000 cut (`Meetings::AssistantSource`).
  `get_glossary` (K4c, MCP 0.18.0, `:mcp` only, the last tool, no assistant twin) reads an
  organisation's glossary through `Glossary::Lookup`, the reader of
  `GET /api/v1/organisations/:id/terms`. `scope_mode :token`; `Glossary::Lookup.for_token` is its
  gate: an organisation outside the token, a foreign, a missing and a malformed id are all
  `not_found`, as REST's one 404 (not `invalid_input` like the people twins: one reader, one
  reading of the id); a member deactivated in an organisation the token names is `refused`
  (`glossary_forbidden`), REST's 403. Then the tenant, the glossary right (`refused`, the same reason,
  REST's text) and `authorize!`. `project_id` is its own argument (it reorders, it does not narrow),
  so `project_filter?` stays false; an unknown argument is `invalid_input`. The bounds of `page` and
  `per_page` are the reader's, not the schema's (no `minimum`/`maximum`): the SDK would refuse a value
  ahead of the right and in its own English, where REST answers after the right in the owner's language.
  The types stay the schema's: a value of another type (`null` included) the SDK refuses before the
  tool, as it does for every tool; `2.0` passes as an integer, and the reader takes it as 2.
  On `:mcp` the same two names are twins (`McpFindPeople`, `McpGetPerson`, People S3b, MCP
  0.13.0), own classes because their schema requires `organisation_id` (E3). `scope_mode
  :token`; `PeopleTool.with_token_lookup` is their gate: only an organisation whose every
  project the token reaches (`People::Lookup.for_token`, `Reach#every_project?`, E1),
  else `not_found` with `list_notifications`' wording, for a project-limited token, an
  organisation outside the token and a deactivated member alike (the token no longer reaches
  it); then the call runs under that organisation's tenant, asks the people right (`refused`)
  and marks `authorize!(context, Person, :index?)`, which reads the tenant: a twin run without
  it is refused, not served. Same JSON as the assistant (`FindPeople.list`, `GetPerson.read`),
  no citations, never the notes (E2: only the REST card carries them). A person that is not
  there is `kind: empty` (the MCP rule for one record, like `get_ticket`); the assistant keeps
  its `not_found`. The SDK refuses an unknown `kind` before the tool runs (schema enum).
  Scope per tool (`Base.scope_mode`): `:project` (default, dispatcher injects
  `project_id` as required, ToolCall gates the project) or `:token` (inbox workflow:
  no project gate, `Context#reach` = `PersonalAccessToken::Reach`, runs WITHOUT a tenant, only
  in the `:mcp` set, record mode; `list_notifications`, `mark_notification_read`,
  `list_organisations`, `list_projects`, the people twins, `get_meeting` and `get_glossary`,
  which set their organisation's tenant themselves). Inbox
  rows come from `Notifications::InboxQuery` + `Serializer`, shared with the HTTP API.
  Write tools exist only in the `:mcp` set: `create_ticket`, `post_comment`,
  `create_time_session`, `mark_notification_read`, `update_ticket`, `create_meeting`
  (token-scoped, sets the tenant itself; rule in `Meetings::Intake`, the same as
  `POST /api/v1/organisations/:id/meetings`). `create_time_session`
  books through `TimeSessions::Booking`, the same rule as the HTTP API (since 29 October 2026,
  REST R6); only arguments, permissions and texts remain in the tool. `post_comment` writes
  through `Actors::SavePost` like the web form (activity `post_added`, notifications,
  embedding); until 10 October 2026, a bare `Post#save` triggered none of these, likewise in
  `Api::V1::PostsController`. `update_ticket`
  (terminal client S2) changes exactly ONE kind per call (title, status or assignment,
  determined by the key present) and does not build its own write path: status and
  assignment through `Actors::ApplyTicketChanges` like the board and header menu, title through
  `Actors::SaveTicket` without `assignee_ids` (which replaces the list), under a row lock within the
  project (`SaveTicket` searches organisation-wide and builds a NEW
  ticket for a missing ID). Unknown arguments are `invalid_input`. Since REST R3b, the rule, write paths and
  result classification live in `Tickets::Change`, shared with
  `POST /api/v1/tickets/:id/changes`; the tool retains arguments, permissions, texts
  (`REFUSAL_TEXT`, `FAILURE_TEXT`) and response order: keys and
  encoding (`unreadable?`) first, then its own `ticket_id`, then the change
  (`update_ticket_order_spec.rb`). Deliberately flat schema, without `oneOf`:
  the Go client recognizes functions only through the top-level `properties`. `create_ticket`
  and `Tickets::Change` share title validation (`tools/ticket_title.rb`): one line, at most
  255 characters, invisible and control characters rejected, not sanitized.
  `post_comment` (MCP 0.11.0, terminal client S2b) takes optional `format`: `html`
  (default, unchanged ActionText input) or `plain`. `Posts::PlainTextBody` escapes
  literal text, normalizes CR and CRLF, drops blank lines at the edges, turns blank
  lines into paragraphs and single line breaks into `<br>`. Repeated spaces and
  indentation are stored but collapse in the web view; no Markdown. The rule is
  `Posts::Comment`'s since REST R3a, shared with `POST /api/v1/tickets/:ticket_id/posts`:
  invalid UTF-8 in either format and NUL in plain bodies are `invalid_input`, emptiness
  is decided on the converted text (a body of Unicode whitespace only is `body is
  required`). The tool keeps its own texts (`REFUSAL_TEXT`) and checks before the ticket
  lookup; model save failures stay `refused`, an unexpected one (`internal_error`) is
  `comment failed: unexpected error`, never the exception's text, unless it came after
  the commit: then the comment is written and the tool returns it.
  Two forms: `record` tools return
  rows and cite each one (ticket tools); `report` tools return only numbers and
  cite the report (`summarize_time_sessions`, citation type `time_report`). A
  report checks its permissions ITSELF where the area is too coarse: times go through
  `TimeSessions::ViewingScope` (own/all), and the `time_sessions` area remains set only for
  redaction (plan `doc/persoenlicher_assistent_plan.md` §6.4, §13-9).
  Since MCP 0.12.0 (terminal client S6), `summarize_time_sessions` is also in the `:mcp` set,
  as the last tool: project mode (`project_id` required, the seam checks the project and
  token reach), permissions through `ViewingScope` inside the tool, read tool (also for
  read-only tokens), no citations in the MCP response. The org-wide `project` field is also
  in the schema there but is ignored on the project path. Spec:
  `spec/requests/api/mcp_time_report_spec.rb`. Org-wide
  scope (S3a T3): `Context#scope` (`tools/scope.rb`, per area through
  `accessible_project_ids`) is ADDITIVE to `project` (R-M5, MCP unchanged); `Result#coverage`
  is the L7 coverage contract field. Ambiguous ticket numbers respond with the shared
  candidate list (`tools/ticket_candidates.rb`, §9.2).
  `get_ticket` reads pagination options and builds comment, attachment and individual pages through
  `Tickets::Reading` (`app/services/tickets/reading.rb`, REST R1), the same service as the
  REST ticket display. The tool retains only MCP-specific behavior: caps
  (`MAX_BODY_CHARS`, `MAX_FULL_TEXT_CHARS`, `MAX_ATTACHMENT_TEXT_CHARS`, assistant limit),
  `full_text`, `post_id`, citations. MCP clamps `posts_per_page` above 50 to 50
  (`over_max: :clamp`); REST rejects it with 422. A new pagination rule belongs in the service,
  not in either wrapper.
  `search_knowledge` reads through `Knowledge::Lookup` (`app/services/knowledge/lookup.rb`,
  REST R2), the same service as `GET /api/v1/projects/:project_id/knowledge`. The tool
  retains required `q`, lenient pagination options and citations.
  `list_organisations` and `list_projects` (MCP 0.15.0, `:mcp` only, the last two tools) name
  the ids the other tools take. `scope_mode :token`, reads for a read-only token as well. Both
  read through `PersonalAccessTokens::ReachListing`, the reader of `GET /api/v1/organisations`
  and `/projects`, so a new rule of the reach belongs there. `list_projects` keeps what is the
  tool's: archived projects only with `include_archived`, `not_found` for an organisation out
  of reach (REST answers 200 with `[]`), `per_page` of at most 100 clamped, a description cut
  after 500 characters. Not `ProjectPolicy#index?`: it refuses an active member without a
  project, who gets an empty list, so `Base.scoped_by_policy!` marks the decision of the policy
  scope. Every listed id passes the gate of `Mcp::ToolCall`: `openable_only`, which reads
  `ProjectAccessService.openable_project_ids`, because the policy scope alone is wider (a role
  holding nothing but time tracking sees projects there and opens none). Held over every role
  key in `spec/services/personal_access_tokens/reach_listing_spec.rb`, walked through the real
  gate in `spec/requests/api/mcp_list_projects_spec.rb`.
  Tool errors carry a classification: `Result.invalid_input(msg)` or
  `Result.refused(msg, reason:)`; without a code, `refused` applies, including a rejected save
  (model validation, actor error): that does not prove invalid input. Spec for each error location:
  `spec/requests/api/mcp_result_codes_spec.rb`. `Mcp::ToolCall` places them as
  machine-readable fields in `_meta` (`lalabase/kind` or `lalabase/code` + `lalabase/reason`), identical for
  “missing” and “foreign” (`not_found`). `kind: empty` means “the call found nothing”:
  for single-record tools, “not found”; for code searches, “no matches”;
  lists (`list_tickets`, `search_knowledge`, `list_notifications`) return empty results with `ok`
  and `data: []`. Anyone changing the `:mcp` set must regenerate the contract
  `spec/fixtures/mcp_contract.json` with `RAILS_ENV=test bin/rails mcp:contract` and bump
  `Mcp::Dispatcher::SERVER_VERSION` (minor); the contract spec only compares.
  The seam answers some errors itself, before any tool runs, in this order: `project_id`
  missing (`invalid_input`), a project out of reach (`not_found`), a write over a read-only
  token (`read_only`), then (MCP 0.13.1) an `idempotency_key` the store cannot hold: more
  than 255 bytes, no valid UTF-8 or a NUL (`invalid_input`). The key is remembered only
  after the write, so such a key used to write, fail with -32603 and write again on the
  retry. The rule is `Mcp::IdempotencyStore`'s, shared with the REST header; a read tool is
  not offered the key and ignores it. Guard: `spec/requests/api/mcp_idempotency_key_bound_spec.rb`.
  **What a client is told before it calls a tool** (MCP 0.20.0, 2026-12-03). Every tool of the
  `:mcp` set answers `Base.foreign_text` itself: a short phrase naming the text in its answer
  that other people wrote, or `nil` with the reason in a comment (the answer holds only what
  the caller just wrote, or no text). `Mcp::Dispatcher` ends the description with ONE sentence
  around the phrase (`FOREIGN_TEXT_NOTE`) and sends `INSTRUCTIONS` with `initialize`. A tool
  never words that sentence in its own description (the twins of the people tools take the
  assistant's out, `PeopleTool.without_data_note`). The annotations come from `mutating?`
  (readOnlyHint, the flag the read-only gate refuses by); a write tool overrides
  `destructive?` and `idempotent?` only where the careful default is wrong. A new tool gets
  its line in `spec/requests/api/mcp_foreign_text_spec.rb` (`:ci_guard`). ⚠️ Hints, not a gate:
  the assistant's own loop is guarded at its channel (`Runner#tool_result_message`), a client's
  model is only told.
* `indexer/` — codebase indexing (populates `project_index`, `code_symbol`, `fragment`)
* `project_rag/` retrieves content for the organisation assistant through
  `Fragment.for_context_map`, with the project set narrowed per area.
* `github/` — repository integration (import only, no ongoing sync)
* `fence_guard.rb` — neutralizes Markdown fence breakouts (prompt-injection protection;
  spec: `spec/services/lalabase/fence_guard_spec.rb`)
* `llm/vertex_availability_probe.rb` — admin diagnostics: Vertex model availability
  (region×model) via free `:countTokens`; shares auth/endpoint class methods with
  `GoogleVertexProvider`. Deliberately NO quota seam (no inference, no org, no
  tenant content) and NO actor (read only); `Rails.cache` instead of a migration.
* `query_embedding.rb`, `repo_scope.rb`, `language_detector.rb`, `languages.rb`, `citations.rb`

Important:
1. **New AI callers must go through the quota seam** (metering/quota) — contract in
   `doc/ki_sourcing_kontingent_plan.md`. Without metering, usage bypasses billing.
2. Never hardcode an embedding model — resolve the provider through the factory (guard:
   `spec/services/embedding_provider_hardcode_guard_spec.rb`).
3. **Chat uses the organisation's provider and model.** Call
   `Factory.for_feature(:key, org)` and pass the messages and answer budget to
   the returned provider. A registry row declares lanes and may mark utility work.
   It cannot name a provider or override the organisation's model. The recipient
   determines who receives the data and where it is processed.
   `CustomerDescriptionGenerator` uses the ordinary `:customer_description` chat
   row on the selected tier. The export, actor and queued batch check this same key.
   `spec/services/lalabase/llm/provider_pin_guard_spec.rb` rejects provider
   keywords on registry rows and guards against reintroducing `Factory.build`,
   direct provider construction and access to `PROVIDER_CLASSES` outside its allowlist.
   **Gate and routing read the same registry row** (`llm/feature_registry.rb`,
   15 entries — one routing decision each, plan `doc/ai_feature_registry_plan.md`; since K5b
   `:glossary_extraction`, since 2026-12-04 `:draft_translation`, since 2026-12-17 `:dictation` as the last row).
   Since R3, this is no longer merely theoretical (first production caller:
   `CustomerDescriptionGenerator`), and since **AI packages P3 (2026-08-02),
   six additional seams route through `Factory.for_feature`**: `TicketSummaryService`,
   `SummaryProcessingService`, `Meetings::ParticipantDetectionService`,
   `ProjectIndexerJob` (chat half, `lane: :chat`) and — through ONE line in
   `Meetings::BaseLlmService` — the three Meetings subclasses, each declaring
   a `#feature_key` for this. **Since R6, EVERY registered seam routes through its
   key** — including `ChatResponseJob` (`:chat`), `Actors::CreateAiPost` (`:ask_ai_post`),
   `EmbeddingProcessingService` (`:content_indexing`), `Lalabase::QueryEmbedding`
   (`:semantic_search`) and the embedding half in `Indexer::JobSupport`
   (`:repository_indexing, lane: :embedding`). Diagnostics and maintenance have separate
   entry points. The connection
   check uses `chat_probe`. `OrganisationReindexer` uses `for_embeddings`.
   * **Only a chosen access may send chat.** `Factory.resolve_chat` supplies
     the registry, recipient labels, probes and execution. A curated package
     requires the selected tier key for ordinary work. Submit that key explicitly
     when selecting a package. A broken reference or tier blocks its lane.
     The tier model wins, followed only by the linked credential's `default_model`.
     Check the credential's purpose, enabled state, endpoint and regional Vertex
     configuration separately from the model. An active provider default grants
     no chat access.
   * **Utility work always uses the package's `fast` tier** regardless of
     position or the regular selection. The six utility rows are `ticket_summary`,
     `document_summary`, `meeting_participant_detection`, `meeting_ticket_suggestions`,
     `repository_indexing` (chat only) and `draft_translation`. A missing `fast`
     tier blocks only these tasks. A custom package or no package uses one
     own access and one chosen model for both kinds of work.
     `:glossary_extraction` (K5b, 8 November 2026, seam `Glossary::Classifier`) is a chat row and
     deliberately NOT utility: distinguishing an organisation's specialist terms and names from ordinary words
     is the product itself here, so it runs on the organisation's own tier.
     `:draft_translation` (2026-12-04, seam `Translations::Draft`, action `translation`, 1 credit)
     is the translate button of a field somebody writes to others in. It IS utility: a small model
     translates a message well, and the writer reads the result before it is sent. It is the first row whose text is neither stored nor read from a record: the
     door takes what the person typed (`app/services/CLAUDE.md`, `translations/`).
     `Factory.chat_recipient_label(organisation, utility:)` names the provider of ONE chat feature
     on the rung it routes on (the button says where the draft goes); `routing_disclosure` names
     the chat page's own rung.
   * **`organisation.ai_available_for?(:feature_key)` is THE path for a gate** and the
     only one that can also name the reason (`Availability`: `available?`, `reason`,
     `provider_name`, `lane`). Only the failing lane supplies a provider name.
     Routing counterpart:
     `Factory.for_feature(:feature_key, org)`. A typo in the key raises `KeyError` —
     a gate must never answer “unavailable” because the key was wrong.
   * **The refusal TEXT has exactly one source**: `FeatureRegistry.unavailable_hint(availability, org)`
     (R3). Maps `reason` → `shared.ai.unavailable.<reason>`, interpolates display names
     instead of routing keys, and answers `:ai_disabled` with the canonical
     `shared.ai.disabled_member_hint` (E4: reuse, do not fork). Callers
     choose which reasons to show. The customer export explains missing access
     or an unsupported provider and hides the action when AI is off. Use the
     shared helper for both locales.
   * `ai_configured_for_chat?` (configuration only) **no longer exists** (P3): the
     predicate derived the ORG's tier, but its four callers
     (`TicketSummaryService` + the three summary entry points in
     `tickets/_ticket_content_for_frame`) route on the UTILITY tier — with
     two tiers on two credentials, it therefore answered about a credential the
     request never touches (wrong in either direction). All four now ask
     `ai_available_for?(:ticket_summary)`. Anyone who, like this service, needs to **distinguish two
     states** maps them from `availability.reason` (there:
     `TicketSummaryService#unavailable_status` — `:ai_disabled` keeps its own
     interface, every other reason shares the setup modal). The underlying rule:
     only the interface itself knows how many states it can display.
   * `ai_available?(provider)` is a low-level configuration check. Feature
     gates use `ai_available_for?` to include lane and tier selection.
   * **R5 guards (2026-08-03, `feature_registry_guard_spec.rb`)**: Guard A —
     `Factory.for_chat`/`for_embeddings` only in the file allowlist (the factory itself
     calls without the qualifier and needs no entry); Guard B — every `seam:` row exists and actually
     routes; routing outside its own seam file counts ONLY through the justified
     ancestor list (`BaseLlmService`, `JobSupport`) — blanket inheritance would be a
     free pass for base classes such as `application_job`; every routing file is a seam
     or has a justified entry in `FeatureRegistry::EXCLUDED_CALLERS`
     (`embedding_space_for` in `UNGATED_RESOLUTIONS`, plan §7.5); Guard C — nothing
     outside its two owners (`organisation.rb` defines, `feature_registry.rb`
     consumes) calls the low-level predicates; the interface allowlist also remains
     empty under plan E3 (this is why the two local controller methods are named
     `ai_feature_available?`). All three + `provider_pin_guard` + `action_registry_guard`
     have run in CI (`guards.yml`) since R5.
     **Four things a presence guard does NOT see**, hence their own
     checks (review follow-up 2026-08-03): Guards A and B scan **templates
     too** — an `.rb`-only glob left `Factory.for_chat` in a view green;
     the patterns recognize **`Factory::for_chat`** (valid Ruby, currently zero call sites —
     thus a silent gap); Guard B checks not only THAT a seam routes, but
     **through WHICH row**: the literal key at the call site, or the `#feature_key`
     read by the inherited call site in `BaseLlmService`, must identify its own registry row
     (without this, a Meetings subclass could route through another row
     while its gate queried the right one); and **all four exception lists carry
     `calls:`** (the two lane allowlists, `EXCLUDED_CALLERS`, `seam_routing_ancestors`) —
     an exception excuses a FILE; without a count, that file can accumulate any number of
     further calls under the same justification. All counts are currently 1; a
     change is a diff someone reads.
   * `ai_available_for_chat?` **no longer exists** (R2, 2026-08-02): its 11 callers
     now ask their own feature key. A wrong key can silently change the tier,
     so the mutation checks refuse exactly one
     registry row and leaves a second untouched. Fully verified —
     changing each of the 11 locations to a foreign key breaks at least one example:
     `meetings_spec` (“feature keys (R2)”), `meeting_analyses_spec` /
     `meeting_ticket_suggestions_spec` (key-scoped `stub_ai_availability` —
     **never without `with`**; a blanket stub answers for every key and blinds the
     file), `meeting_detect_participants_spec` (“feature key (R2)”),
     `ai_surface_gating_spec`, `user_preferences_spec`.
4. **Tenant content requires opt-in.** Jobs resolve the current selection
   inside the tenant at execution. Keep credentials out of queue arguments.
   Availability is a rendering snapshot per instance and feature. Reload it
   after writes. Before building a chat provider and before each request,
   read the persisted assignment without the query cache. The provider guard
   compares the effective access including key rotation, tier and model. A
   change stops a stream, retry or tool follow-up before its next request.
   Start a new operation to use a new selection. Keep the guard before OAuth
   and again before the model request. Never hold a lock over network I/O.
   A request already in flight cannot be recalled.
   * The separate internal generation contract uses `Embeddings::Lifecycle` and
     `Factory.generation_target` without consulting legacy spaces. The v1 endpoint is
     the SHA-256 of a JSON array containing scheme, lower-case hostname, effective port
     and SDK path. Vertex uses the regional predict path with a literal `{model}` slot.
     Only an explicitly authorized, cost-free transport can exercise
     `Factory.embed_generation` through the lifecycle. It builds from current access,
     applies the generation's model and dimensions profile and checks again immediately
     before sending. Only rotation detected before dispatch may rebuild the client.
     A caller may ask a last question of its own in that check (the block of
     `Lifecycle#embed`). An answer is stored through `Lifecycle#commit`, which resolves
     the route again, alone with the sources.
     Existing callers keep using the space contract below.
   * **An embedding adapter has no model of its own.** It sends the one it was built with
     (`embedding_model:`) and refuses to send without one, before the token exchange and
     before the request. Who decides the model is the factory: for the standard way
     `STANDARD_EMBEDDING_MODELS`, one fixed model for OpenAI and one for Vertex, whatever a
     package names (its stored vectors carry that stamp; a compatible endpoint gets the
     configured one), for a stored space the model of its row, for a generation the model of
     the generation. Never move such a default back into an adapter or a `model:` default.
   * **A bound client** (a generation's) also carries `embedding_profile`. The profile alone
     decides whether a request names a length and in which field, and a call that names another
     model is refused.
   * **Two questions in front of an embedding**: `embedding_guard` before the client is used and
     before Vertex exchanges a token, `embedding_dispatch` directly before each request that
     carries a text, also when the token came from the cache.
   * ⚠️ **Vertex takes one text per request** (`texts_per_embedding_request`). A list is that many
     requests, each with both questions. A text that was sent is never sent again because a
     later one of the same list failed: the refusal is `:not_sent` only while nothing of the
     call has left, and `:transport_error` after that. OpenAI and compatible endpoints take the
     list as one request. A generation refuses their answer unless it names each position once.
   * Search requires its own selection. Use the curated package's exact
     embedding credential or the organisation's explicit provider and own
     working access. Chat, dictation, a provider name, a stored space or a
     system default cannot grant search access. Never repair a missing
     credential reference or send a system key to a snapshot's other endpoint.
   * Keep `space:` mandatory. New writes use `:configured`. Queries use
     `:active`, including during an authorised transition. Record the source
     and destination in the existing package choice activity under the lock.
     A missing destination has no reindex, flip or cleanup work. A held
     snapshot alone cannot authorise rollback.
   * `Factory.embedding_space_for` exposes local metadata for maintenance.
     Use `search_space_for` for vector reads and the gated factory provider
     for transfers. Check current opt-in and access at execution, including
     injected search providers, individual batches and both sides of OAuth.
     Only a genuinely unset pointer permits a first use of the chosen target.
     Check quota against the credential that actually serves the call.
   * `speech_access` checks the independent dictation permission, protocol
     and recipient even when chat has no model. Preserve the package limits
     and own-key boundary for speech.
   * Keep local extraction and permission checks independent of semantic
     ranking. Search and chat use only the current document version. Signal
     unavailable retrieval with `semantic_degraded`, including on a revised
     answer. An ordinary search with no hits carries no warning. A semantic-only
     tool must report an unavailable search without inventing results.
   * For meeting ticket suggestions, keep the similarity outcome in the
     existing run results per suggestion. A missing ticket link alone cannot
     distinguish an unavailable check from a successful check with no match.
     Publish the results and suggestions atomically after checking access again.
   * Keep unembedded content pending while access or quota is unavailable.
     Check the write destination before scheduling catch-up or fetching a
     repository. An unavailable destination must leave the symbols intact.
5. **Preserve the model of an embedding space.** `QueryEmbedding.embed` and
   `OrganisationReindexer#reembed_batch` pass the resolved space model explicitly.
   The OpenAI and Vertex adapters still have embedding defaults that can differ
   from the space. The chat model cannot define the vector space. Do not copy
   this embedding override into a chat service.
6. **The metered embed path is the only one** (AI packages P4a+): `#embed` delegates to
   `#embed_with_usage`, `#embed_batch` to `#embed_batch_with_usage` — ONE call site per
   form, so an unmetered caller cannot route around the counter. `OpenAiProvider`
   implements a true batch variant (reads `response['usage']`); the base class falls back
   to `texts.map { embed_with_usage }` — the Vertex path (one `:predict` per text).
   ONE `AiUsage` row is recorded per run, not per batch (`UsageTracking`).
   ⚠️ `Indexer::SymbolPersistence` still uses `embed_batch` and records NOTHING — known
   legacy debt, untouched by P4a.
7. **Model selection precedes token budgeting.** Chat, streaming and the
   synthetic answer check require a configured chat model. A caller override
   cannot supply a missing selection. Keep protocol and budget adaptations
   on the selected model.
   **`max_tokens` is the ANSWER budget** (since 2026-10-26). A model that reasons first
   gets a reserve added by the provider: `GoogleVertexProvider::THINKING_BUDGET`
   for Gemini 2.5 Flash and Pro (`thinkingConfig` + `maxOutputTokens`),
   `OpenAiProvider::REASONING_RESERVE` for GPT-5 and every later GPT generation and the o series
   (`max_completion_tokens`; `REASONING_MODEL_PATTERN` reads the generation number, GPT-6 since
   2026-11-29).
   Without a reserve, reasoning tokens counted towards the limit, leaving
   almost nothing of a short answer. Adapters own the reserve and any
   provider-specific reasoning parameters. Customer descriptions request 1,000
   answer tokens. A reply truncated before any text is still metered and leaves
   the description empty.
   If an answer ends at the limit (`stop_reason 'length'`), it is truncated:
   `Meetings::BaseLlmService` then reports the `truncated` error instead of saving
   the partial text. If no text arrived before the limit, OpenAI, Vertex and Anthropic raise
   `Provider::TruncatedError` (a subclass of `Provider::Error`, with the result including
   usage); `BaseLlmService` records the usage and likewise reports `truncated`. If the
   provider rejects the request (a 4xx, point 11: for example a model with an output limit
   below the analysis's 8,000 tokens or a context window that is too small), OpenAI, Vertex
   and Anthropic raise `Provider::RequestRefusedError`; `BaseLlmService` reports `request_refused`
   or, for own access, `request_refused_own_access`, never “try again later”. ⚠️ The assistant
   (`Tools::Runner`) and participant detection do not yet evaluate `'length'`.
8. **Tools go to a GPT-6 model with `reasoning_effort: none`** (2026-11-29). On Chat Completions
   a GPT-6 model refuses function tools at any other effort (400), so `OpenAiProvider#chat` sets
   it whenever tools are sent (`TOOLS_WITHOUT_REASONING_PATTERN`; an effort the caller names in
   `provider_options` wins). The assistant therefore runs on GPT-6 without reasoning.
   ⚠️ `gpt-6.1-sol` refuses `none` as well: it takes no tools on this endpoint, and the assistant
   on it answers `RequestRefusedError` until the provider speaks the Responses API.
9. **Anthropic gets no sampling settings** (2026-12-10). The adapter sends API version
   2026-10-21 explicitly. That version refuses `temperature`, `top_p` and
   `top_k` with a 400 on every model; `AnthropicProvider::SAMPLING_PARAMS` drops them,
   from `provider_options` too. Every Anthropic chat failed until then, while the
   connection test, which only listed models, stayed green. So "Verbindung testen" now
   also asks for one tiny answer (`Provider#answer_check`, unmetered, a fixed sentence),
   and `ConnectionCheck` names a key rejection, a limit or a refusal (with the
   provider's words) only on the organisation's own access (`Factory.own_chat_access?`)
   at an endpoint the customer did not type (`Provider#customer_endpoint?`): an
   operator's words are the operator's, and its key is not the admin's. The answer is
   booked nowhere, so the clicks count per person (Rack::Attack
   `ai_connection_checks/user`), and on an operator's access it is asked only while the
   organisation may chat there (opted in, quota left; `ConnectionCheck#package_refusal`).
   A token mint Google never answered (`Provider::AuthTransportError`) is not a rejected key.
   Guard: "the request on the wire" in `anthropic_provider_spec.rb` reads the body the
   gem sends, not the hash handed to a double.
10. **Own access is set up in two steps.** Require the provider on save,
    normalize it with `strip.downcase` and require the key again when its
    provider or endpoint changes. Vertex requires a regional operator package.
    Native keys can be saved before choosing a model. `ModelCatalogue` uses
    `Factory.own_chat_probe` for the targeted model list, even while a package
    governs chat. Preserve the stored choice on an empty or failed list.
    Compatible endpoints also support free text. Never infer a model from
    the list or a provider constant.
    Only an explicit check may send a fixed synthetic prompt. A reachable
    list, missing model, failure and successful answer have distinct results.
    Own setup can be checked before activation. Package answers require
    opt-in and quota on the linked credential. Saving an unused own access
    must never test the active package. Admin credential checks are separate.
    `:chat_wire` specs bypass the listing stub in `spec/support/ai_model_listing.rb`
    and intercept the requests at HTTP, including OAuth.
11. **The HTTP status of an answer has one table** (2026-12-12): `Provider::HTTP_STATUS_ERRORS`,
   read through `Provider#http_status_error` by every provider that reads a status itself.
   A 4xx is a refusal (`RequestRefusedError`: a model the key does not reach, a used-up
   balance, a parameter the model does not take), except 401 (`AuthError`), 429
   (`RateLimitError`) and the two the vendors' own clients ask again, 408 and 409 (`Error`);
   everything else, the 5xx above all, is `Error`. The OpenAI family reads the status from
   the errors of its HTTP client in ONE place, `OpenAiProvider#with_mapped_errors`, which
   stands around every call of the client (chat, stream, embeddings, model list); Vertex
   reads its raw answers and keeps one difference as an override, a 403 is its key
   (`#http_error_class`). Anthropic maps the classes its SDK raises (`#mapped_error`): the
   ones it names, and every other answer by the same table, with the SDK's message (one line,
   cut like the words of the others: `#one_line`) and the status. No answer of a provider
   leaves as the error of a vendor's SDK: until 2026-12-12
   Anthropic's 402, 408, 409 and 413 did, and since such an error is no `Provider::Error`,
   the status of a repository index took its message for an error of our code. Until then
   the OpenAI family knew 400, 401 and 429, in six rescues with two lists, and a chat on a
   model the key may not use (404) read "an unexpected error".
   ⚠️ The message of such an error holds the provider's own sentence: "<provider> HTTP
   <status>: <sentence>", one line without control characters and without characters that
   only steer the display (a direction mark, a zero-width space), cut at 300, no key and no
   address. Of the list of a validation (FastAPI, Mistral) the field and the sentence of each
   entry, never its `input`: that is the value that was sent.
   The status alone for an endpoint a customer typed (`Provider#customer_endpoint?`)
   and for a 401: what a provider writes about a key can quote the key (OpenAI names its
   first and last characters). Who may read the sentence: the log, the connection check
   (its reader configures the access), and "ask the AI" on the organisation's OWN access
   only (`Actors::CreateAiPost#refusal`; on an operator's access the code is
   `:provider_refused` and the page says the fallback text). A column or a text a page shows
   takes a sentence of ours, with the status where there is one, from ONE owner,
   `Provider.error_for_readers(error)`: the tooltip of a failed indexing at a note or a
   meeting (`EmbeddingProcessingService#stored_error_text`), and the status of a repository
   index with its history and its mail (`Indexer::JobSupport#index_error_message`). It goes
   by the class, every `Provider::Error`, not by whose words a message holds: an error
   without a status can carry the answer of a token endpoint, a response printed whole or
   the id of a credential. So a provider hands on no error of its vendor's client for an
   answer. A new column that a page shows asks it before it stores a message, and says a
   sentence of its own first where the reader can act: the index does for a quota that is
   used up, for an access that is not set up and for AI that was switched off under the job
   (`#friendly_index_error`; the last is the marker of the gate, so switching the AI on
   brings the index back). A caller that logs no words, because
   they can repeat the request, logs `Provider.error_kind(error)`: the class and the status
   the error carries (`Error#http_status`). The vendor client's own error log is off
   (`log_errors: false` in `OpenAiProvider#build_client`): it wrote every error answer to
   standard output, whole.
   ⚠️ Not in the table: an answer whose status is no error (a 200 with an `error` object, an
   `error` event inside a stream, a 3xx or a 204), read as before. ⚠️ A failure without an
   answer (a timeout, a refused connection, an address that is not public) is no status and
   stays the HTTP client's error in the OpenAI family. Customer descriptions
   handle failures per session without transport-specific retries. Guards include
   `provider_spec.rb` (one example per status), `open_ai_provider_http_errors_spec.rb` (every
   call through the real client with every status; `spec/support/llm_http_statuses.rb`
   replaces the socket alone), "HTTP error mapping" in `google_vertex_provider_spec.rb`.
