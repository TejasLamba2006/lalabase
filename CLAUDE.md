# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

---

## Project Structure & Architecture

### Core Domain Models
- **Account**: Billing entity ABOVE organisations (bundles orgs for billing; tenant-independent, owner ≠ org data access — see `doc/billing_agentur_konto_plan.md`)
- **Organisation**: Multi-tenant root entity
- **User**: Authentication + tenant membership via roles
- **Project**: Container for work items within organization
- **Ticket**: Work items with status, assignments, comments
- **Document**: File management with versions
- **TimeSession**: Time tracking with project/ticket association
- **Notification**: Real-time notification system with channels
- **Activity**: Audit trail for all model changes

### Key Architectural Patterns
- **Multi-tenancy**: Every model scoped to Organisation via acts_as_tenant
- **Component-based UI**: ViewComponent + Stimulus hybrid architecture
- **Activity Tracking**: Automatic audit trail via callbacks and observers
- **Notification System**: Event-driven notifications with fanout service
- **Service Objects**: Complex business logic encapsulation
- **Background Processing**: Solid Queue (the only job backend; Sidekiq has been removed)

---

## Build & Test Commands

* **Runtime**: Ruby 4.0.10 (`.ruby-version`), Rails 8.1.4.1, `config.load_defaults 7.2`.
  CI reads Ruby from `.ruby-version`.

* **Development server**: **two processes required** — `bin/dev` (Tailwind watch + Solid Queue via
  `Procfile.dev`) AND `bin/rails server -b 0.0.0.0`. `Procfile.dev` contains **no** `web:` entry
  (removed in `9e4673fc`), so `bin/dev` alone does not start the application.
* **Background jobs**: Jobs run automatically with Solid Queue in development
* **Run tests**:
  * All tests: `rspec`
  * Single file: `rspec spec/path/to/file_spec.rb`
  * Single test: `rspec spec/path/to/file_spec.rb:LINE_NUMBER`
  * With debug output: `RAILS_LOG_LEVEL=debug rspec ...`
* **JS tests** (pure Stimulus libraries/parsers via Node `node:test`, no Chrome required): `npm test`
* **Python tests** (`bin/lala`, in-process fake MCP endpoint, standard library only):
  `python3 -m unittest discover -s spec/python -p '*_test.py'`
* **Product screenshots** for the project website: `MARKETING_SCREENSHOTS=1 bundle exec rspec spec/marketing/screenshots_spec.rb`,
  output in `tmp/screenshots/marketing/<locale>/`, excluded from every normal run. The README's
  four pictures are copied from there by hand to `.github/readme/`; then
  `bundle exec ruby script/readme_gallery` redraws the framed tiles of its gallery.
* **System/JS tests on an ARM machine** (Parallels VM): `selenium-webdriver` ships only
  an x86-64 `selenium-manager` binary for Linux, but a universal binary for macOS.
  On aarch64, the kernel rejects it and `/bin/sh` instead reports
  `1: Syntax error: "(" unexpected`, without mentioning the architecture. Remedy: install chromedriver
  from the distribution (`sudo apt install chromium-driver`) and, if it is not in
  a standard path, set `CHROMEDRIVER_BIN` (and `CHROME_BIN` if needed).
  Resolution is owned by `LocalChrome` in `spec/support/capybara.rb`, guard:
  `spec/architecture/chrome_driver_binary_guard_spec.rb`. None of this applies on Mac;
  Selenium Manager remains responsible there.
* **CI**: `.github/workflows/guards.yml` runs six checks on every PR, with no path filter
  (not on a push to main, and a new push cancels the superseded run; by hand via
  `workflow_dispatch`, reasons in the workflow header):
  `guards` (the curated specs, among them `browser_database_cleanup_spec.rb`,
  `mobile_ticket_navigation_spec.rb`, `mobile_assistant_layout_spec.rb`,
  `mobile_shell_regressions_spec.rb` and `phone_page_head_spec.rb`),
  `javascript` (Node unit tests), `lala` (Python tests of `bin/lala`, `spec/python/`),
  `rubocop`, `brakeman` and `dependencies`.
  **The curated list runs in parts side by side** (in one process it took close to an hour):
  the jobs `specs (n/N)` of a matrix, each with three processes and a database per process.
  `guards`, the status branch protection requires, is a job of its own that only reports
  them: it always runs and is green for `success` alone, because a skipped job counts as
  passed where a status is required (guard: `spec/architecture/guard_parts_workflow_spec.rb`,
  which also holds the part numbers to 1 to N, each once). The split
  (`Lalabase::GuardParts`, by the run times in `spec/guard_timings.txt`) only decides WHERE
  a file runs: every file of the list lands in exactly one part, whatever the timings say
  (guard: `spec/lib/lalabase/guard_parts_spec.rb`). A red `guards` names no spec; the red
  `specs` job does, below its folded parts and in its summary.
  ⚠️ **Processes of one job share `tmp/` and nothing else.** A spec that writes a fixed
  file name there, or expects to be alone on a port, fails only when run side by side.
  The timings are refreshed from a real run: `gh run download <run> -p 'guard-results-*'
  -D tmp/ci-results`, then `script/guards --timings tmp/ci-results`. A file missing there
  counts as the median of its kind.
  The Rails/browser job needs no `RAILS_MASTER_KEY` (Rails generates a local test secret); npm lifecycle scripts are disabled
  with `npm ci --ignore-scripts`, and fonts are copied explicitly. Browser fixtures
  are nontransactional so Puma can read them; failure artifacts include
  `tmp/screenshots/`, `tmp/capybara/` and explicit mobile captures.
  A red RuboCop run means a new offense against the frozen baseline. A red guards
  job needs inspection of the failing step, including browser/infrastructure failures.
  ⚠️ **The curated list is maintained manually.** Anyone deleting a spec must also delete its line
  there: rspec cannot LOAD the file and reports “0 examples, 1 error occurred outside of
  examples”, which looks like an infrastructure failure but is not. A local run of the list does not catch
  this if paths are first filtered to existing files. Guard:
  `spec/architecture/ci_guard_list_spec.rb` (also checks that no `.js` is passed to rspec;
  the `javascript` job runs those with Node).
  ⚠️ **A security spec carries `:ci_guard`** on its `describe`
  (`RSpec.describe Foo, :ci_guard, type: :request do`, tag before keyword arguments).
  The same guard requires every tagged file to be listed, individually or through
  a parent directory. A removed line therefore fails instead of silently disappearing. Until
  27 September 2026, the regression specs from #895 and #896 ran nowhere. New specs for permissions,
  tenant boundaries or fixed vulnerabilities: add the tag **and** the path.
  The full suite and full `erblint` still run locally (known drift, separate cleanup).
  Locally the same list runs with `script/guards` (`--list` prints it; it reads the list
  through `Lalabase::CiGuardList`, the reader of the guard above). `--jobs 4` runs it in
  four processes, each with a test database of its own (the configured one, then `_2` to
  `_4`, created when missing); paths on the command line run instead of the list
  (`script/guards --jobs 4 spec/requests`).
* **Docker** (`Dockerfile`, `compose.yml`, `compose.build.yml`, `.env.docker.example`): for
  self-hosters only, our servers deploy with Capistrano and never run the image. Each published
  release builds `ghcr.io/lalabase/lalabase:<version>` for amd64 and arm64
  (`.github/workflows/docker-release.yml`), checks it with `script/docker_check` and only then
  pushes it. `compose.yml` pulls the release in its `image:` line, which `script/release
  prepare` writes and `publish` holds against the version (guard: `changelog_guard_spec.rb`);
  never edit that line by hand. `.github/workflows/docker.yml` builds from the checkout
  (`compose.build.yml`) and boots the stack, only for PRs touching the image, `config/` or `app/assets/`.
  Every production setting that
  names a host goes through `Lalabase::InstanceSettings`; without `LALABASE_HOST` it returns our
  servers' values unchanged (pinned by `spec/config/instance_settings_spec.rb`).
  ⚠️ **The compiled CSS carries the asset host.** The image precompiles with `ASSET_HOST=` set
  and empty; without it every instance would load its fonts from lalabase.com.
* **Leaks** (`.github/workflows/leaks.yml`): a workflow of its own on **every** PR and on
  every push to main. One job, `leaks`, over everything the PR makes public, not
  only its end state: every commit (merges by their diff against main, so a conflict resolution
  counts), every commit message, who wrote and committed it, every name a commit adds
  (binaries, links, renames), the PR's branch name, title and body (GitHub writes them into the
  commit on main), and the files as they end up. **gitleaks** with `.gitleaks.toml` (default rules without any upstream
  exception by path, `--redact`, `--text` so a `-diff` attribute hides nothing), and **leak
  guard** (`script/leak_guard`, `Lalabase::LeakGuard`): forbidden file types, runtime data,
  symbolic links, and keyed digests (`config/leak_guard.digests`, HMAC with the secret
  `LEAK_GUARD_KEY`) of what only the maintainers may know. The plain list and the generator live
  in the private repository; never write one of those words here, not even in a comment.
  Locally: `LEAK_GUARD_KEY` in `.env`, then `script/leak_guard` and
  `script/leak_guard history origin/main..HEAD`.
  ⚠️ **Commits to this repository carry the maintainer's GitHub noreply address** (repository
  `user.email`). A private address as author is public with every commit, and the guard turns
  it red: set it in every new clone and on every machine or agent environment that commits.
  ⚠️ **The net comes from the base, not from the PR** (`script/leak_guard net`): a PR that
  weakens it, say by allowing a real key "to make the CI green", is still checked by the old
  one, and the job summary names the change. The label `leak-net-change` makes a run use the
  PR's own net; set it only after reading that part of the diff (a new dummy key in the
  allowlist needs it). The `.gitleaks.toml` check in `gitleaks_config_problems` is a tripwire,
  not a proof; do not extend it, the base net is the protection.
  ⚠️ **Green only means checked.** Ways it once said green after checking nothing: a wrong key
  (the digests carry a key check), a base commit missing from the clone (the `Range` step stops
  first), a NUL byte or a marker line that cut the log short, a range without commits. A new
  way of skipping is a red test first.
  ⚠️ **A pull request from a fork gets no secret, so no key.** Its `leaks` run checks
  everything but the words (`LEAK_GUARD_WITHOUT_KEY=1`, set by the workflow for a fork only;
  without it a missing key still stops the run) and says so in its summary. What holds the merge
  is the status `leak-words`, required next to `leaks`: a run of a pull request from this
  repository sets it on the head commit once every step passed; for a fork the maintainer reads
  the diff and starts `gh workflow run leak-words.yml -f pull_request=<number>`
  (`.github/workflows/leak-words.yml`): the net of main with the key, the pull request as data
  in a worktree, and the status only on the head commit it checked. Never `pull_request_target`:
  that event runs with secrets for any fork.
  Not covered, on purpose (accidental leaks are the threat model): a secret in a UTF-16 file
  (gitleaks does not read it; the guard reads its words), what is pushed without a PR (the
  pre-push hook on switch day), tags and notes.
* **License line** (`.github/workflows/license.yml`, job `license-line`, required): anybody may
  open a pull request, only the maintainer merges. Every commit whose author is not in
  `MAINTAINERS` of `script/license_line` (the maintainer, Dependabot) ends with
  `License: Apache-2.0`, so a contribution comes in under Apache-2.0 as well and the maintainer
  stays free to license. Merges are exempt. The script is taken from the base of the pull
  request. Guard: `spec/lib/lalabase/license_line_script_spec.rb`.
* **CodeQL** (`.github/workflows/codeql.yml`): Ruby, JavaScript and the workflows, on every
  PR, every push to main and weekly. Findings go to the code scanning view, not into a red
  check. **Dependabot** (`.github/dependabot.yml`): weekly grouped PRs for bundler, npm and
  the actions. Every workflow pins its actions by commit hash with the version as a comment
  and sets `permissions:` at the top (read-only unless a job needs more); a new workflow
  does the same. All four raise the OpenSSF Scorecard (SAST, Dependency-Update-Tool,
  Pinned-Dependencies, Token-Permissions).
* **Two security jobs, deliberately separate.** A job has exactly one status. Combined, a red
  `dependencies` would be indistinguishable from Brakeman's red, and Brakeman's entire value
  is “red = NEW finding”:
  * `brakeman`, against the frozen `config/brakeman.ignore` baseline (35 entries as of
    10 December 2026; the `constantize` entry in the file proxy was fixed with #915 instead of
    being frozen again; the title-search entry disappeared with the ticket-search redesign;
    the two entries of the notification group lock went with its interpolated SQL).
    Red = NEW finding. **Every entry has been reviewed** and its `note` field states
    why it is safe; the file may only shrink, and a new entry
    needs the same justification. Exception since 20 October 2026: the demo reset's TRUNCATE
    (`lib/lalabase/demo/reset.rb`), with no input; Brakeman cannot see quoting through
    `map` and `join`. During the 26 September 2026 review, one was a real
    SQL injection (ticket search, #889); five others were hardened instead of frozen.
    ⚠️ A frozen entry is publicly visible: “unreviewed” entries form a list of
    attack targets.
    An earlier high-confidence entry, `_filter_pills.html.erb:97` (XSS), was **fixed
    instead of frozen again** on 31 August 2026: a line shift changed its fingerprint, and because the
    file may only shrink, the five handmade `"#{request.path}?#{...}"` expressions are now one
    builder using a named route (`TimeSessionsHelper#time_list_filter_url`). Likewise on
    8 September 2026, `ad_hoc_filter_service.rb:248` (SQLi in the date filter): the line moved,
    the fingerprint changed, and the condition is now Arel instead of an SQL string
  * `dependencies` (`bundler-audit`), **without** an ignore list. A vulnerable gem is not drift,
    but a version number; the answer is an update, not a note. Since the fifth
    step of the dependency series (#640, #641, #649, #657, Rails 8.0.5.1 on main), the
    job is green: red = NEW alert, and the answer is again a version number
* **Code quality**:
  * Lint Ruby: `rubocop`
  * Lint ERB: `erblint --lint-all`
  * Security scanner: `bundle exec brakeman` — **not** `bin/brakeman`: the shim forces `--ensure-latest` and exits with code 5 as soon as a newer upstream version exists, without scanning at all
  * Check dependencies: `gem install bundler-audit && bundle-audit check --update` (deliberately not in the Gemfile: the tool checks `Gemfile.lock` and must not be pinned by it)
* **Assets**:
  * `tailwindcss-rails` builds Tailwind CSS (dev: `bin/rails tailwindcss:watch` via Procfile.dev, one-off: `bin/rails tailwindcss:build`); Sprockets bundles the other stylesheets through the `*= require` directives in `application.css`
  * Copy Bootstrap Icons fonts to `public/fonts` (once after `npm install`): `npm run copy:fonts`
* **Error pages** (`public/404.html`, `413.html`, `422.html`, `500.html`, `406-unsupported-browser.html`): static
  and checked in, written by `bin/rails runner script/error_pages` from
  `lib/lalabase/error_pages/page.html.erb` and `config/locales/error_pages.{de,en}.yml`. Edit those,
  never the files (guard: `spec/architecture/public_error_pages_spec.rb`). Rails serves them for
  its own errors, and the web server can serve `500.html` while Puma does not answer.
  `Lalabase::UploadBodyLimit` serves `413.html`, which names the upload limits it reads from
  `Lalabase::UploadLimits`: a changed limit needs the script run again. The rest of
  `public/` stays ignored: a new file there needs its own `!` line in `.gitignore` and
  `.dockerignore`. Until 27 November 2026 `public/` was ignored as a whole and a wrong address
  answered 404 with an empty body.
* **Database**:
  * Migrations: `bin/rails db:migrate`
  * Load schema: `bin/rails db:schema:load`
  * Seeds: `bin/rails db:seed` (also runs automatically when `db:prepare` creates a new database).
    Always loads persona reference data, plus a small demo in development
    (`db/seeds/demo.rb`). Seeds **never** delete anything and contain no real addresses,
    only `@example.com` (guard: `spec/architecture/seeds_guard_spec.rb`)
  * First instance admin for a fresh installation: `bin/rails lalabase:setup`
    (`LALABASE_ADMIN_EMAIL`/`LALABASE_ADMIN_PASSWORD` or terminal prompt; refuses
    once a Beuser exists). The first user then registers at `/users/sign_up`

---

## Multi-Tenancy & Security

### acts_as_tenant Essentials
**Critical checks:**
* `acts_as_tenant` set?
* Default scope correct?
* Seeds/factories tenant-aware?
* Queries correctly filtered by tenant?
* **An optional `belongs_to` to a tenant-aware model must precede `acts_as_tenant`** (or
  have its own validation). acts_as_tenant 1.0.1 checks foreign IDs only for associations declared
  before the call. Rails itself protects required associations because reads go through
  the tenant scope. `SmartFolder.project` was declared afterwards and accepted a foreign
  organisation's project until 16 September 2026 (guard: `smart_folders_tenant_boundary_spec.rb`).
* A raw `*_id` from params is resolved through a tenant- or policy-scoped query,
  never assigned directly. A project change checks permissions in the **target** project
  (reference: `TimeSessionsController#move_to_requested_project`).

### Private comments: one rule, no bare `ticket.posts`

**Binding** (guard spec: `spec/architecture/post_visibility_guard_spec.rb`; runs through the
`spec/architecture/` directory entry in the CI guard list):

A private comment may be read by its recipient, its author and account admins. **Only**
`Post.readable_by(user, organisation)` decides this (or `#readable_by?`, which `PostPolicy` queries).

| Who reads the result? | Then use |
|---|---|
| one person (timeline, search, email to them, API, MCP) | `ticket.posts.readable_by(user, organisation)` |
| all ticket readers (activity excerpt, summary, AI answer) | `ticket.posts.public_posts` |

* In controllers, services, queries, mailers, components, views, presenters,
  jobs and helpers, the guard rejects every `.posts` without one of these continuations (`find`,
  `build`, `create!` are also allowed), plus `association(:posts)` and a `JOIN posts` without `posts.id IN (`.
  The exception list may only shrink, and every entry states its reason.
* ⚠️ **Do not preload `posts` for display.** A preloaded association contains all
  posts. This is exactly how the timeline exposed every private comment until 27 September 2026.
* Until the audit on 26 September 2026, the rule existed only in `PostPolicy`. Five readers had
  forgotten it; two more were found while fixing them.

### A conversation is read through `Conversation.visible_to`

**Binding** (guard spec: `spec/architecture/conversation_visibility_guard_spec.rb`; runs through the
directory entry `spec/architecture/` in the CI guard list):

A conversation (messages between members of one organisation, for instance an agency and its
client) is read by somebody who has a participant row **and** is an active member of the
conversation's organisation. That is decided **only** by the scope `Conversation.visible_to(user)`.
(Its third term is the account itself: an erased account reads nothing, whatever rows it left.)
A conversation holds correspondence with a client, and the section above tells how a rule that
had to be remembered at every read was forgotten at seven. So this rule has one place, and its
guard stood before the first reader did.

| Who asks? | Then |
|---|---|
| a list or a lookup for one person | `policy_scope(Conversation)`, which is `Conversation.visible_to(user)`, then `.find` |
| a question about one conversation | `ConversationPolicy`: every question first asks `conversation.visible_to?(user)`, which asks the scope |
| who is told about a post | `conversation.visible_participants`, the same rule from the other end, as users |
| something that starts from posts | `ConversationPost.visible_to(user)`, which merges the scope |
| a file of a message | its message as above, then `conversation_post_files` of that message and `ConversationPostFilePolicy` ("The files of a message" below) |
| a write: start one, post to one, read one up to a message | `Actors::StartConversation`, `Actors::PostToConversation`, `Actors::MarkConversationRead`; each locks the conversation row first and asks `ConversationPolicy` itself |
| the people of a conversation, for a list or a head | `policy_scope(Conversation).with_people`, then `conversation.people` |
| whom somebody may write to | `Conversations::Recipients.for(user:, organisation:)` |
| the list of the conversations, naming its last message | `Conversations::LastMessages`: `ConversationPost.visible_to(user).newest_messages(ids)` (one row of the index per conversation, never its history) |
| the conversations of a person above the organisations, as one list | `Conversations::AcrossOrganisations.call(user:, per_page:, org:, page:)`: every active organisation of the person, each read under its own tenant through `Conversation.visible_to`; plain values leave it, no model |
| an old inbox address that names one | `InboxLane#messages_door` (`policy_scope(Conversation)` under the organisation; above the organisations `Conversations::Locate.call(user:, id:)` first), which leads a page to the list of the conversations (of the organisation, or the one above them for a person with several) |

* **No project term and no admin term.** The project on a conversation is a label: a member with
  every right on it who does not take part reads nothing. An account admin who does not take
  part reads nothing either, not a title and not a number. The line other policies open with
  ("an admin of the account sees everything") must not be copied into the rule or the policy.
* **A participation ends by deleting its row**, never by a flag: a forgotten "and not ended"
  would be a leak, a missing row cannot be. A member who is deactivated keeps the row and reads
  nothing until the membership is active again.
* **The end of a membership ends its participations** (`ConversationParticipationRelease`, a
  concern of `Membership` AND `Admin::Membership`, since 2026-12-08): `before_destroy` on every
  path that removes a membership row (the members page, the operator, both erasures, a deleted
  role, the dependent destroy of a user or an organisation), each conversation through
  `Conversations::EndParticipation` with the entry `membership_ended`, written as the person
  (the account itself destroyed: no entry). `after_create` ends what an earlier membership left
  (a row an add wrote beside a removal), so nothing reopens when the person comes back. Lock
  order: account, the person's pending invitations (held), conversations by id, participant rows
  and the links of each conversation, the DELETE of the membership, then of the invitations
  (`ConversationInvitationRevocation`): a link row comes after its conversation, and deleting an
  invitation deletes its links. ⚠️ Two known exceptions, each a transaction that locks two runs by
  id: an acceptance that finds such a left row locks its conversations before the ones it joins,
  and a destroy that takes several memberships at once (an operator's role or an organisation;
  no page does that today) runs the step per membership. Beside the end of another membership in
  conversations of both runs, PostgreSQL ends one write with a deadlock. The common
  case (no conversation there) is one existence check. Guards:
  `spec/models/concerns/conversation_participation_release_spec.rb`,
  `spec/requests/conversation_after_removal_spec.rb`,
  `spec/services/conversations/membership_end_concurrency_spec.rb` (all `:ci_guard`).
* A row stands in one organisation, and so does what it names: the project of a conversation,
  the invitation of a post and the conversation of a participant or a post are held to the row's
  organisation by the model, also where no tenant is set (the tenant stamps a new row as its own,
  whatever the row names).
* **The guard refuses six things:**
  1. Everywhere under `app/` outside `app/models` and `app/policies` (controllers, channels,
     services, queries, mailers, components, views, presenters, jobs, helpers, and a directory
     that is added later):
     a use of `Conversation`, `ConversationPost`, `ConversationParticipant`,
     `ConversationInvitation`, `ConversationSuccessorProposal` or `ConversationPostFile` on the
     class that is not on its list of what may stand (`visible_to`, `new`, `create`, a constant
     behind `::`, the class as an argument as in `policy_scope(Conversation)`), and SQL text that
     names one of the six tables behind `JOIN` or `FROM`.
  2. In the same places: `association(...)` of the posts, the participants, the invitations,
     the successor proposals or the files of a post, and a preload or a join of them. A
     preloaded association holds every row, whatever the rule says.
  3. The words `project` and `account_admin` in the rule (`visible_to`, `visible_to?`,
     `visible_participants`, `ConversationPost.visible_to`) and anywhere in
     `app/policies/conversation_policy.rb` and `conversation_post_file_policy.rb`, comments left out.
  4. A Turbo broadcast in any file under `app/` that names one of the six models: a stream
     carries content to whoever listens. The one owner of the live signal names none (refusal 6).
     ⚠️ It goes by the name of the method, so the application's own
     `Notifications::BroadcastService#broadcast_update` counts in such a file as well.
  5. One of the six models under `app/services/{assistant,embeddings,chats,lalabase/tools}`,
     `app/controllers/admin` and `app/views/admin`: a conversation is not searched, not read by
     the assistant and not shown in the admin area.
  6. A Turbo broadcast in any file of the conversations (a file or directory under `app/` that
     carries the word), whether or not it names a model, except the one owner of the live signal
     (`Conversations::LiveSignal`); a name signed by Turbo there (`turbo_stream_from`,
     `signed_stream_name`); and a channel stream (`stream_from`, `stream_for`) anywhere but
     `Conversations::LiveChannel`, and there anything but `stream_from
     Conversations::LiveSignal.stream(...)`. Owner and channel are pinned by name, not an allow
     list: the owner has to exist, name no model and broadcast in exactly one place; the channel
     has to exist, ask `Conversation.visible_to` once and stream in exactly one place.
     ⚠️ The NAME of the owner's stream is asked for in every file under `app/`, not only in the
     files of the conversations: `Conversations::LiveSignal.stream` (also the bare
     `LiveSignal.stream`) and a string literal that spells `conversation:<id>:live` stand in the
     owner and the channel and nowhere else. A signed name in a pane of the inbox or a
     `stream_from` in another channel would open the stream without the rule just the same. Not
     seen: a name put together from parts, the owner behind a variable.
* The guard knows the models by their constants, not by the word: the module `Conversations`
  (a namespace) and `ConversationPolicy` are not models.
* The allow list `OWNERS` (a file and its reason) only shrinks; an entry without a finding or
  for a missing file is red. It has one entry, `app/services/user_data_exports/registry.rb`: the
  personal data export lists a person's own rows by `user_id`, dates and the number of files, and on purpose not
  through the rule, so what somebody wrote stays theirs to ask for after they left a
  conversation or were deactivated. (Like the whole export it covers only organisations the
  person still has a membership row in.)
* ⚠️ **A tripwire against accidental readers, not a proof.** Not seen: a read built at run time
  (a class in a variable, `constantize`, `send`); a read through an association on a record
  (`conversation.conversation_posts`), which is fine when the record came through the rule and
  wrong when it did not; a reader that only shows the fields of a notification about a
  conversation; SQL built from parts; `app/models`, `app/policies` and `lib/`. A comment that
  quotes a forbidden form trips nothing, a string does not count as a call. Not seen either: a
  read of a message's files through the tables of Active Storage (its attachments or blobs asked
  by the record type of the file rows), which names none of the six models. Name, type and
  key of a file live there: such a reader starts from a message that came through the rule.
* ⚠️ **A conversation is deleted through the model** (`dependent: :destroy`), by
  `Actors::DestroyConversation` alone ("Deleting a conversation" below). The cascade of the
  database removes the rows of the posts and leaves their rich text behind. That holds for the
  organisation above it as well: its conversations hang on it by the database cascade alone.
  No path deletes an organisation today; the first one that does destroys its conversations
  through the model first.
* **In every organisation** (since 2026-12-11): conversations are on in every organisation, and
  who reads one is the read rule above and nothing else (guard:
  `spec/requests/conversations_always_on_spec.rb`, `:ci_guard`).
* **The first screen** (since 2026-11-30), inside one organisation:
  `Organisations::ConversationsController` (list, one conversation, a page of its posts, the form
  that starts one, the read of what a page showed) and `Organisations::ConversationPostsController`
  (a reply). Guards: `spec/requests/organisations/conversations_spec.rb` (`:ci_guard`),
  `spec/system/conversations_spec.rb` (two browsers).
  * **Every lookup goes through the rule**: `policy_scope(Conversation)` for the list and, with
    `.find`, for one conversation, so somebody who does not take part gets the 404 of a
    conversation that does not exist. **A conversation never answers 403.** The posts come through
    `ConversationPost.visible_to` (`Conversations::Timeline`).
  * **The people of a conversation** are read by `Conversation.with_people` (a scope of the model,
    used behind the rule) and `#people`. A reader outside the models may not preload the
    participants (refusal 2 below); the scope is not an entry in the guard's allow list, and
    `#people` is everybody with a row, not the people who read now (`#visible_participants`).
  * **Opening a conversation reads nothing**, and neither does the address of a notification.
    The page says what it showed: the `conversation-read` controller sends `PATCH read` with
    `up_to`, the id of the newest post on the page, once that post has stood on screen in a
    visible tab for `ConversationsHelper::READ_AFTER_MS`. A reply carries `seen_up_to` (the newest
    post its page drew) and `after` (that post's position); the answer appends what stands behind
    that position, so two people who write at once each get the other's post in order.
    It also carries `viewport`, the page it stands on: the answer draws a fresh reply field, and
    a phone's (Enter is a new line) must come back as a phone's. Until 2026-11-30 the answer
    drew the desk's, and the next Enter on the phone sent half a message.
    Replies and timeline requests also carry `conversation_view`, a fresh token for every
    opening. Their stream selectors require both the conversation id and that token: a late
    answer cannot replace another lane's composer or a new draft after reopening the same one.
  * **No stream carries a post.** An open conversation follows new posts through the live
    signal (since 2026-11-30): after a post commits, `Conversations::LiveSignal` replaces one hidden
    element on the stream of the conversation with an opaque stamp (a keyed digest of conversation
    and position: no text, no title, no name, no id, no count). Every post on a page carries the
    stamp of its own position, so the newest post is the stamp of what the page shows, whichever
    answer drew it; a signal with another stamp makes the `conversation-live` controller ask for
    what came since through `timeline?after=&live=1`, where the read rule is asked again. The reply
    field is no part of that answer, so a draft and the caret stay.
    * **The signal travels, the content never.** The stream says that something was posted, and
      nothing else; the page asks for the post through the read rule (404 for somebody who no
      longer reads the conversation, and the page leaves).
    * ⚠️ **One ear, and it asks the rule.** A page listens through `Conversations::LiveChannel`
      (`ConversationsHelper#conversation_live_source`: the channel and the conversation's id, no
      signed name). The channel streams only to a person `Conversation.visible_to` lets read the
      conversation, in a session not signed out since the connection was made (`session_version`).
      It asks that again for every signal and stops the
      stream once the answer is no: until 2026-11-30 it asked at the subscription only, and a tab
      left open in the background (it asks nothing while hidden, so it never met the 404) kept
      hearing when and how often the conversation was written in. Never `turbo_stream_from` for a
      conversation: `Turbo::StreamsChannel` checks a signed name's signature alone, so a name once
      copied from a page opened the stream for good, without the rule (the first cut of this
      feature did that). Guard: `spec/channels/conversations/live_channel_spec.rb`.
    * **A live answer is drawn, not seen.** It moves `after` in the reply form
      (`conversation_after`), never `seen_up_to`, and a reply books a read up to `seen_up_to`
      only; a click on "Neue Nachrichten laden" is the reader's own and moves both. The line
      "n neue Nachrichten" is the page's: the controller counts the messages of others that live
      answers brought, across answers, and drops them once `conversation-read` books the read up to
      them (`conversation-read:read`). No answer of the server writes the line. The count lives
      in the controller alone: a page that comes back from Turbo's cache starts with the line empty.
      The line stands in the writing area below the history, above the reply field, on a desk
      and on a phone alike (since 2026-12-17 the history scrolls by itself, as in the assistant,
      and the writing area stays in place). A click on the line
      scrolls (`conversation-live#showArrived`) and leaves the address alone: followed as a link
      to `#conversation_post_<id>`, the jump stood in the history (Back only scrolled) and put the
      message under the fixed head of a phone. The history starts below that head, so the jump
      keeps its gap alone (`jumpTo(post, { inset: 0 })`).
    * ⚠️ **That holds for every reply, not only the first.** The answer to a reply names its
      newest post as shown only when the reader's read mark has reached the position the answer
      continues from; else the fresh reply field keeps what the form named
      (`ConversationPostsController#shown_after_reply`). Until 2026-11-30 it named the newest
      post whatever stood in between, and the second reply booked a read past messages that had
      only arrived.
    * **What an open conversation sends by itself is the page's, not the person's**: the live
      load, and the read of a post a live load drew (`PATCH read?live=1`). Neither moves the
      session's `last_request_at` nor `last_seen_at` (`devise.skip_trackable`, as
      `SessionTouchController` does it); Devise still ends a session that timed out. Otherwise an
      abandoned page stayed signed in for as long as others wrote. The flag has to stand before
      the user is first loaded: Rack::Attack's bucket loads them in front of every controller
      and sets it (`Rack::Attack.conversation_live_user`), the controller sets it for a request
      that reaches it unloaded. One answer to "did the page send this by itself":
      `Rack::Attack.conversation_live_request?` (`conversation_live_load?` or
      `conversation_live_read?`), asked by the buckets and by the controller.
      (The live redraw of the combined inbox still counts as activity.)
    * ⚠️ **The read of what arrived is the other half.** A post that arrives in view of a visible
      tab is booked as read once it stood there, by a request of its own. Until 2026-11-30 that
      was an ordinary request: the load kept no session alive, and the read five seconds later
      did. The page marks what a live answer drew (`markArrived`, `data-conversation-arrived`),
      and `conversation-read` says `live=1` in the address when the post it names carries the
      mark. The word decides the session clock and the bucket, nothing else: the read is booked
      and checked like every read. What the reader opened or asked for (the page, a reply's
      answer, "load new") is read as theirs; a post an answer of theirs draws again loses the mark.
      So does the reply the page itself sent, whichever answer draws it: the reply's answer names
      it (`X-Conversation-Sent`), because after a long gap that answer is one page of posts and
      stops before the reply, and a live answer draws the rest.
    * **The page asks as a script and follows no redirect** (`X-Requested-With`,
      `redirect: "manual"`), for the live load and for the read alike. A session that ended
      answers 401; that is no answer, and nothing is asked again until the next signal. Followed,
      the sign-in walk of an organisation host (`/session/start`, then the main host) ended as a
      cross-origin failure that the page took for the network and asked again without end. A
      read counts as booked only for a 2xx Turbo stream: until 2026-11-30 the read followed the
      redirect, and on the main host took the sign-in page for a booked read (the line of new
      messages went, nothing was booked, and the sign-in markup was rendered into the page).
    * ⚠️ **A redirect makes the page leave**, like a 404: it is not drawn, and the visit takes it
      as a page does. A member who is deactivated is answered that way, to the organisation
      picker, in front of every controller of an organisation
      (`Organisations::BaseController#set_current_membership`), never with the 404 of an ended
      participation. Until 2026-11-30 a redirect was "no answer": such a page kept its messages,
      its reply field and its stream until the tab was closed.
      It does not leave while something the person sent is on its way (a reply, the delete): its
      answer says where they go, and leaving cancelled it (until 2026-12-17 a load that crossed
      a delete ended before the missing conversation, without "Unterhaltung gelöscht.").
    * Posts go into the list by position from every answer (a reply's, a live one, "load new"):
      Turbo's append moved a late post behind newer ones.
    * A signal can be missed (a socket that was down) or lost on its way (a broadcast that failed
      is reported, and nothing more is sent), so the page also asks, whatever the stamps say, when
      the stream (re)connects (also before the controller connected), when the browser is back
      online, and when the tab is looked at again; not after an answer that refused (the 401 of an
      ended session), so switching tabs does not ask for it again and again. A hidden tab asks
      nothing. A failed request is asked again with a growing pause; back online, a pause the
      network grew ends at once, one a throttle or a server error grew holds. An error of the page's
      own code is reported (`reportError`) and not asked again: taken for the network, it was asked
      again without end. An answer with `X-Conversation-Newer` is followed until the page has
      every post, and an answer for a list that was swapped meanwhile is dropped and asked again.
      A read that failed on the way is said again with a growing pause while its post stands on
      screen (`conversation-read`); a 401, a redirect or another refusal is not.
    * ⚠️ **One owner.** `app/services/conversations/live_signal.rb` is the only file of the
      conversations that sends a Turbo broadcast (refusal 6 below). It names none of the six
      models and reads no row: it sends what it is handed, an id and a position. A second thing to
      signal goes through it; a post, a title or a count on a stream is the leak this design avoids.
      A transport that fails is reported and never raised: the signal is sent after the commit,
      and raised it turned a written reply into "not sent". A signal that cannot be drawn (a bug)
      raises outside production and is reported in production, for the same reason. Guards:
      `spec/services/conversations/live_signal_spec.rb` reads the whole payload.
    * **What the page sends by itself counts per person** (Rack::Attack `conversation_live/user`,
      the numbers of `requests/ip`, one bucket for the load and the read of what it drew), not in
      the bucket of the address: every post makes each open page ask once and book one read, and
      an office behind one NAT would otherwise throttle itself. By address in the public demo,
      where every visitor is the same person. Guard:
      `spec/requests/conversation_live_throttle_spec.rb` (`:ci_guard`).
    * ⚠️ **A bucket that loads the user catches Warden's throw** (`Rack::Attack.signed_in_user_id`,
      also behind `direct_uploads/user` and `meetings/detect_participants/user`). A hook ends a
      session by throwing `:warden` (Devise's timeout, a deactivated account, the session
      version); thrown out of a discriminator it unwound past Rack::Attack, and the request was
      counted in NO bucket, `requests/ip` included. Caught, it is a request without a session
      and counts by address. What the hook threw is kept, and `Lalabase::SessionEndAfterCount`,
      right behind Rack::Attack, throws it again once the buckets counted: the failure app gives
      the hook's reason. Dropped (until 2026-11-30), the application found the session already
      signed out and answered "unauthenticated" where a timeout had said "your session expired".
      A double for `env['warden']` does not throw: the guard sends real requests through the
      stack with Rack::Attack switched on.
  * **Whom a conversation can be started with** is `Conversations::Recipients`: the active members
    the person may see (`MembershipPolicy::Scope`) and the active account admins, never the whole
    organisation. The form offers them, and `Actors::StartConversation` looks every recipient up
    among them again: the id of a member the person may not see refuses like the id of nobody.
  * **The project label** is shown only to a participant who may read that project
    (`policy_scope(Project)`).
  * A page that was open when the participation ended can send nothing more: every request it
    makes is looked up through the rule again.
  * **The date stands once per day** (since 2026-12-06): on a line above the first post of each
    day (`shared/_day_line`, the line of the ticket timeline, worded by
    `TimelineHelper#timeline_day_label`), and a post shows the clock alone
    (`ConversationsHelper#conversation_post_clock`; the whole moment stays in its title).
    ⚠️ **Every post brings the line of its day, shown or hidden.** Posts reach a page in several
    answers (the page, older ones on top, a reply, a live load), and no answer knows what stands
    beside its posts on the page. So an answer shows the line at its own first post and at every
    post of another day than the one drawn before it (`#conversation_day_openers`), and
    `conversation-days` draws the lines again over all posts of the page whenever one arrives or
    leaves (`lib/conversation_days.js`). The days are compared as the server wrote them
    (`data-conversation-day`), never read as dates in the browser: the zone is the server's to
    know, and it is the reader's (`ReaderTimeZone`, in every controller that draws posts, the
    list or the line of a waiting invitation, so two answers never split a day or name two ends
    of one period; the mail about new messages uses the same zone). The
    rule between two posts is the top edge of the later one, and a post below the line
    of its day or the "Neu" line has none (`components/conversation_posts.css`). Guards: "the
    days of the posts" in `spec/requests/organisations/conversations_spec.rb`, "keeps the date
    once per day" in `spec/system/conversations_spec.rb`,
    `spec/javascript/lib/conversation_days.test.js`.
  * **The translate button** (since 2026-12-04) stands under both fields a message is written in
    (`Neo::Translate::*`, `neo_translate_controller.js`). A click sends the writer's own DRAFT to
    the organisation's AI (`POST /org/:id/translations`, `Translations::Draft`, registry row
    `:draft_translation`) and puts the answer into the field; nothing is stored. A text of a
    conversation reaches a provider in two ways only, each on a click of somebody who may read
    it: this one, the writer's own draft, and the reader's translation of a message (next
    point). The line under the field names the provider before the click. The service takes text
    and names no conversation: refusal 5 above stays as it is. The button is always shown; where
    the AI cannot translate, a click says why and sends nothing.
    ⚠️ **Above the organisations the AI is the one of the organisation chosen in "In", and of no
    other.** The source of the button arrives with the part of the form that follows "In"; while
    the part of the organisation just chosen is on its way, the part of the one before still
    stands. The source names its organisation (`data-organisation`), the button reads the select
    (`choice` target, `sourceFor` in `lib/translate_draft.js`) and is off until the two agree.
    Until 2026-12-05 a click in that moment sent the draft to the provider of the organisation
    chosen before. Guards:
    `spec/system/conversation_translate_spec.rb`, `spec/requests/organisations/translations_spec.rb`,
    "the translate button of the form" in `spec/system/all_conversations_spec.rb`.
  * **"Übersetzen" at a message somebody else wrote** (since 2026-12-06): an icon button at the
    end of the head row of a message, where a comment of a ticket has its tools
    (`conversations/_post.html.erb`, `conversation_translate_controller.js`; called "the link"
    below, as its target is). A click puts the message in the reader's language
    (`users.language_preference`) in the place of the original; the same button gives the
    original back.
    * **The door reads the message through the rule**:
      `POST /org/:id/conversations/:conversation_id/posts/:post_id/translation`
      (`Organisations::ConversationPostTranslationsController`) finds the conversation through
      `policy_scope` and the post through `ConversationPost.visible_to` inside it. The request
      names no text and no language: the text is the message's, the language the reader's.
      Somebody who does not read the message gets the 404 of one that does not exist, and no
      provider hears of it.
    * **The translation is kept at the message** (`conversation_posts.translations`, one text per
      language; `ConversationPost#keep_translation!`, the first one of a language stays). A post
      is never changed after it was written, so a kept translation never goes stale. The first
      reader's click asks the organisation's AI (`Conversations::PostTranslation`, through
      `Translations::Draft`: its gate, its cap, its usage row); every later reader of that
      language gets the kept text, with the page (`data-kept`), without a request. It is a column
      of the post's row: it goes with the message whichever way the message is deleted, and
      whoever reads the message reads it. A kept translation stays readable where the AI was
      switched off since.
    * **Which message gets the link** is `ConversationsHelper#conversation_post_translation`: a
      message of somebody else that has a kept translation in the reader's language, or that
      reads as another language (`Translations::ForeignText`, a guess from word lists on this
      machine, never a provider) while the organisation's AI can translate. Never one's own
      message or a system entry. The detector samples up to 60 words, and recognizes substantial Han/Kana text without spaces.
    * ⚠️ **A translation is text a model wrote.** It is stored as text, handed to the page in an
      attribute and written there through `textContent` (`lib/message_translation.js` cuts the
      paragraphs). Never render one as markup.
    * ⚠️ **Never on its own.** A message goes to a provider on the click of a person who reads it,
      one message at a time. Translating a page of messages when it opens, or in a job, would
      send what others wrote without anybody asking; that is another decision.
    * One budget with the draft's door: Rack::Attack `translations/user`.
    * **With a mouse the link shows at the message the pointer or the keyboard is on**, through
      `hover-reveal` (the controller on the conversation, the message as its row, the link as
      what appears; `components/hover_reveal.css`). On a touch screen nothing is hidden. While a
      translation stands in the place of the original, or is on its way, the link stays
      (`data-showing-translation`, `aria-busy`). Each uncached link shows its recipient beside
      the action; with a mouse only while the pointer or the keyboard is on the button itself,
      not on the message (a sibling rule in `hover_reveal.css`). The server verifies the
      displayed recipient against the serving provider.
    * ⚠️ **The button is an icon, and the script never writes into it.** What it says is its name
      and its tooltip ("Übersetzen", "Original zeigen", "Wird übersetzt …": `aria-label` and
      `title`); a word written into its content would take the place of the icon. The markup
      holds both of its signs and `aria-busy` picks one; drawn pressed while the translation
      stands there (`data-showing-translation`). Nothing on the button itself is animated (it is
      the node hover-reveal switches): the turning sign is a child.
      A per-post, per-language advisory lock deduplicates concurrent provider calls. The response
      includes the actual target language and access is checked again after the provider returns.
    Guards: `spec/requests/organisations/conversation_post_translations_spec.rb` (`:ci_guard`),
    `spec/services/conversations/post_translation_spec.rb`,
    `spec/services/translations/foreign_text_spec.rb`,
    `spec/system/conversation_message_translate_spec.rb`, "the translations of a message" in
    `spec/models/conversation_post_spec.rb`.
* **The list above the organisations** (since 2026-12-05): `AllConversationsController`,
  `GET /conversations`, "Alle Nachrichten". The list of one organisation with a wider reach: one
  list over every active organisation of a person, the newest post first,
  each row naming its organisation, drawn by the row and the lane of the first screen. Guards:
  `spec/requests/all_conversations_spec.rb` and
  `spec/services/conversations/across_organisations_spec.rb` (both `:ci_guard`),
  `spec/system/all_conversations_spec.rb`.
  * **Whom it exists for:** two or more active organisations (`#require_an_organisation` asks
    `Conversations.organisations_for`). No active organisation: 404, for the page, its lane and
    its refetch alike.
    One organisation: the list of that organisation, with the lane the address named. The row
    "Alle Nachrichten" (sidebar above the organisations, "Mehr" on a phone) stands on the same
    condition.
  * **No tenant and no session.** The page never sets the session's organisation, and `org`
    (the select that narrows the list) is never called `organisation_id`. Everything that names
    no organisation of the list (left, foreign, missing, malformed) is ONE 404, raised, so
    the page of a 404 is drawn.
  * ⚠️ **Everything the address names is asked inside the narrowing** (`#narrowing_unknown?`): the
    lane and a phone's way on are answered before the list is read, so they ask `org` themselves
    (the missing lane, the 404 of the list). Until 2026-12-05 they did not, and a tab narrowed to
    an organisation that had left the list meanwhile opened the form in the one that was left. The
    way to the form keeps the narrowing (`ConversationsHelper#conversation_compose_in_list_path`).
  * ⚠️ **Plain values leave the read** (`Conversations::AcrossOrganisations::Row`: id, title,
    time, people as accounts, the organisation, the unread count, the last message). The views
    run without a tenant, and there even a PRELOADED list of a tenanted model cannot be read from
    its record: Rails builds the reader of a `has_many` through the default scope of its class,
    which asks for the tenant. The row partial therefore asks its conversation only for what
    both a `Conversation` and a `Row` answer.
  * **The lane is the one place with an organisation.** Its frame asks the page's own address;
    the answer is drawn inside the organisation the person reads the conversation in
    (`LaneAboveOrganisations#in_lane_organisation`; found by `Conversations::Locate`, then
    through the rule again under that tenant). Everything else is ONE answer,
    the missing lane with status 200: never a 403, a title or the name of an organisation.
  * **The form leaves the frame of the lane** (`data-turbo-frame="_top"`, lane value `above`,
    `InboxLane::LIST_LANES`), like the form of an organisation's list. It posts to the route of
    the organisation chosen in "In"; the answer is a visit of `/conversations?conversation=<id>`
    (plus `org` where the list was narrowed, nothing else the form sent as a list state): the
    first page of the list with the new conversation open. A controller of an organisation cannot
    draw the page above them, so a refusal comes back as a stream that puts the form into the
    lane again (422). ⚠️ Until 2026-12-05 the form stayed in the frame: a start from the second
    page left the list there without the new row, and the frame, once told to advance the
    history, pushed its own address with every row opened afterwards (Turbo keeps a frame's
    action). "In" is chosen only where the page says so (one organisation, or the list narrowed
    to one), never guessed.
  * **The open list asks again without a stream**, like the list of an organisation
    (`?live=1`, the list alone, the page's request and not the person's;
    `Rack::Attack::CONVERSATION_LIST_PATH` knows both addresses): when the tab is looked at again,
    after what the reader wrote in the lane and after a read the page booked. No number of the
    navigation says when, above the organisations: there is no count at "Alle Nachrichten", and
    the numbers the sidebar there shows per organisation are right at the next page. A 404 (the
    organisation of a narrowed list is gone) makes the page leave: until 2026-12-05 it kept the
    rows it had, titles and last lines the person may no longer read.
  * **The answer of a read draws the row of the page it was asked from**
    (`ConversationsHelper#conversation_list_above?`, the referrer rule of
    `page_above_organisations?`): above the organisations with its organisation and this page's
    address, never a link into the list of the organisation. ⚠️ **And into that list only.** Both
    lists draw a row under one id, so each list on a page carries a token of its own
    (`conversation_list_scope`, 32 hex digits, new with every page), the read says it back
    (`list_scope`) and the answer names the row inside the list with that token
    (`conversation_list_row_target`). A read that names no list draws no row. Until 2026-12-05
    the answer named the bare id, and one that came after the reader had gone on to the other
    list drew its row there. The other way round: rows that were asked for before a read was
    booked call the conversation unread, so a booked read (`conversation-read:read`) drops the
    list request under way and asks again.
  * **A row names its organisation in its accessible name as well** (`aria-label` of the link):
    two conversations with one title in two organisations are two links.
  * **A phone has no lane.** A row leads to the page of the conversation in its organisation,
    and the "+" exists only where the organisation to write in is clear.
* **The head of an open conversation** (since 2026-12-08): the "···" (a title, the project label,
  mute, archive) and "+ Person" (the participants panel), on the desk, the phone and in the lane of
  the list above the organisations (`ConversationHead`, `Organisations::ConversationParticipantsController`).
  Every door finds the conversation through `policy_scope(Conversation)`: whoever does not take
  part gets the 404, never a 403. The writes are actors that ask `ConversationPolicy` again under
  the conversation row lock (`ChangeConversationHead` for a title and a label,
  `AddConversationParticipant`, `RemoveConversationParticipant`, `MuteConversation`,
  `ArchiveConversation`); a refusal under the lock is the 404 as well, an unexpected error a 500
  without its text. The label is one rule, `Conversations::Label`, for the head and the change: a
  project the reader may see (`ProjectPolicy::Scope`) and that is not archived, or the label there
  is sent back unchanged (an archived one too); a reader who may not see the label leaves it alone.
  * **Adding** offers whom the form of a new conversation offers (`Conversations::Recipients`)
    and says that the person reads everything written so far; the actor looks the id up there again.
  * **Inviting an address** (since 2026-12-15): below the member selection the panel has a form
    of its own, one e-mail address and its own button, drawn where the reader may invite
    (`ConversationInvitationsHelper#conversation_address_invitable?`, which "Erneut einladen" asks
    as well: `ConversationPolicy#invite_guest?`, never in demo mode), with a sentence that an invitation makes a membership and that the person then reads
    everything written so far. It stands beside the form that adds a member, never inside it,
    also where nobody is left to add, and posts to a door of its own
    (`Organisations::ConversationInvitationsController#create`, `Actors::InviteToConversation`;
    "From the participants panel" under "Inviting an address" below).
  * **Removing** ends the participation through `Conversations::EndParticipation`, the one step
    for every way out, the end of a membership included (the read mark folds into `read_by_departed_position`, the row and the mute go,
    the conversation leaves every invitation still pending to the person's address, a system entry
    stays). The creator is never removed and nobody removes themselves. Both hold for the panel
    only: the end of a membership ends every participation of the person, the creator's too.
  * **The participants panel on a page of its own** (without a script, or its address in a tab of
    its own) is an opening as well (`data-conversation-id`, `data-conversation-view`): the answers
    of its forms draw the panel there again. "Schließen" is a link to the conversation.
  * **Mute** is a `NotificationSubscription` in mode `mute` (`Conversation#muted_by?`): a muted
    participant gets no inbox row (`ConversationNotifier`). **Archive** is the person's own
    (`archived_at` on their row): "Alle" leaves it out, "Archiviert" (`?archived=1`) lists it, a
    new message (one's own too) brings it back unless the person muted it; every answer that brings
    a message draws the person's marks and the two items of the "···" again
    (`_own_state_updates`). Taken out by hand or by a new message, the inbox row comes back cut
    by the read mark (`Conversations::RowBackFromArchive`, the cut of a read through
    `Conversations::UnseenPosts`): unread while a message on it is, and a new message joins what
    was unread. Until 2026-12-08 a message brought the row back with itself alone, and what was
    unread before the archive dropped out of the count. A muted
    conversation moves no count, so the open list does not follow its messages until something
    else makes it ask. A refusal without a form to show it at says why below the marks. The token
    API is unchanged.
  * **Taking part again** (added, or by an invitation sent for the conversation) marks the inbox
    row kept from an earlier participation read (`Conversations::ReadLeftRow`); a kept row that was
    archived stays in the archive until the next message brings it back, cut by the new read mark.
    Every way in (added, an accepted invitation, a successor agreed to) is ONE step,
    `Conversations::BeginParticipation` (since 2026-12-12): the system entry, the participant
    row with the read mark at that entry (nothing is unread), the kept inbox row marked read. A
    person who has a row already gets none of it, and the caller decides what that means.
  * Guards: `spec/requests/organisations/conversation_head_spec.rb`,
    `conversation_participants_spec.rb` (both `:ci_guard`), the five actor specs,
    `spec/system/conversation_head_spec.rb`.
* **Nobody else reads it** (since 2026-12-08): ONE owner of the state of a conversation for a
  person, `Conversation#state_for(user)`: `open` (`#somebody_else_for?`: another participant who
  reads, or an invitation whose period runs here, to another address than the one the person signs
  in with), else `alone`. The token API (`state`), the page and the sweep ask it;
  `Actors::PostToConversation` refuses by the same question. There is no third state: whoever is
  asked about reads the conversation, so somebody reads it (next point).
  * **The page**: a frame of its own above the reply field (`_alone`, `dom_id(conversation,
    :alone)`), empty unless alone: whose leaving left the reader alone
    (`Conversation#departure_that_left_alone(user)`: the newest entry of
    `ConversationPost::SystemEvents::AUDIENCE`, when it is one of `LEAVING` there and nothing
    without an entry can have kept the reader company
    after it: no other participant row, no invitation that ran after it), else a line that names
    nobody (a deactivation, an invitation whose period ended: the head still lists a deactivated
    member; an account erased since, as in the mail). ⚠️ In doubt, nobody: a deactivation writes no
    entry, so an older departure named beside it would name the wrong cause, on the page and in the
    mail. Then "Füge jemanden hinzu …" and
    "Person hinzufügen", which asks for the participants panel as "+ Person" does (a stream into
    this opening, the address stays). The reply field drawn for an alone conversation is a
    disabled `fieldset` with the reason in its hint line. `_audience_updates`, `_head_updates`, the answer to an address
    invited from the participants panel and the answer of "Erneut einladen" (a stream
    inside the waiting line's own frame, for the opening the button names) draw the frame again,
    never the field: `conversation-head` reads the frame's `data-alone-state` and switches the
    `fieldset`, so a draft stays. Without a script the field stays as drawn and the actor refuses.
    ⚠️ A deactivation writes no entry and sends no signal: an open page learns it with its next
    full draw or from a refused reply, whose answer locks the field and says the reason once,
    above it (the notice follows with the next full draw, or "+ Person" in the head).
  * **The mail**: `Conversations::AloneSweepJob`, every hour (`config/recurring.yml`, production and
    staging, as the mail sweep). (1) Participant rows whose person has no membership row in the
    organisation (`ConversationLeftovers`) end through `ConversationParticipationRelease.release`,
    under the account lock a removal takes; an erased account ends its rows without an entry.
    (2) The mark of a conversation nobody reads (`frozen_at`, "Nobody reads it" below). (3) A
    marked row (`conversation_participants.alone_notified_at`) whose person is not alone any more loses the
    mark. (4) An unmarked row of somebody who reads the conversation and is alone in it is marked,
    under the conversation row lock, then the row's, `state_for` asked again there
    (`ConversationAloneSpells`, which only narrows in SQL); after the commit ONE mail per person and
    organisation, `ConversationMailer#left_alone`, names the conversations of that run. The job is
    the one writer of `alone_notified_at`: one mail per spell, two runs at once send one, a spell that ends and
    begins again between two runs keeps its mark. Marked without a mail where `MailGate` is shut
    (the answer "never", a mute) or where the person's own removal of the last other one left them
    alone (`#departure_that_left_alone`: an old removal of their own beside a later deactivation
    is no reason to keep the mail back). At most
    `BATCH` rows per step; the mail is up to an hour late.
  * **What the mail says**: a fixed subject that counts and names no conversation (the e-mail log
    keeps it; the mailer is logged with its organisation, `#email_log_organisation`); per
    conversation its name as the list names it, whose leaving left the person alone or that nobody
    reads (the page's rule), how many of the person's messages nobody else read
    (`Conversation#unread_by_others_count`: behind the furthest
    mark of the people who left and of every other row, a deactivated one's included; above zero
    only; a number, never a name), and a link to it; in the recipient's language, with the sender,
    footer and unsubscribe link of the mail about new messages. The mailer reads no conversation:
    the job hands it values.
  * Guards: `spec/models/conversation_spec.rb` ("#state_for", "#departure_that_left_alone"), "a
    conversation nobody else reads" in `spec/requests/organisations/conversations_spec.rb`,
    `spec/system/conversation_alone_spec.rb`,
    `spec/jobs/conversations/alone_sweep_job_spec.rb` and `alone_sweep_job_concurrency_spec.rb`
    (both `:ci_guard`), `spec/mailers/conversation_mailer_spec.rb` (`:ci_guard`).
* **Nobody reads it** (since 2026-12-10): a conversation whose last reader went (removed from the
  organisation, deactivated, or erased with the account) is read by nobody, and that is the read
  rule's answer, not a flag: every door finds a conversation through `Conversation.visible_to`, so
  each answers the 404 of an id that names nothing, to the people who took part, to an account
  admin and to a member with every right on its label; no list, count or inbox row names it. It
  is kept, with its posts and their text: nothing deletes it by itself, no period, no job.
  * **No door asks `frozen_at`.** The column is a mark: since when nobody reads it. A
    deactivation writes nothing, so "since when" could not be worked out later.
    `Conversations::AloneSweepJob` is its one writer (step (2) above, after the leftovers, whose
    end can leave a conversation without a reader): `ConversationFrozenMarks` hands on the
    conversations without the mark that nobody reads and those with the mark that somebody reads
    again (each at most `BATCH`), and `mark!`/`clear!` lock the conversation row and ask
    `#visible_participants` again before they write (`update_columns`: `updated_at` and
    `last_post_at` stay, a mark that stands keeps its time). A running invitation is nobody. Up to
    an hour late both ways, and nobody notices: the mark opens and refuses nothing.
  * **The way back needs no run.** A deactivated participant who is active again reads at once,
    alone (the notice, "Person hinzufügen", the mail of the sweep); somebody who accepts an
    invitation whose period there still runs joins as before. The token API names `state` `open`
    or `alone`, never `frozen`.
  * Guards: `spec/requests/conversation_nobody_reads_spec.rb` (`:ci_guard`, a table of doors and
    people, and the way back), `spec/models/conversation_frozen_marks_spec.rb`, "the mark of a
    conversation nobody reads" in `spec/jobs/conversations/alone_sweep_job_spec.rb`, and
    `alone_sweep_job_concurrency_spec.rb`.
* **Handover** (since 2026-12-09): before a member leaves, the conversations in which they would
  leave at most one person behind are handed over by the member, never read by an admin. No admin
  learns which conversations those are, or how many.
  * **The sentence**: the part "Unterhaltungen" of the membership detail
    (`organisations/memberships/_panel`) and the question before "remove" of an active member
    (`ConversationsHelper#member_remove_question`) say "<name> kann eigene Unterhaltungen nur mit
    aktivem Zugang übergeben.": for every active member alike, without a number, so it tells
    nothing about the member (not in the admin's own panel: it would ask them to ask themselves).
    Of a request the detail shows only that this admin sent one today
    (`Conversations::HandoverRequest.requested_today?`, the writer's fingerprint), never whether
    it was read or the handover done.
  * **"Um Übergabe bitten …"**, in that part of the membership detail, behind a question (`MembershipPolicy#request_handover?`:
    an account admin, another person, an active membership). `POST
    /org/:id/memberships/:membership_id/handover_request`
    (`Organisations::ConversationHandoverRequestsController`) runs
    `Actors::RequestConversationHandover`, which reads no conversation and
    asks the policy again under a lock of the member's row (`FOR SHARE`): the answer is the same
    whether the member takes part in none or in many, and leads back to the list as it stood. It writes one inbox row
    for the member (`system_message`, the organisation as its subject, no project, payload
    `{ 'action' => 'conversation_handover_requested' }`, at most one per admin, member and day by
    the fingerprint) and announces it after the commit (`Notifications::AnnounceRows`). No mail.
  * **The row** has one owner, `Conversations::HandoverRequest` (`.row?`): the words of the row
    (`Inbox::ActivityLine#label`, so the token inbox names it the same) and both target helpers
    ask it. It leads to the handover list, and `open` reads every request of that organisation
    with it.
  * **The handover list** is a mode of the organisation's list, `?handover=1`
    (`ConversationsHelper::HANDOVER_PARAM`, `#conversation_list_handover?`; it wins over
    `archived=1`): `Conversation.short_without(user)` behind the rule, the conversations in which
    fewer than two OTHER participants read now (a running invitation is nobody yet; the person's
    archive and the mark `frozen_at` are not asked). The head shows the crumb "Übergabe in
    <organisation>" and one sentence in the place of the tabs; each row ends with "Übergeben …";
    the empty list says so. A row opens the conversation in the lane with the participants panel
    open (the lane's frame asks with `people=1`, `#show` draws the panel with the page through
    `ConversationHead#participants_panel_locals`; a phone's row leads to the page with the same
    parameter). Once somebody is added, the answer's `X-Conversation-Changed` makes the list ask
    its own address again, mode included, and the row goes once two other people read the
    conversation (`Conversation::HANDOVER_COMPANY`; one who was alone in it adds two). The way in: the row above, and
    "Übergabe vorbereiten" in the "···" of the list's head. Nobody but the person sees their list.
    Not above the organisations: a handover is one organisation's.
  * Guards: `spec/requests/organisations/membership_handover_spec.rb`,
    `spec/services/notifications/handover_request_row_spec.rb` (every surface of the row),
    `spec/services/actors/request_conversation_handover_spec.rb` and
    `request_conversation_handover_concurrency_spec.rb` (two connections: a deactivation waits for the
    request; all `:ci_guard`), "the handover
    list" in `spec/requests/organisations/conversations_spec.rb`, `.short_without` in
    `spec/models/conversation_spec.rb`, `spec/system/conversation_handover_spec.rb`.
  * **A successor, proposed and agreed to** (since 2026-12-09): an account admin may name
    somebody for the conversations in which a person is alone; the person alone decides, and the
    admin learns nothing of the conversations, not a count and not an outcome (an admin who names
    themselves joins where somebody agrees, as any newcomer does).
    * **The admin's door**: "Nachfolge vorschlagen …" in the "···" of the members page's head,
      for an account admin (`ConversationSuccessorProposalPolicy#create?`), leads to a page below
      the list (`Organisations::ConversationSuccessionsController`). It offers the candidates,
      `Conversations::SuccessorCandidates`: active
      members whose role takes a seat (`ConversationSuccessions.candidates_in`, the one place of
      that rule; never a guest). Sending it enqueues `Conversations::SuccessorProposalJob` and
      answers at once with the members page and "weitergegeben": the same statements, the same
      answer for no conversation and for five. Per person, 20 an hour (Rack::Attack
      `conversation_successions/user`, the POST alone). Guards:
      `spec/requests/conversation_successor_admin_answers_spec.rb`,
      `spec/requests/conversation_succession_throttle_spec.rb` (both `:ci_guard`).
    * **The job** asks the candidate and the proposer (still an account admin) again,
      reads the rows of the people who read and are alone (`ConversationAloneSpells.alone`, the
      SQL of the hourly sweep) and writes per row, in a transaction of its own,
      `ConversationSuccessions.propose!`: the conversation, the participant row, the open
      proposal locked in that order, the person asked again there. Left out: a conversation in
      which the candidate has a row, one in which this candidate was declined, one whose open
      proposal names them already and still stands (`#standing?`). A conversation holds ONE open
      proposal (`decision` empty, a partial unique index); a new one replaces another candidate's,
      or the same candidate's that does not stand any more (its proposer left), and mails again.
      ⚠️ The bucket counts per admin, not per person who gets the mail: proposals of two
      candidates in turn replace each other, and each run mails again. After the commits ONE mail
      per person (`ConversationMailer#successor_proposed`: a subject that names no conversation,
      the conversations as the list names them, who proposes whom), none where
      `Conversations::MailGate` is shut; the proposal stands all the same. A proposal is no post:
      no live signal, an open page shows it at its next draw. Guard:
      `spec/jobs/conversations/successor_proposal_job_spec.rb` (`:ci_guard`).
    * **The row in the notice** above the reply field (`_alone`), while the reader is alone and
      the proposal stands (`Conversation#successor_proposal_for`: the open one, its candidate may
      still join, its proposer is an active member): who proposes whom, that the candidate then
      reads the whole history, "Zustimmen" and "Ablehnen"
      (`Organisations::ConversationSuccessorProposalsController`, `policy_scope(Conversation)`:
      the 404 for an admin who takes no part and for the proposer).
      `Actors::DecideConversationSuccessor` asks under the conversation row lock
      `ConversationPolicy#decide_successor?` (reads it and is alone), and whether the proposal is
      still the one drawn. Accept: what "+ Person" does, with the entry
      `successor_joined` (`user` who agreed, `subject_user` the candidate, `second_user` who
      proposed: "Cleo ist dabei · vorgeschlagen von Paula, zugestimmt von Ada", one of
      `ConversationPost::SystemEvents::AUDIENCE`) and the live signal after the commit. Decline: the row is
      decided, nothing else; it stays, so the same candidate is not proposed there again. Any new
      participant row, by any way in, ends the open proposals of its conversation
      (`ConversationParticipant`, `ConversationSuccessorProposal.end_open!`).
    * **The table** (`conversation_successor_proposals`) goes with its organisation, its
      conversation and its candidate; who proposed and who decided are emptied with their account.
      It is a fifth model of the guard above, and the personal data export leaves it out.
    * Guards: `spec/requests/organisations/conversation_successor_proposals_spec.rb`,
      `spec/services/actors/decide_conversation_successor_concurrency_spec.rb` (two connections;
      both `:ci_guard`), `decide_conversation_successor_spec.rb`, `#successor_proposal_for` in
      `spec/models/conversation_spec.rb`, `spec/models/conversation_successor_proposal_spec.rb`,
      `spec/system/conversation_successor_spec.rb`.
* **Deleting a conversation** (since 2026-12-10): "Unterhaltung löschen", the last row of the "···"
  of the head, red and below a line (`more-menu__danger`, `more-menu__divider`), drawn where
  `ConversationPolicy#destroy?` says yes (`ConversationHead::Head#deletable`, asked again by every
  answer that draws the head): the creator while they read it, and once the creator is no active
  member of the organisation (removed or deactivated), every reader, a guest too. Nobody else: no
  account admin who takes no part, no operator, no job, no token (the token API deletes nothing).
  * **The door**: `DELETE /org/:organisation_id/conversations/:id`
    (`Organisations::ConversationsController#destroy`): the conversation through
    `policy_scope(Conversation)`, then `Actors::DestroyConversation`, which locks the row
    (`FOR NO KEY UPDATE`) and asks `destroy?` there again. A refusal (a reader who may not delete,
    a participation that ended meanwhile, a second delete) is the 404 of an id that names nothing,
    never a 403; an unexpected error is a 500 without its text. The item asks first
    (`views.confirm.delete_conversation`) and leaves every frame (`data-turbo-frame="_top"`). The
    answer (303) is the list of the organisation, or `/conversations` narrowed as it was where the
    delete came from the lane above the organisations (`#after_delete_path`, the referrer rule of
    `page_above_organisations?`), never the archive or the handover list, with the line
    "Unterhaltung gelöscht.".
  * **The one delete path is the model's `destroy`**, and its one caller is the actor (guard
    `spec/architecture/conversation_delete_path_guard_spec.rb`: under `app/` and `lib/`, outside
    `app/models`, a `destroy`, `destroy!` or `delete` of a conversation, one or many, stands once in
    `Actors::DestroyConversation` and nowhere else; it reads names, not types). What goes: the
    posts with their rich text and the translations kept at them (in statements of their own,
    `Conversation#delete_posts`, whatever their number), the files of the messages before
    their posts ("The files of a message" below), the participant rows (read
    marks, archive, mail clocks), the mutes, the successor proposals, the links to invitations, a
    pending invitation sent for this conversation alone (`Invitation.delete_left_by_conversations!`,
    the rule `Conversations::EndParticipation` uses as well: one that another conversation still
    holds and an accepted one stay; `SKIP LOCKED`, never waited for), and the in-app rows about it
    (an `after_destroy` locks them and deletes those without a mail log, as `ProjectDeletionJob`
    does). What stays: an e-mail row with its log (ids only, hidden by `Notification.readable`),
    the accounts, the memberships (a guest's too) and the project of the label.
  * **Nothing else happens**: no activity, no outbox event, no mail, no live signal, and for a
    conversation without files no entry in the register of deletions and no job (each file of
    a message writes one entry there and enqueues the purge of its blob). Nobody is told: an open page of another
    participant leaves at its next question (a reply, a read, the tab looked at again), each
    answered with the 404; the lists drop the row at their next refetch; a mail about new
    messages still on its way does not leave (its job is discarded, `EmailDeliveryJob` asks the
    read rule). An admin is not told; the members page lists one pending invitation less where a
    guest invitation was sent for this conversation alone (it goes with it, above).
    ⚠️ Two mails queued before the delete still leave: `ConversationMailer#left_alone` and
    `#successor_proposed` are handed plain values (the title, the link) and read no conversation
    when they are sent. Their recipient was alone in it, in practice the person who deleted it,
    and the link answers the 404.
  * ⚠️ A writer that waited for the row of a conversation deleted meanwhile raises the
    `RecordNotFound` of its `lock!`: in a request the 404, in a job or in production an actor's
    unexpected error.
  * Guards: `spec/requests/organisations/conversation_destroy_spec.rb`,
    `spec/services/actors/destroy_conversation_spec.rb` and `destroy_conversation_concurrency_spec.rb`
    (two connections; all `:ci_guard`), "what a delete takes and what it keeps" in
    `spec/models/conversation_spec.rb`, `spec/system/conversation_delete_spec.rb`.
* **The files of a message** (since 2026-12-12): a message can carry files, one row per file
  (`ConversationPostFile`, table `conversation_post_files`: its post, its `position` 1 to n and
  the attachment `file`), written with the message; a row keeps its post and its position, and
  an update that replaces its file or takes it away is not saved. ⚠️ A file leaves with its row,
  through `destroy`. `file.purge` and `file.detach` delete the attachment past the model: the
  row stays without a file, the counters stay, and the deletion register gets no entry. Never
  call them on a row.
  A reader of the message sees its files, opens and downloads them (below). The two web forms
  send them, and the sender alone takes one back (both below). The mail about new messages names
  them, and the token API lists and hands them out (both below, since 2026-12-13 API 1.29.0)
  and, since API 1.30.0, takes them with a new message (multipart `files[]`). No token takes a
  file back, and MCP shows none.
  * **A message has a text or at least one file** (`ConversationPost`). A text of blanks alone
    is no text. A message of files alone has no rich text record and no plain text mirror, as
    a system entry has none; a system entry takes no file. `files_count` is the number of files the
    message still has, `withdrawn_files_count` the number taken back; a reader shows each as it
    stands and never subtracts one from the other. Only a withdrawal writes the second (below).
    Both are rules of the message, which the writers go through: a row created by itself for a
    post that is saved is asked neither (no writer does that).
  * **Whoever reads the message reads its files**: the rows are read through their post,
    `ConversationPost.visible_to(user).with_files` (the rows with attachment and blob in a fixed
    number of statements). The model is the sixth of the guard above: no reader outside the
    models names it past the rule or preloads `conversation_post_files` itself. The row is held
    to the organisation of its post, also where no tenant is set.
  * **Four addresses hand a file out, and no other** (since 2026-12-13, all GET; a DELETE on the
    page's file address takes a file back, "Taking a file back" below; no token route takes one): for a page
    `/org/:organisation_id/conversations/:conversation_id/posts/:post_id/files/:id` (the file)
    and the same with `/preview` (a small picture of an image)
    (`Organisations::ConversationPostFilesController`), and for a token
    `/api/v1/conversations/:conversation_id/posts/:post_id/files/:id` and its `/preview`
    (`Api::V1::ConversationPostFilesController`, "Conversations over a token" below). Each
    request walks the whole chain:
    `policy_scope(Conversation)`, the message through `ConversationPost.visible_to` inside it,
    the row through the message, `ConversationPostFilePolicy#show?`. Everything else is the 404
    of a file that does not exist: somebody who does not take part, an account admin, a
    deactivated member (never the way to the organisation picker), an id from another message,
    a file whose bytes are gone. The addresses are plain ids: no name, no signature, no key of
    the storage, the same at every draw. The files of a message are not among the kinds of
    `FileDownloadsController` and get no address of Active Storage anywhere.
    * `ConversationPostFilePolicy` is read by the guard above like `ConversationPolicy`
      (`RULE_FILES`). `destroy?` (whoever sent the file, while they read the conversation) is
      asked by the DELETE door and again by its actor under the lock.
    * **The streaming is shared with `FileDownloadsController`** (`FileStreaming`): the stream, a
      byte range, the sign-in asked in the streaming thread, one 404. It decides nothing about
      rights. What the two controllers of the four addresses share on top of it is
      `ConversationFileDelivery` (the stored bytes, the validator, `WholeFile`, `no-store` for an
      answer without a file): one rule for the cache and the length, whoever asks. A type Rails does not serve inline (HTML, SVG) is a download there, whatever type
      the sender named.
    * ⚠️ **The sign-in is asked before the language** (`prepend_before_action :authenticate_user!`):
      choosing the language loads the user, and a session that timed out is thrown right there,
      in a thread without a catch for it.
    * ⚠️ **The browser asks before every use** (`private, max-age=0, must-revalidate` and a strong
      `ETag`). A 304 saves the bytes, never the question. On purpose there is no time in which a
      copy may be shown without asking, as the images of the documentation have: a participation
      that ended would not end there. The right is asked first and the bytes have to be there, so
      a 304 is never the answer for a file that is closed or gone. An answer of the door without
      a file (a 404, a 416, an error before the first byte) is `no-store`; the way to the login is
      Devise's. What a browser or a person saved before is out of reach.
    * ⚠️ **A whole file is sent with its length, and an answer that ends before it breaks the
      connection off** (`WholeFile`, `ConversationFileDelivery`, over HTTP/1.1 and 1.0 alike; a part, the
      206, goes as the old file proxy sends it). Rails drops
      the length of a streamed answer and ends a failed one like a complete one: a browser would
      keep half a file and have it confirmed by its validator from then on. `If-Range` is asked
      for the same reason: a part of another file than this one is answered with the whole file.
      ⚠️ Request specs ask like HTTP/1.0. What a browser is sent (the length, `nosniff`, how an
      answer ends) is asked through the web server ("in a thread of its own").
    * **A preview is the page's request, not the person's**: it writes no session, so it moves
      neither its clock nor anything a later answer put there, and no `last_seen_at`. It counts
      in `requests/ip` like every request.
  * **The small picture** (`ConversationPostFile#picture?`, `#preview_blob`,
    `ConversationPostFile::Preview`): one fixed size, made at the first request for it and kept,
    for what Active Storage calls variable; a PDF, a video and an SVG have none (404 at
    `/preview`, a line with an icon on the page). `MediaLimits` holds as for every variant: an
    image over a ceiling answers with the placeholder, and its original stays open; so does an
    image of any kind that stops the decoder behind a good header.
    ⚠️ **Never `blob.variant(...)` for a file of a message.** Rails names a variant after its
    original, and a variant is a file of its own with an entry of its own in the deletion
    register, under `ActiveStorage::VariantRecord`, which `NAMELESS_RECORD_TYPES` does not know:
    the name of the file would stand there. `Preview` names the made file `preview.<ext>`.
  * **Where they show**: `conversations/_files`, below the text in the order of `position`, an
    image as a tile of a fixed size (`loading="lazy"`), everything else as a line with icon, name
    and size. The block is `dom_id(post, :files)` and stands outside the text, so a translation
    leaves it alone. Files taken back are a sentence with their number, never a name.
    `Conversations::Timeline.call(files: true)` brings the rows; the pages of the web and the
    token API say so, nothing else.
    ⚠️ The page reads no bytes and makes no variant (`variant_links_decode_nothing_spec.rb`).
  * **In both lists** the last line is the text; without one it says how many files the message
    has ("1 Datei"), or that they were taken back ("Datei entfernt"), never a file name. The two
    counters travel with the last message (`newest_messages`, `Conversations::LastMessages::Line`):
    no file row is read for a list.
  * **The two writers take `files:`** (`Actors::PostToConversation`, `Actors::StartConversation`;
    a list, empty by default). An entry is an uploaded file of a request (by its class, never by
    the methods it answers: a look-alike would name its own size) or
    `{ io:, filename:, content_type: }`. A string (it would be a signed blob id), a blob,
    anything else, a value that is no list, and a name or a type that cannot be stored (a NUL
    byte, no name, bytes that are no text) refuse the whole message as `invalid_file`, before
    anything is looked up. Then `FileUploads::Batch` (context `conversation_post`: 20 files, the
    file limit; one over refuses all). A reply then refuses neither a text nor a file as
    `blank_body` (and a text it cannot take as `invalid_body`), before anything is stored and so
    before the lock: an empty reply is answered `blank_body` also where a reply with a text
    would be `forbidden` or `alone`. Every door finds the conversation through the read rule
    first, so that answer tells nobody whether they take part. A new conversation says
    `blank_body` only through the writer of its first message, after its own lookups (there is
    no file then, so nothing was copied), and `invalid_body` there after the copy: the bytes go
    again.
    ⚠️ An empty string in the list is `invalid_file` as well, where `Batch` alone would drop it:
    a door that takes the files of a form field removes the empty entry of that field itself.
  * **The two web forms send files** (since 2026-12-13): the reply field (`post[files][]`) and
    the form that starts a conversation (`conversation[files][]`), in the request of the text,
    read by `ConversationMessageFiles#message_files` (a list of uploaded files and nothing else:
    any other value is handed on as an entry the writer refuses, so the whole message is
    `invalid_file`). A message of files alone is sent like a text (the button, Enter on the
    desk). The "+" at the left edge of the text field and the list of what was chosen are
    `message_files_controller.js` with its rules in `lib/message_file_selection.js` (picks add
    up, a drop and a pasted picture join, a cross takes one out, the limits of the server are
    checked before anything is sent). A chosen picture the browser draws (`PREVIEW_TYPES`)
    shows as a small tile of itself through an object URL of the page's own memory, revoked
    when it leaves the list; nothing is sent for it (`img-src` allows `blob:`).
    The "+" stands beside a text of one line and below a text of several, which then takes
    the whole width (`message-files-box--stacked`; for the reply field
    `neo_chat_composer_controller#syncStacked` decides, measured in the one-line layout so it
    never flips back and forth; the form that starts a conversation is always stacked).
    * **A refused message keeps its files in the page**: the "+" carries a key, new with
      every form drawn, the form sends it back (`message_files_key`), and the answer to a refusal
      draws the "+" with that key (`Current.kept_message_files`,
      `ConversationsHelper#message_files_key`), so the page keeps the field it holds, with its
      files. Without a script the answer asks to choose the files again. A message that was sent,
      a draft thrown away and a change of "In" (another organisation) leave no file chosen.
    * ⚠️ **A file name stands in no flash and no log line**: the refusal of a no-script answer
      names no file, and the key `files` is filtered from the parameter log
      (`config/initializers/filter_parameter_logging.rb`).
    * A form sends once: a second submit while the first is on its way, and a key held down,
      send nothing more.
    Guards: `spec/requests/organisations/conversation_message_files_spec.rb` (`:ci_guard`),
    `spec/system/conversation_message_files_spec.rb`,
    `spec/javascript/lib/message_file_selection.test.js`.
  * **Taking a file back** (since 2026-12-13): beside each file of one's own message stands a
    link (`AttachmentsHelper#conversation_file_withdraw_link`, a bin icon; with a mouse it shows
    on the file or with the keyboard in it, on a touch screen always) that asks first and sends
    `DELETE /org/:organisation_id/conversations/:conversation_id/posts/:post_id/files/:id` with
    the opening of the page (`conversation_view`).
    * **The sender alone, while they read the conversation, and at any time later**
      (`ConversationPostFilePolicy#destroy?`): not whoever started the conversation, not another
      participant, not an account admin. The door finds the file as its GET does and asks
      `destroy?`; every refusal is the 404 of a file that does not exist, never a 403.
    * `Actors::WithdrawConversationPostFile` locks the conversation row and asks `show?` there
      (`ConversationWrite#under_conversation_lock`), reads the message and the row again inside
      that conversation, locks the row, asks `destroy?` again, destroys the row through the model
      (its purge job and the register entry without a name, as for a deleted conversation) and
      moves both counters in one statement. A withdrawal that waited for another one finds the
      file gone (`file_gone`), one that waited for the end of the participation is refused
      (`forbidden`): both are the 404. The message stays, its text and its other files too, also
      when its last file goes and it had no text: it then shows only the sentence.
    * **Nobody is told**: no system entry, no notification, no live signal, no mail. The answer
      draws the files of that message again in the opening that asked
      (`conversation_stream_target`), nothing else of the page: the reply field and its draft
      stay. Another open page keeps its tile until it is drawn again; its addresses answer the
      404 from the moment of the commit. What was downloaded before stays where it is.
    * `conversation_file_withdraw_controller.js` keeps three things of Turbo away from the link:
      it takes no click while any form of the page sends (Turbo stops a submission in flight
      before it asks the question, so a click cancelled a reply that uploaded, also on "no"),
      none while its own DELETE runs (the link is no submitter Turbo can disable), and it draws
      no refusing answer (the 404 of a file another tab took back would replace the page and its
      draft; the link leaves instead).
    Guards: `spec/requests/organisations/conversation_post_file_withdrawal_spec.rb`,
    `spec/services/actors/withdraw_conversation_post_file_concurrency_spec.rb` (two
    connections; both `:ci_guard`), `spec/services/actors/withdraw_conversation_post_file_spec.rb`,
    `spec/system/conversation_file_withdraw_spec.rb` (two browsers),
    `spec/javascript/controllers/conversation_file_withdraw_controller.test.js`.
  * ⚠️ **The bytes are stored before the first lock** (`Conversations::MessageFiles`, the one
    step of both writers). Active Storage copies a file after the commit of its record: a
    storage that takes nothing then would answer a written message as "not sent", which nothing
    after the commit of a conversation write may do. So each file becomes a blob whose bytes
    are on the storage before the conversation row is locked (the row is never held while bytes
    travel), and the rows attach blobs, for which nothing is copied later. A new conversation
    stores them before its own first lock and hands what was stored to the writer of the first
    message, which copies nothing again.
    * **A write that does not commit leaves nothing**: the blob rows are written in the
      writer's transaction, and the removal of the bytes is registered with that transaction
      before each copy (`after_rollback`). A refusal under the lock (`forbidden`, `alone`), a
      model that refuses, an error behind the message and a conversation deleted meanwhile all
      end without a message, a file row, an attachment, a blob or bytes.
    * **A storage that takes no bytes refuses the message** (`files_not_stored`), and so does
      an entry whose io cannot be read while it is copied. The report holds the error of the storage (on a disk its
      path and the key of a file that is removed again), never a file name. A bug in the copy
      stays an unexpected error of the writer.
    * **The size an entry names is not trusted**: an io is read once into a temporary file, at
      most one byte over the limit, and weighed again by what was read (an io that cannot go
      back, a pipe, from where it stands); under that stands `AttachedFileLimit` in the model.
    * ⚠️ **The stored type is the sender's word for bytes without a signature.** Active Storage
      reads the type from the bytes where they carry one (a picture, a PDF); plain text, HTML or
      a script keep the type that was named, then the one their name ends in. A door that
      serves a file must not decide by the stored type how a browser shows it.
    * **Each blob is analysed before the commit**, so Active Storage has no job to enqueue in
      its hook after it. A file that cannot be analysed counts as analysed.
    * What the step remembers goes with its transaction: used again after a rollback it copies
      again, and an io that was read then and cannot go back (a pipe, an object that only reads)
      refuses. The files a message was written with are no entries of a second message: the
      writer says so to the step (`written!`), and both writers refuse it then as `invalid_file`.
      That word goes with the transaction it is said in, a savepoint too, with a file or without.
    * ⚠️ Not covered: a process that dies between the copy and the commit leaves bytes no row
      names, and so does a rollback in which a model's own `after_rollback` hook raises (Rails
      runs those first). A caller that holds a transaction of its own around a writer and commits it after
      a refusal keeps blobs without an attachment (`UnattachedBlobPurgeJob` takes them after
      its grace period). On an object storage the analysis reads a picture, a film or a sound
      back from it once. An entry is held to what a request or a careful caller hands over, not
      to everything code can build: an uploaded file put together around an io of its own is
      weighed by what that io says, and an io that cannot say its size (a closed file), or a name
      in a binary encoding on a file over the limit, raises as unexpected where the entries are
      weighed.
  * **Deleting**: `Conversation#delete_posts` destroys the file rows of its messages through
    the model, in batches, before it deletes the posts in one statement. Neither foreign key of
    the table cascades: a delete of posts that skips their files is refused by the database,
    where a cascade would drop the row and leave attachment, blob and bytes behind. The blob
    goes with its purge job, which the row enqueues itself after the commit (`dependent: false`
    at the attachment): a queue that takes nothing is reported, never raised, so a conversation
    that is gone is answered as deleted, and `UnattachedBlobPurgeJob` takes the blob later.
  * **The deletion register holds such a file without its name**
    (`AttachmentDeletionRecorder::NAMELESS_RECORD_TYPES`, the one place of that list): the
    organisation, the size, the type, the storage key and the time, and an empty name. The
    register is read in the admin area, which shows no word of a conversation; its page says
    "nicht erfasst" there. `AttachmentDeletionRecord` takes the empty name for these carriers
    alone; no name at all is never valid.
  * **The personal data export** names `files_count` beside the date of a message a person
    wrote: a number, no file and no file name.
  * Guards: `spec/models/conversation_post_file_spec.rb`, "the files of a message" in
    `spec/models/conversation_post_spec.rb`, `spec/services/actors/conversation_message_files_spec.rb`
    (both writers, the real disk storage) and `conversation_message_files_concurrency_spec.rb`
    (two connections, a real commit and a real rollback), `spec/services/conversations/message_files_spec.rb`,
    `spec/services/actors/destroy_conversation_files_spec.rb`,
    `spec/policies/conversation_post_file_policy_spec.rb`,
    `spec/requests/organisations/conversation_post_files_spec.rb` (who reads a file, the session,
    ranges, the cache), `conversation_post_file_preview_spec.rb` (the picture, the ceilings, the
    register after a delete), `conversation_files_display_spec.rb`,
    `spec/system/conversation_files_spec.rb`,
    `spec/requests/admin/deletion_register_nameless_entries_spec.rb` (all `:ci_guard`), the cases
    of the nameless carrier in `spec/services/attachment_deletion_recorder_spec.rb` and
    `spec/models/attachment_deletion_record_spec.rb`.
* **The writers** are called by those two controllers and `Organisations::ConversationParticipantsController`
  (the participants panel of the head) and by nothing else: no mail, no token door.
  The end of a membership deletes participant rows and writes their system entries through the one
  step out (`ConversationParticipationRelease`, above), in the membership's own callbacks, and
  `Conversations::AloneSweepJob` takes the same step for rows whose membership is gone and is the
  one writer of `alone_notified_at` (above).
  One more door writes a participant row and a system entry: accepting an invitation sent for a
  conversation (`Actors::AcceptInvitation` through `Conversations::JoinByInvitation`, since
  2026-12-07, P8a). The person joins as a guest (`Role.guest_for`: not billable, no right, never
  the default role), or keeps their membership and role if they were an active member; a
  deactivated member is refused. For a signed-in invitee, acceptance takes the account lock shared with membership removal
  exclusively, then locks the invitation, membership and target conversations in order. Removal
  revokes pending conversation invitations to the member’s address.
  The rows of `conversation_invitations` name no person and open nothing: reading stays the
  participant row. Guards: `spec/requests/conversation_invitation_spec.rb` (every door of an
  invitation, `:ci_guard`), `spec/services/actors/accept_invitation_conversations_spec.rb`.
  And one more: the consent to a proposed successor (`Actors::DecideConversationSuccessor`,
  through `Organisations::ConversationSuccessorProposalsController`, "A successor, proposed and
  agreed to" above), which writes the row and the entry as "+ Person" does. And the delete
  (`Actors::DestroyConversation`, "Deleting a conversation" above), which takes the conversation
  and what hangs on it. And the withdrawal of a file (`Actors::WithdrawConversationPostFile`,
  through `Organisations::ConversationPostFilesController`, "Taking a file back" above), which
  takes one file row of a message and moves its counters. And an address invited from the
  participants panel (`Actors::InviteToConversation`, through
  `Organisations::ConversationInvitationsController#create`, "Inviting an address" below), which
  writes an invitation and its link to the conversation and nothing of the conversation itself:
  no participant row and no system entry.
  * **What the actors of a conversation share** is `Actors::ConversationWrite` (a module they
    include, since 2026-12-12): `under_conversation_lock(question)` takes the row lock and asks
    `ConversationPolicy` that question under it, `signal_open_pages(position)` sends the live
    signal after the commit, `refuse!(code)` words a refusal. A new actor that writes into a
    conversation includes it and writes neither step out. The names of the system entries are
    `ConversationPost::SystemEvents` (each key, and the groups `PEOPLE`, `AUDIENCE`, `LEAVING`);
    no file holds a key as a value of its own.
  * **A guest's side** (since 2026-12-08): a member whose role is the guest role (`Role#guest?`)
    starts at the list of the conversations
    (`Organisations::BriefingsController#show`, carrying the assistant panel's parameters). A guest
    given the times keeps the overview, as the sidebar offers its row then; a member whose role
    grants nothing else keeps it too. The sidebar of an organisation opens for every signed-in member and each row keeps
    its own gate, so a guest sees the inbox and the conversations; without a project the person
    reads or may create there is no projects section. A participant whose role takes no seat in
    the conversation's organisation is named "(Gast)" in a row of a list, its last line and the
    head of the conversation (`ConversationGuestsHelper`: one read per page over the viewer's
    active organisations, so above the organisations the mark follows each row's organisation).
    The author of a post is named as before. It marks people the page names already and opens
    nothing. Guard: `spec/requests/conversation_guest_side_spec.rb` (`:ci_guard`).
  * **Lock order** in every write of a conversation: the conversation row
    (`lock!('FOR NO KEY UPDATE')`), then participant rows, then the open successor proposal (a
    write of a proposal, its decision), then notification rows. A delete keeps that order (the
    dependents of the model, then the rows about it in an `after_destroy`) and never waits for
    an invitation row after the conversation (`SKIP LOCKED`). Guards:
    `spec/services/actors/conversation_post_concurrency_spec.rb`,
    `conversation_read_concurrency_spec.rb` and `destroy_conversation_concurrency_spec.rb` (two
    connections, `:ci_guard`). An invitation row
    comes before the conversation row wherever a write touches both: the acceptance, an
    invitation by address (with a new conversation, or from the participants panel of one that
    exists) and its resend (which locks no conversation). An invitation by address
    holds each address of the organisation first (a transaction advisory lock, in the order of
    the addresses), so two writes that name one address make one invitation. Guards: "the lock
    order" in `spec/services/conversations/guest_invitation_spec.rb`,
    `guest_invitation_concurrency_spec.rb` (two connections: two starts of one address, a resend
    beside an acceptance; `:ci_guard`),
    `spec/services/actors/invite_to_conversation_concurrency_spec.rb` (two connections: the
    inviter removed or the conversation deleted beside an invitation from the panel, one address
    into two conversations and twice into one, an invitation beside an acceptance and beside a
    withdrawal that commits first; `:ci_guard`).
    ⚠️ One writer has it the other way round: a withdrawal on the members page deletes the rows
    that link an invitation before the invitation row (`Invitation`, `dependent: :delete_all`).
    Beside a write that links that invitation to the same conversation again (the participants
    panel, "Erneut einladen"), PostgreSQL ends one of the two with a deadlock: nothing is
    half-written, the request that lost answers 500 and goes through when it is sent again.
  * **Inviting an address** (since 2026-12-08): "An" of the form that starts a conversation
    is a people field (`Neo::PeopleFieldComponent`, `neo-people-field`: the chosen as chips in
    the field, the list of `Conversations::Recipients` below it once the field has the focus,
    narrowed in the browser by what is typed) that takes addresses (`conversation[invite_emails][]`): a full address that
    matches nobody listed is offered as the last row of that list, "… einladen, als Gast, ohne
    Projekte", and becomes a dashed chip, and a sentence above "Senden" says that an invitation
    makes a membership.
    `Conversations::GuestInvitation.call(conversation:, emails:, current_user:) { ... }` does the
    write inside the caller's transaction (it raises outside one): before the block it holds the
    addresses and takes and locks the redeemable `conversation_only` guest invitation an address
    already has in the organisation (else creates one with `Role.guest_for`); the block saves and
    locks the conversation; after it come the link rows, and the mail of each NEW invitation after
    the outermost commit, through `Conversations::InvitationMails`, which reports a mail that
    cannot be queued and never turns the written conversation into "not sent". The participants
    panel of a conversation that exists calls it the same way ("From the participants panel"
    below). The inviter's own addresses
    (login and shown) are never invited, in the form or on the server, and nobody sends an
    invitation to their own address again ("Erneut einladen" is not offered to them and sends
    nothing: `GuestInvitation.own_address?`).
    * **One invitation an address can accept per organisation, a period per conversation.** A
      redeemable guest invitation is linked to every conversation that invites the address while
      it runs (one acceptance, one mail). Its period runs per conversation
      (`conversation_invitations.sent_at`, `ConversationInvitation#expires_at`, `#running?`):
      linked to a new conversation, it runs there from now like a new one (no mail; the
      invitation's own `sent_at` moves along, so its token works while one period runs). The
      acceptance joins the conversations whose period ran at that moment
      (`Conversations::JoinByInvitation`, `ConversationInvitation.running_at`), the moment it
      checked the invitation under its lock and stamps as `accepted_at` (one moment,
      `Invitation#out_of_date?(at:)`: making an account takes time). So nothing done
      in one conversation lengthens the invitation into another, and the line of one tells
      nothing of another. A conversation whose period had ended when the invitation was accepted
      elsewhere keeps waiting (`Conversation#waiting_invitations`). A deleted conversation takes
      its row along, so the invitation's own `sent_at` can outlast every period left: its token
      counts as expired once none runs (`Invitation#acceptable?`, asked by the sign-up form with
      a token and by the acceptance, which refuses it with the join's sentence
      `flash.accept_invitations.invalid_invitation`). A write takes its moment once it holds the
      addresses, and moves an invitation's `sent_at` only forward (`GREATEST`), so neither a write
      that waited there nor one on a server with a slower clock sets it back behind another
      write's row.
    * **"Erneut einladen" renews one conversation** (`Actors::ResendConversationInvitation`,
      `GuestInvitation.call(..., renewing: row)`): under the lock of the address and of the
      invitation, the row is read again (`Conversation#waiting_invitations`: one accepted while its
      period here ran waits for nobody and sends nothing), and gets the invitation the address can
      accept in the organisation (another conversation invited it since: that one replaces the
      row), else its own invitation, its period here starting again (one accepted elsewhere
      meanwhile, or whose role an admin changed on the members page: a new guest invitation; the
      mail says "as a guest"). The mail goes in every case. The
      members page lists, edits and withdraws such an invitation, and does not send it again
      (`InvitationPolicy#resend?`): a new period from there would bring the address into no
      conversation.
    * **From the participants panel of a conversation that exists** (since 2026-12-15): the
      address form of the panel behind "+ Person" ("The head of an open conversation" above)
      sends one address to `POST /org/:organisation_id/conversations/:conversation_id/invitations`
      (`Organisations::ConversationInvitationsController#create`): the conversation through
      `policy_scope(Conversation)`, then `Actors::InviteToConversation`, which calls
      `GuestInvitation` with that address and in its block locks the conversation row and asks
      `ConversationPolicy#invite_guest?` there again. The order is the service's: the address,
      the invitation rows, the conversation row, the link row.
      * **Whoever may not is answered the 404, never a 403**: somebody who does not read the
        conversation, and a reader who may not invite (a guest, a role without a seat; the
        panel drew no form for them), also when the right or the conversation went while the
        write waited for the lock. Every other refusal is a 422 with the reason at the field
        and the address as it was typed: no address, a text that is none (held to the shape
        of an address before a statement names it, so a NUL byte is refused like it), what
        the service refuses (a custom role that holds the name of the guest role; demo mode,
        where no form is drawn), and the inviter's own address
        (`services.actors.conversations.own_address`), which the form of a new conversation
        drops without a word and this one names, since the person typed it.
      * **An address has one line in a conversation.** The actor reads the row that waits for
        the address here (`Conversation#waiting_invitations`). One whose period runs under the
        guest invitation the address can accept goes the way of a new address: the period
        starts again, no second mail, the row stays its first inviter's. Every other row goes
        the way of "Erneut einladen" (`renewing:`), which reads it again under the locks: an
        expired one is sent again, with its mail; one that runs under an invitation an admin
        gave another role stays as it is, as it still brings the address in. A row that is
        gone once its locks are held (its invitation withdrawn meanwhile) was sent nothing:
        the address is invited as one without a row. ⚠️ That is a second call of the
        service, behind the conversation row: it asks again for the address and the
        invitation rows the first call holds, and would wait there only for an invitation
        an admin gave the guest role back between the two calls. Under all locks another
        waiting row of the address here is deleted (`#keep_one_row`).
      * **Nothing else is written**: no participant row, no system entry, no live signal, no
        notification, no activity. Other open pages show the line at their next draw.
      * **The answer** is a stream into the opening that asked (`conversation_view`,
        `conversation_participants/invitation.turbo_stream.erb`): the panel with its field
        empty and the address just typed named once, the waiting line, and the notice of
        somebody left alone, which an invitation that runs ends (`conversation-head` opens the
        reply field by that frame). Never the reply field, so a draft stays. A refusal draws
        the panel alone. Without a script an invitation leads back to the conversation (303,
        a flash that names no address) and a refusal is the panel on its page (422).
      * **The answer is the same for every address**: the door looks no account, no membership
        and no participant up by it. An address nobody has, one of an account outside the
        organisation, the address a member shows, the login address a member hides, the
        address of somebody who takes part already and one another conversation invited get
        one status and one body, and nobody joins before accepting.
    * **Per person, 20 an hour** (Rack::Attack `conversation_invitations/user`): a start that
      names addresses, every POST to the door of the participants panel and "Erneut einladen"
      count, in one bucket; a start mails up to `MAX_ADDRESSES` addresses nobody has
      confirmed, each of the other two one. Guard:
      `spec/requests/conversation_invitation_throttle_spec.rb`.
    * **Only a person whose role takes a seat invites** (`ConversationPolicy#invite_guest?`: an
      active membership with a billable role, in the organisation of the request; a participant
      for a conversation that exists). Never a guest, never in demo mode.
    * **The answer is the same for every address**: nothing is looked up by address, nobody
      joins before accepting, and the address of a listed person is offered as that person, by
      the address they show (`User#shown_email`), never a hidden login address.
    * **The mail names the inviter and the organisation, nothing of the conversation**
      (`InvitationMailer`, `params[:inviter]`, the guest variant of subject and intro).
    * **The door of a token never invites**: its controller names no addresses, and
      `Actors::StartConversation` reads them for `origin: 'web'` alone.
    * **Waiting**: a conversation with an invitation whose period runs there is not alone (a
      reply is allowed, `Conversation#awaiting_invitation?`; one question for the actor and for
      the `state` a token reads, `Conversation#somebody_else_for?`, where an invitation to the
      address the writer signs in with, `User#login_email_address`, is nobody else; one to their
      contact address is, as whoever accepts it makes an account of their own). Its status line (`_waiting`, a frame
      of its own, `Conversation#waiting_invitations_in_order`: in the order they were sent for
      this conversation, then by address) says until when the period here runs, or that it
      ended, with "Erneut einladen" (`POST .../conversations/:id/invitations/:id/resend`).
      The end of the period is named in the reader's own zone, on the page and in the answer of
      that door alike (`ReaderTimeZone` in `Organisations::ConversationInvitationsController`
      too: a new answer that draws the line includes it).
      ⚠️ **The address stands only for the person who invited it** (the row's `added_by`, kept
      when somebody else sends it again); every other participant reads whose invitation it is.
      An address that turned into a name with the acceptance would tie a login address its owner
      hides to that owner. That door answers the line as it
      stands to every reader of the conversation, whether or not it sent anything (a guest, an
      invitation accepted meanwhile), and the 404 of the conversation to everybody else. An
      acceptance draws the line again on an open page, with its system entry
      (`_audience_updates`).
    Guards: `spec/requests/organisations/conversation_guest_invitations_spec.rb`,
    `spec/services/conversations/guest_invitation_spec.rb`,
    `spec/requests/conversation_invitation_throttle_spec.rb` (all `:ci_guard`),
    `spec/system/conversation_guest_invitation_spec.rb`, `invite_guest?` in
    `spec/policies/conversation_policy_spec.rb`. For the participants panel:
    `spec/requests/organisations/conversation_address_invitations_spec.rb`,
    `spec/services/actors/invite_to_conversation_spec.rb` and
    `invite_to_conversation_concurrency_spec.rb` (all `:ci_guard`),
    `spec/system/conversation_address_invitation_spec.rb` (two browsers).
  * **A post notifies through `Notifications::ConversationNotifier`**, inside the post's
    transaction: ONE in-app row per recipient and conversation (`conversation_posted`, recipients
    `visible_participants` without the author), folded while unread (`RowEvents.fold!`), brought
    back once read (`RowEvents.reopen!`), and once archived as the read mark leaves it
    (`Conversations::RowBackFromArchive`), with the post folded in. The row names no project (a label, never a
    right) and holds no text: post ids and actor ids only. The partial unique index
    `index_notifications_one_unread_conversation_row` states the rule in the schema.
  * ⚠️ **Nothing after the commit turns a written message into "not sent".** The rows that are new
    to their reader are announced after the commit by `Notifications::AnnounceRows`, and the open
    pages by `Conversations::LiveSignal`. Both report a failed transport and never raise it, and
    neither keeps the other from being sent. A bug is no transport: `LiveSignal` raises a signal
    it cannot draw, and `AnnounceRows` raises anything but a lost database or queue connection
    outside production (`config.x.actors.reraise_unexpected`, as an actor does) and reports it in
    production. Until 2026-11-30 it swallowed every error, and no spec could see a broken banner. Until 2026-11-30 the row broadcasts ran bare in the actor:
    one that raised (the queue database away for a moment) came back as an unexpected error
    after the commit, the reply was answered "not sent" with its text kept, the author sent it
    again, and the live signal behind it never ran. A started conversation failed the same way.
    A new step after the commit of a conversation write does the same, in a service: an actor
    does not rescue `StandardError` itself.
  * **The order of a conversation's posts is `position`**, never a time (since 2026-11-30): 1, 2, 3
    in each conversation, taken when a post is created from the counter on the conversation row
    (`Conversation.take_post_position!`, `conversations.last_post_position`; unique per conversation
    in the schema). Taking one updates the conversation row and so holds its lock until the
    transaction ends: positions are handed out in the order the posts COMMIT, without a gap, also
    for a writer that forgot the lock. A reader who was shown position n has seen everything up to n
    that will ever exist, and a post that arrives later is behind every read mark booked before it.
    `created_at` could not promise that: two posts of one instant were one post to a mark, and a
    post stamped by a slower clock stood before a mark that had passed it. ONE order for writing,
    listing, paging and reading up to a post: `ConversationPost.in_order`, `.after_position`,
    `.before_position` and nothing else (`created_at` is the time a post shows).
    * The read mark of a participant is `last_read_position` (0: nothing). `last_read_at` is
      ignored by the model and dropped by a later migration.
    * Pages are `Conversations::Timeline` (`before:` / `after:` a position, never a page number): a
      post that arrives while somebody pages moves no boundary.
    * ⚠️ The newest post leads its inbox row whatever its clock says
      (`ConversationNotifier#leading_time`): `RowEvents.fold!` lets an event lead only when it is
      not earlier than the one before, and a row that kept naming the older post as its last would
      be read by a read up to that post.
    * Guards: `spec/models/conversation_post_spec.rb` ("the position"),
      `spec/services/conversations/timeline_spec.rb`, "messages the clock cannot tell apart" in
      `mark_conversation_read_spec.rb`, the two concurrency specs (equal and earlier stamps, a writer
      without the lock), `spec/migrations/add_position_to_conversation_posts_spec.rb`.
  * **A read goes only as far as what was shown** (`RowEvents.read_up_to!`): with later messages
    of others on it (later in the order above, behind the read mark after it moved), the row stays
    unread and counts those (messages only, never one's own, only the
    `post_ids` that actually notified this recipient, excluding membership gaps). A read that names
    an older message than one already read puts nothing back among the unread. Partial reads keep
    only the remaining IDs and query their metadata without loading post bodies or models.
    Writing reads nothing by itself: a reply reads only up to the message its
    caller names as shown (`seen_up_to:`). Opening a conversation row through its own address
    (`NotificationsController#open`, `#show`) leaves it unread: that address shows no message.
    `#open` leads to the conversation, and the conversation's page books
    the read of what it showed.
  * **A conversation row leaves the lists of the notifications**
    (since 2026-12-04, N4 of the notifications plan): a conversation stands under "Nachrichten"
    with a count of its own, and its inbox row would be the same message twice. ONE owner says
    which rows those are, `Inbox::ListedElsewhere`; it decides where a row is LISTED, never who
    reads it. Both inbox lists (through `Inbox::MasterListPresenter.narrow`), their counts and
    bundles, "mark all read" and "archive all" without ids, the `/inbox` banner
    (`InboxQuery.stamp`), the banner of a new row (`BroadcastService#broadcast_creation`), the
    briefing and the overview widgets ask it. Unchanged on purpose: `Notification.readable`,
    `.inbox_unread`, `User#unread_notifications_count` (the switcher, the level rows, the cockpit
    count both) and the token inbox (REST and MCP list and count conversation rows; since API
    1.18 a REST client leaves them out with `listed_elsewhere=exclude`). Details: map
    of `app/services/notifications/`.
  * **An old inbox address of a conversation leads to the list of the conversations**: the
    address of a row (`open`, `show`) and the lane addresses `?notification=<row of one>`,
    `?conversation=<id>` and `?new=conversation` on both inboxes (`InboxLane#messages_door`,
    `#messages_door_to`), for a full page only. From `/inbox` the door leads to the list above the
    organisations (`/conversations`, since 2026-12-05) for a person with several active
    organisations, with the lane the address named and nothing of the inbox's list state; with one
    organisation, to the list of that organisation as before
    (`AllInboxesController#messages_door_in`, `#compose_door`). A frame is never redirected: it gets the missing
    lane. An id the person does not read is answered like one that names nothing. Neither inbox
    head has "+ Nachricht" any more; the list of the conversations has that action. Nothing names
    an inbox row by its conversation (`Conversations::RowFacts` is gone).
  * **A surface that still shows such a row names it by its event**, never by the conversation's
    title: the cockpit, the broadcast card, the token inbox, the mail of a row and the inbox
    search. The preferences page leaves the type out
    (`Notifications::Constants::PREFERENCE_HIDDEN_EVENT_TYPES`). One mail is no such surface:
    the mail about new messages (`NotificationMailer#conversation_posts`, written by
    `Conversations::MailJob`) goes to one participant, who reads the conversation when the row is
    written and again before it leaves, and carries the messages themselves. It names the
    conversation by its title; its mail log keeps neither (`Notifications::DeliveryRules`).
    ⚠️ **It names the files of each message, in their order, as they stand when it is drawn**
    (since 2026-12-13, `ConversationPost#shown_files`, `notification_mailer/_conversation_post_files`):
    the names and their number in the HTML and the text part, never an attachment, a picture
    or an address of a file; a file taken back before the delivery or before a retry is a
    number there (`withdrawn_files`). Nothing keeps a name: the row holds post ids, the job the
    row, the log no body. A delivery that fails for such a mail (`keeps_content?` false) keeps
    only the class of the error, in the log row, the warning line and what the job raises
    (`EmailDeliveryJob#failure_detail`, `#raise_failure`: an SMTP answer can quote an address
    or a line of the mail; `retry_on` still counts per rule). ⚠️ Not covered: Rails' own lines
    of ActionMailer, the failed delivery with its error text at info level and the whole mail at
    debug level; production logs from warn (`RAILS_LOG_LEVEL`), so neither is written there
    unless an operator lowers it. Guard:
    `spec/jobs/conversations/mail_files_delivery_spec.rb` (`:ci_guard`).
    Whether it goes at all is `Conversations::MailGate` (the person's answer and a stop after
    failed deliveries, a muted conversation), asked where a clock starts, where the
    job writes and, through `DeliveryRules`, where `EmailDeliveryJob` sends, so a retry and the
    admin's resend keep to it too. `DeliveryRules` also lets the mail leave only while one of the
    messages it carries is unread (`Conversation#unread_among?`): a row that reaches the job late
    tells nothing new once they were read. What an enqueue after a commit can lose (a clock
    without its job, a row that never reached `EmailDeliveryJob`) `Conversations::MailSweepJob`
    picks up every ten minutes (`config/recurring.yml`). Two runs of `EmailDeliveryJob` for one
    row (the sweep's and a first one still in a slow queue) send once: each claims the delivery
    under the row's lock (`EmailDeliveryJob#claim_delivery`), and a run that finds the other's
    mail on its way (a log `sent` without `sent_at`) leaves the row to it, so a send that fails
    is still retried. Guards:
    `spec/jobs/conversations/mail_job_spec.rb`, `mail_sweep_job_spec.rb`,
    `spec/jobs/email_delivery_job_concurrency_spec.rb`.
  * **The markup of a list holds no id and no address of a conversation**: a row links to its own
    address (the lane, `?notification=<row id>`, or its full view `open`), never to a conversation
    (a branch on `notifiable_type == 'Conversation'`). `Inbox::LaneKind` knows a row by its TYPE
    (`TYPED`, never `notification.notifiable`); no lane opens a conversation any more, the kind is
    still asked for the head that a tab open before the change redraws, until the kinds of the
    lane are tidied up. Every inbox row carries a kind icon (`Inbox::RowKind`). Guards:
    `spec/services/inbox/listed_elsewhere_spec.rb`, `spec/requests/inbox_without_conversation_rows_spec.rb`,
    `spec/requests/inbox_lane_kinds_spec.rb`, `spec/requests/all_inboxes_lane_spec.rb`,
    `spec/services/conversations/locate_spec.rb`, `spec/system/inbox_conversations_spec.rb`,
    `spec/system/messages_end_to_end_spec.rb`.
  * **Who gets the row is the read rule of the conversation** (since 2026-11-30):
    `Notification.readable` has a term of its own for `notifiable_type` `Conversation`
    (`Conversation.visible_to`, in the organisation that is named) and lets such a row pass no other
    term, whatever it names. So somebody who left, a deactivated member, an account admin who does
    not take part and a member with every right on the labelled project get no row: not in a list,
    not in a count, not behind a kept id or link, and a deleted conversation takes its rows out of
    sight. Derived, never stored: taking part again brings the row back. A token limited to some
    projects reads no row about a conversation (a conversation belongs to no project). Every
    reader of notifications goes through `.readable`, so a new one is covered; it belongs in the
    table of `spec/services/notifications/conversation_row_access_spec.rb` all the same.
    ⚠️ Nothing redraws a badge when a participation ends: the count is right at the next read.
  * **The token inbox names the event and nothing of the conversation**
    (`Notifications::Serializer`): `notifiable` is type and id with a nil title, no `project`, no
    `ticket`; the payload holds ids. Guard: `spec/requests/api/conversation_notifications_spec.rb`
    reads the whole body of REST and MCP for the title, a word of the message and the label.
  * **A project label comes from the row, never from its subject**: `Notification#label_project`
    (the row's own project, nil for a conversation). The broadcast card, the classic list item and
    the mail head reached `notifiable.project` until 2026-11-30, which for a conversation is the
    label a participant may have no right on. A new surface that names a project asks that method.
  * **Conversations over a token** (API 1.18.0, 2026-12-06): `Api::V1::ConversationsController`
    (list above the organisations, one conversation, `read`) and
    `Api::V1::ConversationPostsController` (a page of posts, a new message). Both open a
    conversation through `ConversationsController::Door#with_conversation`: `Conversations::Locate`
    within the reach of the token, then `policy_scope(Conversation)` under its tenant.
    ⚠️ The reach is the organisation **with
    every project** (`PersonalAccessToken::Reach#every_project?`): a conversation belongs to no
    project, the rule of `Notification.readable` for its rows. ⚠️ **The reach narrows where the
    organisations are found, never afterwards**: the door hands it on as `reach:`
    (`Conversations.organisations_for`, `Conversations::AcrossOrganisations`,
    `Conversations::Locate`), and there it is a condition of the statement
    (`Organisation.reached_with_every_project`). Until 2026-12-06 the door loaded every
    organisation of the owner and dropped the others in Ruby, and
    the lookup went through every active one: the answers were right, the reads were not the
    token's. The pages hand in no reach and read as before. Every refusal is the one 404; neither
    controller answers 403 `forbidden` (an actor's `forbidden` is the 404 too), only
    BaseController's `read_only`, before any lookup. Reads go through the readers of the web
    (`Conversations::AcrossOrganisations`, `LastMessages`, `Timeline`), writes through its
    actors with `origin: 'token'`; the JSON is `Api::V1::ConversationsSerializer`, which reads
    no table. ⚠️ `AcrossOrganisations` reads one organisation or all of the reach: a choice of
    several among them (several named) is read per organisation and merged in the
    controller (`merged_listing`), and a read without `org` is the answer only when it read
    exactly the chosen organisations; an organisation that left in between is a 404 only
    for a request that named it, a request that named none chooses again. ⚠️ A message twice
    cannot be taken back, and the key store writes before it remembers:
    `one_request_per_key` holds one transaction around the key lookup, the write and the
    storing, with a transaction advisory lock on token and key as its first statement, so
    requests of one key run one after the other and the message commits with its key or
    not at all. Declared before `idempotent :create`. Inside it the actor's own transaction
    is a part of the outer one: an answer that is no success rolls back there. A replayed
    `read` carries the counts of its first answer. No
    conversation is started over a token, and MCP has no tool for conversations.
    **The files of a message over a token** (API 1.29.0, 2026-12-13, capabilities
    `conversations.file`, `conversations.file_preview`): every post names `files` (id,
    `filename`, `content_type`, `byte_size`, `preview`, which is `picture?`; no address, no key,
    no blob id) in their order and `withdrawn_files`, a number; `last_message.files_count` on the
    list and on one conversation (no file row is read for a list). The list makes no picture.
    `GET /api/v1/conversations/:conversation_id/posts/:post_id/files/:id` and its `/preview`
    open a file through the door above and the chain of the page, asked again at every read; a
    read-only token reads. A missing, foreign, closed or withdrawn file, a file without bytes
    and a preview of what has none answer one JSON 404 `{"error":"not_found","code":"not_found"}`
    (`no-store`, no `Content-Type` of the file), never a redirect or a signed address. API
    1.30.0 takes multipart `files[]` on a start and a reply (`conversations.upload`) and on a
    ticket comment (`posts.upload`, text required), read by `Api::V1::PostUploads`: uploaded
    files of the request and nothing else (a signed blob id or a JSON object is a 400). Only
    the page takes a file back. The `Idempotency-Key` fingerprint names each file by name,
    type, size and SHA-256, never by its temporary path. ⚠️ An answer stored for an
    `Idempotency-Key` before 1.29 is replayed as it was, without the new fields. Guards:
    `spec/requests/api/v1/conversation_post_files_spec.rb`, `conversation_posts_files_spec.rb`
    (both `:ci_guard`), `spec/requests/conversation_files_end_to_end_spec.rb` (`:ci_guard`: the
    web forms, the mail, the page and the token against each other, sending and taking back).
    The guards of the conversations over a token:
    `spec/requests/api/v1/conversations_spec.rb` (also which organisations a request loaded
    and searched, `spec/support/organisation_loads.rb`), `conversation_posts_spec.rb`,
    `conversation_posts_concurrency_spec.rb`, "the reach of a token" in
    `spec/services/conversations/across_organisations_spec.rb` and `locate_spec.rb`.

### The microphone button: a voice goes to one service, named before, and is kept nowhere

**Binding** (guards, all `:ci_guard`: `spec/channels/dictation_channel_spec.rb`,
`spec/channels/application_cable/connection_messages_spec.rb`,
`spec/services/dictations/{session,incoming_audio,slots}_spec.rb`,
`spec/services/lalabase/llm/factory_speech_spec.rb`, `spec/services/lalabase/speech/protocols_spec.rb`,
`spec/models/ai_package_admits_spec.rb`, `spec/policies/dictation_policy_spec.rb`, `spec/system/dictation_spec.rb`):

Since 2026-12-17 a person can speak into a field, and the words appear at the caret while they do:
the reply field and the form of a conversation, a comment, the description of a ticket, the
assistant. The way is browser, `DictationChannel`, one thread per dictation in the same process
(`Dictations::Session`), the live speech recognition of the organisation (`Lalabase::Speech`), and
back.

* **The browser never speaks to the service**, and no key of one reaches a page. The channel
  answers the one page that spoke: no stream, no broadcast.
* **Nothing is kept.** The audio passes through memory. No record names a dictation but the usage
  row (who, how long, which model), and no log line holds audio or a word. ⚠️ Action Cable logs a
  message in four places: `pcm` is a filtered key, the channel answers past `#transmit`, every action
  rescues, and `ApplicationCable::Connection` drops a message whose socket or subscription is gone.
  An error of the service is logged by its code or class, never by its text.
* **The page names the service before the first word** and sends its key back when a dictation
  starts (`recipient`). Where another service would listen by then, the start is refused
  (`recipient_changed`). Who listens is `Factory.speech_recipient` and nothing else.
* **An organisation whose chat runs on its own key is heard on that key or not at all**, never by
  a credential of the operator as a quiet way around. On a package, only a speech credential that
  keeps what the package says about the data (`AiPackage#admits?`). On the operator's credential
  of the provider it chose (`ai_provider`), never one less European than that chat credential, by
  seat or by processing (`Factory#keeps_chat_choice?`, reason `speech_outside_choice`). Never in
  the public demo.
* **Every limit stands on the server** (constants of `Dictations::Session`, `Slots`,
  `IncomingAudio`): ten minutes, a minute without a word, fifteen seconds without a sound, two at
  once per person, 25 per process, and audio that arrives faster than time passes. A request limit
  does not see a cable connection.
* **The form waits for the last words**: "Senden" and "Übersetzen" end the dictation first
  (`neo-translate:before`). The page says "speak" once the first sound is there, not once the
  microphone is open: nothing is heard in between, and those words would be lost.
* ⚠️ The server sends reason CODES; the sentences stand in the markup
  (`Neo::Dictation::PanelComponent::ENDINGS`, `components.dictation.endings.*`). A new reason is a
  sentence in both languages (guard: `spec/components/neo/dictation/panel_component_spec.rb`).
* **A new place** gets the controller `neo-dictation` on its form, the field as its target, and
  the three components `Neo::Dictation::{Control,Panel,Source}Component`.
* ⚠️ No spec speaks to a real service: `FakeSpeechService` answers on this machine in the protocol
  as it is documented.

### A meeting write locks through `Meeting#lock_in_project!`

**Binding** (guard spec: `spec/architecture/meeting_lock_guard_spec.rb`; runs through the
directory entry `spec/architecture/` in the CI guard list):

A meeting can move into another project (`Actors::MoveMeeting`, under the meeting's row lock).
A write that was authorized against a project takes the same lock through
`meeting.lock_in_project!(authorized_project_id)` and treats `false` as "the meeting is gone
from this project": refuse, or answer as if it were not found.

* The guard refuses a bare lock on a meeting (`@meeting.lock!`, `Meeting.lock`,
  `project.meetings.lock`) anywhere outside `app/models/meeting.rb`. Its allow list names two
  actors that lock and then authorize again, under the lock, in the project the meeting is in
  now (`AcceptTicketSuggestion`, `StartTicketSuggestionRun`). It only shrinks, and every entry
  gives its reason.
* In a controller the lock is `with_meeting_in_project { ... }` (`MeetingInProject`): the
  block runs under the lock, a moved meeting answers 404. The guard asks **every write
  action** (each route but GET) of `MeetingsController`, `MeetingTicketLinksController`,
  `MeetingParticipantLinksController` and `MeetingTermCorrectionsController` (K4b) for that call
  or for an actor that locks itself (`LOCKING_ACTORS`). A check per file had
  passed `create_summary`, unlocked next to a delete that locked, until a fourth review round.
  The exception list (`NO_MEETING_YET`, a write before any meeting exists) only shrinks.
* `WRITERS` pins the services that lock: the move, the edit, the analysis publication, the
  booking, the participant link, the term correction (K4b), and the controller helper. Four review rounds of the move found each of these
  writes landing in the old project after a move.
* ⚠️ **Not seen: a write in a service or controller the guard does not name.** Writing a
  meeting's data (its project, links, analyses, bookings) elsewhere means calling the helper
  and adding the file to `WRITERS` or `CONTROLLERS`.
* Lock order: the meeting before a booking, an analysis or a glossary term, never the other way
  round.

### The host never grants access

**Binding** (guard spec: `spec/requests/organisation_hosts_spec.rb`, `:ci_guard`, own entry in
the CI guard list):

An organisation can be shown on a subdomain of its own (`kunde.lalabase.com`), switched on by
`LALABASE_TENANT_DOMAIN` (the instance's own host; organisations sit one label below it).
Which host a request came in on decides only **where** a page is shown, never **whether** the
person may see it. Rights stay the membership and policy checks of every request.

* Never resolve the tenant, a record or a right from `request.host`. The address is typed by
  the visitor (and Rails reads it from `X-Forwarded-Host` when that header is present).
* One owner for "which host shows which organisation": `Organisations::Hosts` (`.call(host:)`,
  `.host_for(organisation)`). The names live in `organisation_subdomains`: a row without
  `held_until` is the current name, a row with it an old name held for the organisation.
  The legacy columns `organisations.subdomain` and `organisations.domain` name no host.
* A full page of organisation X moves to X's host only after `load_tenant_from_session` found
  an active membership in X (`OrganisationHost`). Someone who is not a member gets what they
  got before, on whatever host they asked, and learns no subdomain from a redirect.
* `Lalabase::OrganisationHostGate` answers in front of the controllers: an unknown subdomain
  is 404, an old one redirects GET and HEAD to the current host, and API, MCP, admin,
  webhooks and `/up` exist on the main host only.
* Only the instance admin sets a subdomain (`Actors::AssignOrganisationSubdomain`).
* **A person signs in on the main host only.** Each host keeps a session of its own
  (host-only cookie, `__Host-` under TLS, one name per environment: `Lalabase::SessionCookie`).
  The session reaches an organisation host through the login hand-off
  (`Sessions::HostHandoff`, guard `spec/requests/session_handoff_spec.rb`, `:ci_guard`): a
  single-use token, valid 60 seconds, bound to the host and to the state cookie of the
  browser that began it, so a claim address opened in another browser signs nobody in.
  Devise's failure app starts it on an organisation host (`Lalabase::HandoffFailureApp`);
  `/users` there goes to the main host, signing out stays.
* **Signing out ends every host's session**: `users.session_version` goes into a session at
  sign-in, every request compares it (`config/initializers/session_version.rb`), and
  `Users::SessionsController#destroy` raises it. A new way to sign out has to raise it too.
* ⚠️ A `host:` key in a route helper is the URL's host, not a query parameter: the target
  host of the hand-off travels as `target`.

### What a form uploads is bounded before it is stored

**Binding** (guard specs, all `:ci_guard` with entries of their own in the CI guard list:
`spec/requests/{upload_body_limit,upload_batch,upload_nested_doors,conversation_upload_body_limit}_spec.rb`,
`spec/lib/lalabase/{upload_limits,upload_body_limit}_spec.rb`,
`spec/services/file_uploads/{batch,batch_conversation_post}_spec.rb`,
`spec/models/concerns/attached_file_limit_spec.rb` and
`spec/system/upload_refusal_spec.rb`; `upload_limits_single_owner_spec.rb` through the directory
entry `spec/architecture/`):

Three records carry files people choose in a form: a ticket (`TicketDocument`), a comment
(`PostDocument`) and a document (`DocumentVersion`). Their files travel in the body of the form
and are copied into the storage. `Lalabase::UploadLimits` (`lib/lalabase/upload_limits.rb`)
owns every number: 50 MB per file, 20 files per save of a ticket or a comment, one per document
version, 16 MB for the rest of a form, and from these 116 MB per request (two files at the limit
and the rest). Three layers ask it, each at its own point.

A fourth record carries files since 2026-12-12: a message of a conversation
(`ConversationPostFile`, 20 files per message, context `conversation_post`). The two web forms
of a conversation and the token API (since 1.30.0) send them; their doors are bounded, and
its writers ask the same layers
("The files of a message" in the section of the conversations).

| Layer | When | What it does |
|---|---|---|
| `Lalabase::UploadBodyLimit`, a middleware in front of `Rack::MethodOverride` | before anything parses the body | refuses a body over the limit (413) or without a length (411) at the doors in `DOORS` |
| `FileUploads::Batch.call(context:, files:)` | before anything is written | counts the files of one save and measures each; one too many or too large refuses all of them |
| `AttachedFileLimit`, a concern of the four models | when a record attaches a file | the floor for every writer: a record with a larger file is not saved |

* **The doors** are `create` and `update` of `organisations/tickets` and `organisations/posts`,
  `create`, `update` and `create_version` of `organisations/documents`, and `create` of
  `organisations/conversation_posts` and `organisations/conversations` (a reply and the first
  message of a new conversation), and `create` of `api/v1/conversation_posts`,
  `api/v1/conversations` and `api/v1/posts` (the same over a token, and a ticket comment; their
  refusal is JSON in the `/api/v1` error shape). Their paths come from the
  routes; a name in `DOORS` without a route raises. Every method counts, because a form that
  updates sends POST with `_method=patch`.
* **A refusal stores nothing and says which limit.** `Batch` raises `Refused`, an
  `Actors::ActorError`, and the actor answers it as a failure. A Turbo form keeps its text. The
  middleware runs before the session, so it answers in German and English: a Turbo form gets a
  flash, everything else `public/413.html`.
* ⚠️ **Where a flash is the whole answer, it has to be read.** That is the 413, and a refused
  comment or document. It is drawn with `auto_hide: false` (it stands until it is closed or the
  next form is sent, so it never covers the next answer, and Turbo keeps no copy of it for
  "back"), a long file name breaks inside it so its cross stays in reach, and nothing that
  carries a form lies on top of it: the writing surface of a ticket stands one level below
  `z-toast` (`components/writing_surface.css`). A ticket names the reason inside its form, which
  asks before it closes while it holds something that is not stored
  (`TicketsController#keep_failed_form`). Guard: `spec/system/upload_refusal_spec.rb`.
* **A comment and its files are one transaction** (`PostUpdateService`). A ticket stores its files
  after its own commit (`TicketDocumentSync`, a transaction of its own), so they are checked before
  the ticket is written. A file its model refuses after that answers `:files_not_saved`, "ticket
  saved, but not its files", so nobody creates the ticket a second time; the assignees are synced
  before the files, so only the new files and the removals are missing. A failed save draws the
  form with the assignees, the tags and the files to remove it was sent with
  (`TicketsController#keep_failed_form`).
  ⚠️ A refusal never assigns `tag_list` to a stored ticket: `Taggable#tag_list=` writes at once.
* ⚠️ **A storage that takes no bytes is not a refusal.** As before the limits, Active Storage copies
  the files only after the commit, so this is an unexpected error: the ticket or the comment stays,
  with a row also for a file that never arrived. The ticket's form says that something went wrong,
  the comment is answered as not created.
  The fourth carrier does it the other way round: a message of a conversation stores its bytes
  before it is written (`Conversations::MessageFiles`), so a storage that takes none refuses the
  message and nothing of it is written. A comment written over a token with files
  (`Posts::Comment#save(files:)`, API 1.30.0) takes the same step: its bytes are stored first,
  and a storage that takes none refuses the comment.
* **An entry that is no upload** (`{ io:, filename:, content_type: }`, taken by the writers of a
  conversation message) is measured by `Batch` at the size its io names.
* **Files come in through one field per record**, the one `Batch` stands behind (a new document
  sends its first version nested, and `Actors::SaveDocument` builds that one). The nested
  attributes of a comment take `id` and `_destroy`, an update of a document takes no file. Do not
  permit a file there again: it would slip past `Batch` and miss its processing job.
* **Only the file attached in this save is measured.** A record that holds a larger file from before
  the limits stays editable. Two writers say that their file is no upload of a person
  (`file_origin=`): the codebase import (`:archive_import`) and the rewrite of stored BMP files
  (`:stock`). No request sets it, and an unknown origin raises.
* **A new carrier or a new door** needs each layer: its context in `MAX_FILES_PER_REQUEST`, its
  actions in `DOORS`, `Batch` before the first write, `AttachedFileLimit` in its model, its field
  names in `CARRIER_NAMES` of the single-owner guard. ⚠️ Nothing finds a forgotten door by itself:
  the guard reads numbers and names, not routes.
* **A second number is red**: `upload_limits_single_owner_spec.rb` refuses the byte numbers of the
  owner, written as digits, anywhere else under `app/`, `lib/` and `config/`, and any byte size
  (`50.megabytes` too) or limit constant in a file there that names one of the four carriers (the
  three attachments, and `conversation_post_file(s)` for the message of a conversation, whose
  attachment is called `file`).
  It has no exception list. After a changed number run `script/error_pages` and correct this
  section; the guard does not read it.
* **Every refusal is announced once**: the event `refusal.upload_limits` and one `[UploadLimits]`
  warning line with the layer, the reason and the numbers. Never a file name.
* ⚠️ **Not covered.** Puma has read the body once, into one temporary file, before the middleware
  runs: the limit for that is the web server's (`client_max_body_size`). The count is per save: a
  ticket may hold more files, and nothing bounds what an organisation stores in all. A file sent
  through the direct upload endpoint (`DirectUploadsGuard`, up to the size of a codebase archive) is
  measured when a form names it and stays stored until `UnattachedBlobPurgeJob` removes it.
  Pictures inside a text (`RichTextEmbeds`), profile pictures, contract documents and the codebase
  import have rules of their own; the public demo is stricter (`Lalabase::Demo`).

### An image is measured before it is decoded

**Binding** (guard specs: `spec/config/active_storage_media_limits_spec.rb` and
`spec/requests/active_storage/representation_ceiling_spec.rb`, both `:ci_guard` with entries of
their own in the CI guard list; `image_decode_sites_guard_spec.rb` and
`media_limits_single_owner_spec.rb` through the directory entry `spec/architecture/`):

The bytes of a file do not bound what its decode costs: a flat PNG of 1.5 MB can declare 400
megapixels. So the header of an image is read before any pixel, and a file over a ceiling is
never handed to the image library. `MediaLimits` (`app/models/media_limits.rb`) owns the two
ceilings, `MAX_PIXELS` (64 MP, width times height) and `MAX_DECODED_BYTES` (four bytes a pixel,
so a 16-bit RGBA picture ends at half that canvas), and the one rule that holds a file to them:
`MediaLimits.admit!(path)`, which returns the measurement or raises `MediaLimits::Refused`.

| Where | What it does |
|---|---|
| `MediaLimits::DecodeGate`, in front of `ActiveStorage::Variation#transform` | measures every file a variant is made from: for a request, a `TransformJob`, the warm job of the rich texts, the variant of the picture a previewer made |
| `MediaLimits::RefusalNote`, in front of `#processed` of both variant classes | keeps a measured refusal at the blob (`metadata['lalabase_media']`); the next request reads the note and fetches no file |
| `MediaRefusalResponse`, in `ActiveStorage::Representations::BaseController` | both representation routes answer a refusal with a redirect to a placeholder picture (`no-store`), never with an error page |
| `UserAvatars::CropUpload` | the one decode outside Active Storage (the upload is cropped before it is stored): it reuses the image admitted by `MediaLimits.admit!` to apply EXIF orientation before cropping |

All three are attached to Rails' own classes in `config/initializers/active_storage_media_limits.rb`
(`to_prepare`); the wiring guard reads the classes as they are loaded.

* WebP reads its canvas dimensions from the first 30 bytes before libvips opens it.
  The variant, avatar crop and Active Storage metadata analyzer all use this check.
  Variants use the WebP header for admission and open the image during transformation.
  For HEIF and AVIF, libheif supplies the uncropped dimensions of page zero,
  the page Rails transforms. Both ceilings apply before the decoder crops it.
* The rich-text caption or filename links to the original download, including when both
  display and zoom variants are refused.
* **The note holds what was measured, never a verdict.** Whether it still refuses is asked of
  the ceilings at every read (`RefusalNote.standing`). A raised ceiling serves the picture
  again without anybody clearing a note. A note a client wrote into the metadata of its own
  upload can refuse that upload and can never admit one: the gate measures the bytes whatever
  a note says. A lost note (an analysis writes the whole column) costs one more measurement.
  A change of what a note means raises `RefusalNote::RULE`, and every older note counts as none.
* **Only a measured refusal is noted.** A file no loader reads is refused as `unreadable`,
  fetched again at each request and answered with the same placeholder. That includes an SVG:
  Active Storage switches the loaders libvips calls untrusted off.
* ⚠️ **The note is written past the callbacks of the blob** (`update_columns`, under a row lock,
  merged into the metadata as they stand then). An ordinary update of a blob touches every
  record the file hangs on: a refused picture in a ticket would move the ticket in every list.
* ⚠️ **A page names a variant and makes none.** The decode belongs to the request of the
  picture, where a refusal is the answer of one picture. A template or component that makes a
  variant while the page is built (`.processed`) hands the refusal to the page, and one
  refused picture turns a ticket into an error page. Guard:
  `spec/views/variant_links_decode_nothing_spec.rb` (the attachment tile, a picture in a rich
  text, the profile picture; a new place that draws a variant joins it).
* **A finished variant is served only while no note stands at its blob**: a variant made
  before a ceiling was lowered stays until another size of the same picture is refused.
* **A new decode outside Active Storage** asks `MediaLimits.admit!` first and gets an entry in
  `DECODE_SITES` of `image_decode_sites_guard_spec.rb`, with the way the ceilings reach it.
  The list only shrinks; a file that names `Vips`, `ImageProcessing` or `MiniMagick` without an
  entry is red. A second number is refused by `media_limits_single_owner_spec.rb`.
* **Every new refusal is announced once**: the event `refusal.media_limits` and one
  `[MediaLimits]` warning line with the reason, the numbers, the ceilings and the blob's id,
  key, type and size. Never a file name. A standing note announces nothing.
* ⚠️ **The gate bounds the decode, not the transfer.** A file is fetched from storage once to be
  measured, up to the byte limit of its upload. Not behind the gate: the previewers of PDF and
  video, which call programs of their own (the picture they make passes it like any other),
  and `script/`, which reads files of the repository.

---

## ViewComponent & Design System

### Component Development Patterns
* **Naming**: `Neo[Name]Component` for components, buttons in the `Neo::Buttons::` namespace (e.g. `Neo::Buttons::ButtonComponent`)
* **Stimulus controller**: `neo_[name]_controller.js` (e.g. `neo_button_controller.js`)
* **Hybrid approach**: structure/styling in ViewComponent, interactivity in Stimulus

### Neo Brutalist Design Language
* **Style**: Border-2 black, a hard offset shadow only where you press (see "Shadows" below), bold typography
* **Available components**: Button, Card, Tag, Flash, Modal, Forms
* **Style guide**: development at `/style-guide`, documentation in `docs/design/grundlegendes.md`

### Icons: one set, Bootstrap Icons

**Binding** (guard spec: `spec/architecture/one_icon_set_guard_spec.rb`; runs through the
directory entry `spec/architecture/` in the CI guard list, no allowlist):

| What | How |
|---|---|
| an icon | `<i class="bi bi-..." aria-hidden="true"></i>` |
| a drawing of our own (the plus of the main action, the deadline flag, the view switch, a chevron) | an inline SVG of straight strokes and basic shapes |

* No template, component, helper, script or stylesheet carries an icon pasted from another
  set. Until 2026-09-30 six files carried nine of them (Heroicons, Lucide, the spinner from
  the Tailwind documentation). Each is somebody's work under its own license, and a pasted
  path is not a file the license guard can see.
* The guard is a tripwire, not a proof. It takes a path with arcs or Béziers for a pasted
  icon, because what we draw ourselves has none, and it knows the classes of other icon
  fonts. ⚠️ It does NOT see a pasted icon of straight strokes only (a cross, a check mark, a
  menu), a path held in a constant, an SVG file or a sprite. Those are for the person who
  reads the diff.
* A drawing of our own that really needs a curve (a chart, a gauge) computes its path from
  numbers in code. A curve written out as a literal is what a pasted icon looks like.
* A state with two signs (pinned or not) puts both icons in the markup and lets the
  attribute pick one in CSS (`column_picker.css`, `aria-pressed`). The script flips the
  attribute and repaints nothing.
* The spinner of a button is a ring drawn with a border, in the button's own colour
  (`Neo::Buttons::Base#render_spinner`).
* ⚠️ **An icon that is told to turn names its own box**: `bi bi-arrow-repeat inline-block
  animate-spin`. An `<i>` is an inline box, and a transform does not apply to one. It turns
  only while its parent happens to be a flex or grid container. Two waiting signs stood
  still that way until 2026-09-30 (ticket header, admin mail log); four others turned by
  the luck of their parent. The guard reads class lists in templates and scripts; a list
  put together in Ruby (`NeoInfoTagComponent`) is held by its component spec.
* The cross of a removable tag says what it removes (`components.neo_tag.remove`,
  "Remove %{name}"): a row of chips is a row of buttons.

### Shadows: a hard shadow means "press me"

**Binding** (guard spec: `spec/architecture/shadow_levels_guard_spec.rb`; runs through the
directory entry `spec/architecture/` in the CI guard list):

A hard offset shadow (blur 0) says one thing: you can press this. The rest of a page is flat and
stands apart by tone and edge (rule 5 in `doc/belegungstabelle_oberflaeche.md`, slices in
`doc/schatten_stufen_plan.md`).

| Token | Value | Only for |
|---|---|---|
| `shadow-press` | `2px 2px 0 0 rgb(var(--ink))` | the main action at rest (`Neo::Buttons::Base` PRIMARY) |
| `shadow-press-hover` | `3px 3px 0 0 rgb(var(--ink))` | the main action hovered; pressed, it sinks and loses it |
| `shadow-lift` | `4px 4px 0 0 rgb(var(--ink))` | a card that is wholly a link or a button, while hovered |

* Hard shadows stand in three places only: the main action (also in CSS, as `.mobile-primary`;
  the members page's `.members-invite` became the square "+" on 2026-11-11), a clickable card
  while hovered (flat at rest), and the logo tile
  (`shared/_brand_mark`, its own value, as on the website). Every other button is flat.
* **Written values**: every arbitrary value `shadow-[...]` whose shadow is hard (an offset, no
  blur; any prefix) in `app/views`, `app/components`, `app/javascript`, `app/helpers`,
  `app/services`, comments included. It is read with the classifier of the stylesheets:
  `shadow-[0_-4px_0_0_#14110c]` counts, a ring or `inset` does not. A legacy list holds a count
  per file (68 values in 39 files on 2026-11-20) and only shrinks: a count too high or too low is
  red, so is a file with hits and no entry, or an entry without hits. Not read: `app/views/admin/`
  (its own style guide, decided 2026-06-01) and `app/views/style_guide/` (it shows samples).
* **Inline values**: a hard `box-shadow` literal in the same files (a `style` attribute, a CSS
  string in Ruby, a `boxShadow` string in a script) stands in a second list that only shrinks,
  `INLINE_LEGACY` (4 in 4 files on 2026-11-08, 1 since 2026-12-09: the switch component and its
  controller went; an on/off setting is `NeoCheckboxComponent`, the box of the lists, without a shadow).
  They keep their shadow in the dark theme until a later slice: no attribute rule reaches them.
* **Tokens in their place**: `shadow-press` and `shadow-press-hover` only in
  `app/components/neo/buttons/base.rb`, `shadow-lift` only in the files of `LIFT_USERS` (today
  `NeoCardComponent`), each with its reason. Read in admin and the style guide too: a token's name
  promises its role everywhere. Each token in `config/tailwind.config.js` is drawn from `--ink`.
* **Stylesheets**: a `box-shadow` under `app/assets/stylesheets/` with a hard layer (not `inset`,
  an offset other than 0, blur 0 or none) belongs to a selector of `CSS_HARD`, with its reason
  (10 selectors in 5 files on 2026-11-08). A written hard value in `@apply` counts as a
  declaration of that selector (entry and dark rule); a token in `@apply` is red. A ring
  (`0 0 0 2px ...`) and `inset` do not count. Not read: `landing_tokens.css`, `lp_base.css`,
  `auth.css` (mirrors of the website, held by `auth_styles_guard_spec.rb`), `bootstrap-icons/`.
* ⚠️ **No hard shadow from a class or a stylesheet reaches the dark theme**; the inline list is
  the known rest. Each token has `.dark [class*="shadow-<token>"]` with
  `box-shadow: none !important` in `application.tailwind.css`. Only this form counts
  (`.dark .shadow-lift` never matches `hover:shadow-lift`), and `!important` because at equal
  specificity the hover utility comes later in the build and wins. Each `CSS_HARD` selector has a
  `.dark <selector>` rule in its own file (`!important` where the original has it). The line
  `.dark [class*="shadow-["] { box-shadow: none !important; }` stays: it removes every written
  value, but it does not match a named class.
* ⚠️ The guard does NOT see a shadow built at run time (a class or a style put together from
  parts, a value from a variable or a template expression), soft shadows (`shadow-sm`, another
  plan), or the role of an element: a panel that gets `shadow-lift` is for the reader of the diff.
* Menus, modals and drawers get a soft shadow in a later slice. `shadow-layer` and `shadow-modal`
  do not exist yet: `--ink` is light in the dark theme, and a soft shadow from it would glow.

### Hover only with a mouse

**Binding** (guard spec: `spec/architecture/hover_only_with_a_mouse_guard_spec.rb`; runs through
the directory entry `spec/architecture/` in the CI guard list; the browser half,
`spec/system/hover_on_touch_screens_spec.rb`, has an entry of its own):

A hover style applies only where a pointer can hover: `@media (hover: hover) and (pointer: fine)`.
A touch browser keeps the element a finger tapped in `:hover` until the next tap elsewhere. Until
2026-12-07 a tapped row kept its hover tint and read as selected, and the actions of a time
booking (hidden until `group-hover`) showed only after a tap on their row.

| Where | How |
|---|---|
| a Tailwind class | `hover:`, `group-hover:` as always: `future.hoverOnlyWhenSupported` in `config/tailwind.config.js` writes them under the query (also inside `@apply`) |
| something a mouse finds by hovering | `can-hover:opacity-0 group-hover:opacity-100 focus-within:opacity-100`: hidden only where a pointer can find it, so a touch screen shows it |
| a stylesheet | the rule inside `@media (hover: hover) and (pointer: fine)`; a selector list that also names `:focus-visible` or a state class is split, the hover half inside |
| the touch layout of a stylesheet | `@media not all and (hover: hover) and (pointer: fine)`, exactly where the hover does not apply |

* One query everywhere, also in `hover_reveal.css`. A device with hover and a coarse pointer
  (a tablet with a trackpad) counts as touch. `(hover: none)` or `(pointer: coarse)` alone
  leaves that device with neither layout.
* Not read: the mirrors of the website (`auth.css`, `lp_base.css`, `landing_tokens.css`) and
  Bootstrap Icons. `:not(:hover)` styles the rest of an element and is no hover style. Two rules
  of `@tailwindcss/forms` stay outside the query in the build (a checked box keeps its colour
  on hover); they change nothing.
* ⚠️ A tripwire, not a proof. Not seen: a class list put together at run time; a stylesheet
  that hides something outside the query and shows it on `:hover` inside it (hide inside the
  query, as `hover_reveal.css` does); a hover handled in a script (`mouseenter`).

### CSS Convention: NO `<style>` Blocks in Views
**Binding** (otherwise guard spec `spec/views/no_style_blocks_guard_spec.rb` fails):
* CSS belongs in `app/assets/stylesheets/*`, never in a `<style>` block inside a view:
  * `layout.css` → global column/layout system, list/card interactions
  * `views.css` → page-specific rules (scoped to page anchors, grouped by topic)
  * `components/rich_text_embeds.css` → rich-text display (zoom link, lightbox, placeholders); Lexxy's own stylesheet styles editor and content (`lexxy-content`)
  * `components/*.css` → encapsulated components (reference: `components/custom_select.css`)
  * `style_guide.css` → loaded only in the style-guide layout
* **Only exception**: mailer layouts (`layouts/mailer.html.erb`, `layouts/notification_mailer.html.erb`) — email clients do not load external stylesheets (allowlist in the guard spec).
* **`@apply` works ONLY in `application.tailwind.css`** (build time). In runtime CSS or `<style>` blocks, `@apply` has no effect and is therefore dead code.
* When centralizing generic class names (e.g. SortableJS `.sortable-ghost`), scope them to a page anchor to prevent collisions between page variants.

### Frontend: the application loads nothing from a foreign host

**Binding** (guard spec: `spec/architecture/no_runtime_cdn_guard_spec.rb`; runs through the
directory entry `spec/architecture/` in the CI guard list):

The scripts, stylesheets and fonts of the application, and the markup of its own templates,
are served by the instance. A new frontend dependency is vendored (`vendor/javascript`,
`vendor/assets`, with a notice in `THIRD_PARTY_NOTICES.txt`) or comes from a gem.

The guard asks three questions:

| Question | Where |
|---|---|
| Does a tag, a stylesheet, an import or a request in a script name a foreign address as a literal? | our own files and the vendored ones |
| Does a file carry the address of a public CDN at all? | the same files |
| Both again | the scripts and stylesheets that gems put into the page (Turbo, Stimulus, Action Text, Lexxy), found through the importmap and the stylesheet bundle |

* ⚠️ **A vendored file is not a local file.** Until 2026-09-30 the Markdown editor of the old
  note form sat in `vendor/assets` and fetched a spelling dictionary from jsDelivr and an icon
  font from BootstrapCDN on every full load of that page: both addresses were strings inside
  its minified file, both features on by default. Read a new library for addresses before it
  goes in. The guard reads it again, and reads the gems' files after every update.
* ⚠️ **The content security policy stops none of this.** It runs in report-only mode
  (`config/initializers/content_security_policy.rb`): it logs a violation and lets the request
  through. Do not count on it until that line says `false`.
* **Synced documentation pages load nothing from elsewhere either**, since 2026-11-01.
  The sync copies the images a page shows out of the clone (`Documentation::AssetCollector`) and the file proxy serves them behind the right of
  the documentation; an image that is not served shows as its alt text, one with a foreign
  address becomes a link. Until then every reader of such a page contacted
  raw.githubusercontent.com. Held by `documentation_sync_job_spec` ("names no repository
  host and no address outside the instance").
* ⚠️ Other content is not covered by this guard, and `img-src` still allows any https.
* Not seen either: an address built at run time (a host in a constant, an interpolated string).
* One named exception, `SAMPLES`: the code samples of the style guide are printed as text, and
  one of them shows the forbidden thing on purpose. A comment that quotes a foreign tag or
  address trips the guard like the real thing: describe it in words.
* The list of public CDNs is incomplete by nature. It is there for the case the first question
  cannot see.

### View Convention: NO rails-ujs Options
**Binding** (guard spec: `spec/views/no_rails_ujs_options_guard_spec.rb`, in the CI guard list):

`rails-ujs` is **not loaded** in this app (`config/importmap.rb`: “Not used with Turbo”).
Two common Rails idioms are therefore **silent dead code** — they raise no error;
they simply do nothing:

| ❌ rails-ujs (no effect) | ✅ Turbo | Symptom without the fix |
|---|---|---|
| `link_to path, method: :delete` | `link_to path, data: { turbo_method: :delete }` | Link sends a **GET** → RoutingError for POST/PATCH-only routes, or silent navigation if the route also handles GET |
| `data: { confirm: "..." }` | `data: { turbo_confirm: "..." }` | The confirmation dialog **never appears**; destructive actions execute on the first click |

* For `Neo::Buttons::*` components, use the top-level `confirm:` kwarg instead — the
  component maps it correctly to `turbo_confirm` itself.
* `button_to` may use `method:`: there, it is the documented Rails API and renders an
  actual form. `method:` is a pitfall only with `link_to`.
* The guard has **no allowlist** — it starts at zero. A new exception requires adding an entry
  **and** explaining why UJS semantics are needed in an app without UJS.

### View convention: no form inside a form

**Binding** (guard spec: `spec/architecture/nested_form_guard_spec.rb`; runs through the
directory entry `spec/architecture/` in the CI guard list, no allowlist):

A `button_to`, or a Neo button with `form: { ... }`, is a form of its own. Inside a `form_with`
block it is a form within a form, and what the browser makes of it depends on how the markup
arrives. From a Turbo Stream the inner form survives, Chrome stops its submit event at the
outer form, and Turbo never sees it: no `data-turbo-confirm` question, the browser posts the
form itself. Until 2026-11-13 the delete buttons of the meeting and the note edit forms stood
like that, and one click deleted the record.

| ❌ inside `form_with` | ✅ |
|---|---|
| `Neo::Buttons::ButtonComponent.new(confirm: ..., form: { action: path, method: :delete })` | `Neo::Buttons::ButtonComponent.new(confirm: ..., url: path, data: { turbo_method: :delete })` |
| `button_to path, method: :delete` | the same link, or the button behind the end of the form |

* ⚠️ The guard reads one template at a time. It does NOT see a partial or a component
  rendered inside a form that brings a form of its own. Browser guards:
  `spec/system/note_edit_delete_spec.rb` and "deletes from the lane" in
  `spec/system/meetings_overview_spec.rb` (a "no" must keep the record).

### View Convention: Page Width Only Through the Class
**Binding** (guard spec: `spec/architecture/page_width_guard_spec.rb`; automatically runs through the
`spec/architecture/` directory entry in the CI guard list):

One question determines a page's width: **are users comparing columns vertically, or
reading rows horizontally?** (“Widths” section in `doc/belegungstabelle_oberflaeche.md`)

| Class | When | In code |
|---|---|---|
| Full | Table, Kanban, matrix: comparing columns | no cap |
| Split | List and lane side by side | no cap; an open lane removes every cap |
| Capped | One subject with one value per row | `.width-capped` (620 px), with a symbol or time column `.width-capped--wide` (820 px) |

* Prose in every class: `.width-text` (70ch).
* Values are defined **once** in `layout.css` (`--width-capped`, `--width-capped-wide`,
  `--width-text`). A view names the class, never its own `max-w-*`; new CSS reads the
  variable and does not give the same number a second name.
* The cap sits on the content block, never the shell, and is **never centered**: capped means
  “ends earlier”, not “starts elsewhere”. The page header (title, tabs, title action) remains
  full width.
* Legacy cases are in a guard list that **may only shrink**: a migrated
  page lowers its entry; an entry that is too high also fails.

### View convention: on a phone the page head never repeats the fixed head

**Binding** (guard spec: `spec/system/phone_page_head_spec.rb`, in the mobile step of the
`guards` job; the rule itself: `spec/helpers/mobile_navigation_helper_spec.rb` and
`spec/components/neo_title_box_component_spec.rb`):

Below 1024 px the phone shell's fixed head (`layouts/_mobile_header`) names the page: outside a
project the page's title and the organisation, inside a project the project (it opens the
switcher) and the area tabs. The page head (`NeoTitleBoxComponent`) hides every line the fixed
head already shows and keeps its tools; with nothing left it takes no room.

* **The words are the page's.** The first page head of a request leaves its title and second
  line for the fixed head (`MobileNavigationHelper#mobile_head_echo`, read by
  `#mobile_page_title` and `#mobile_page_line`); `PAGE_TITLE_KEYS` only names a page without a
  page head. A management page therefore says its section up there, as on the desk; the open
  tab or the crumb line names the page.
* **A page head is `NeoTitleBoxComponent`**: directly, through `organisations/shared/_subnav`
  (and `_settings_subnav`, `_times_subnav`) or through `NeoProjectLayoutHeaderComponent`. A page
  below a section outside a project (a management form, the inbox's settings, the form of a
  saved view) keeps the section's head and names itself in the crumb line
  (`organisations/shared/_section_crumb`). A page with a hand-written `<h1>` as its head is not
  covered and shows its title twice on a phone.
* One condition for the shell: `mobile_shell?` puts the body class `mobile-app`, the fixed head
  and the bottom bar on a page together. The CSS rule (`components/mobile_app.css`) hangs on
  `.mobile-app`, so it never hides a line where no fixed head stands.
* ⚠️ Not a page head: the title of a record in a lane or on its own page on a phone (a ticket,
  a note). It names the record, not the page, and stays.
* Until 2026-11-24 the page head stood under the fixed head on nearly every page, often in other
  words (German labels: "Start" over "Übersicht" — "Home" over "Overview";
  "Verwaltung" over "Allgemein" — "Management" over "General"), and five pages had each
  dropped it in a way of their own.

### View Convention: Pages Before Sign-in Share ONE Skeleton

**Binding** (guard spec: `spec/requests/auth_pages_skeleton_spec.rb`; has its own
entry in the CI guard list, where `spec/requests/` is not a directory entry):

Visitors see seven pages before signing in: sign-in, registration,
registration disabled, forgot password, new password, resend confirmation, unlock.
They share one skeleton, and **the skeleton belongs to the `application_auth` layout**, not the view.
A view supplies four things:

| Slot | Content |
|---|---|
| `yield` | Form column: eyebrow text, heading, form |
| `content_for :auth_cross` | The top-right link |
| `content_for :auth_panel` | The dark panel's content |
| `content_for :auth_panel_decorative` | Set when the panel is a diagram (then hidden from screen readers and on phones) |

* The guard has **no exception list**: no view under `app/views/devise/` contains
  `lp-auth-form-col`, `lp-auth-legal` or an `<aside>`. Until 20 September 2026, the skeleton
  had been copied manually three times, and the four missing pages would have made seven copies.
* **`application_sessionless` is NOT the same layout.** It retains admin sign-in
  (own style guide) and an instance's legal pages, and does not load `auth.css`.
* Password fields are **always** rendered by `devise/shared/_password_field` (eye toggle,
  optional strength indicator). Labels live under
  `views.devise.shared.password_field`, not separately per page.
* A new page needs a controller entry in `devise_for` **and** `layout
  'application_auth'`. Without the `devise_for` entry, Devise's own controller runs with the
  default layout and renders the application shell for someone without a session. This is exactly
  how `/users/unlock/new` had appeared since `:lockable` was enabled.

⚠️ **A time limit in the panel comes from configuration, never from text.** “The link is valid for
6 hours” reads `Devise.reset_password_within`; “after 5 failed attempts” reads
`Devise.maximum_attempts`. A typed value survives a changed setting and misleads the
reader; the guard changes the setting and fetches the page again. A sentence that applies only to
certain settings (self-unlocking only with `unlock_strategy` `:time`/`:both`)
belongs behind the matching condition.

⚠️ **No dead ends.** Every page available before sign-in is reachable by clicking from the sign-in page.
Until 20 September 2026, only `devise/shared/_links` linked to confirmation and unlocking,
and **nothing** rendered this partial: both pages were reachable only through the address bar,
while help promised a link “on the sign-in page”. The guard follows
the link and checks the target page.

⚠️ **`aria-hidden` only on a diagram.** The sign-in panel shows fictional
inbox rows and stays hidden. A panel containing the only copy of a fact must be
readable. **The same attribute controls phone display** (since 22 November 2026): there, `auth.css`
hides a decorative panel entirely (`.lp-auth-panel[aria-hidden="true"]`); anyone signing in or
registering sees only the form. A readable panel remains below the form.
If a diagram becomes factual content, remove `auth_panel_decorative`, or nobody on a phone
will read it. On phones, `auth.css` also hides the final step of a step list
(`.lp-auth-step:last-child`) — no fact may appear exclusively there, and a heading
must not count the steps.

### Implementation Example
```erb
<%= render Neo::Buttons::ButtonComponent.new(
  variant: :primary,
  size: :medium,
  icon: "plus-lg",
  interactive: true,
  form: { action: path, method: :post }
) do %>
  Button Text
<% end %>
```

```javascript
// app/javascript/controllers/neo_button_controller.js
export default class extends Controller {
  static values = { confirm: String }
  
  handleClick(event) {
    if (this.confirmValue && !confirm(this.confirmValue)) {
      event.preventDefault()
    }
  }
}
```

---

## Notification System Architecture

### Event-Driven Pattern
1. **OutboxEvent**: Captures model changes via callbacks
2. **FanoutService**: Determines notification recipients  
3. **ScoreCalculator**: Calculates notification priority
4. **Notification**: Final notification with channels (in_app, email, webhook)

### Central Constants System
```ruby
# app/models/concerns/notifications/constants.rb
module Notifications::Constants
  EVENT_TYPE_TICKET_ASSIGNED = 'ticket_assigned'.freeze
  EVENT_TYPE_MAPPING = {
    'ticket.assigned' => EVENT_TYPE_TICKET_ASSIGNED
  }.freeze
end
```

**Thread safety**: Use fully qualified namespaces in background jobs
```ruby
# ✅ Correct in jobs/services
event_type = Notifications::Constants::EVENT_TYPE_MAPPING[key]
```

---

## Critical Bug Fixes

### Forms sent during the session check (17 December 2026)
**Problem**: every page asks for its session as it opens (`session_timeout_controller`,
`GET /session/touch?check=1`), and a form sent before the answer came, or when the last answer was
older than 30 seconds, was cancelled and never sent. Nothing said so: a filter that submits itself
did not filter, a reply stayed in its field, a delete never asked its question. On a fast line the
gap is a few milliseconds; it turned browser examples red at random.

**Fix**: `guardSubmission` HOLDS the form and sends it once the check has passed, by the same
button, through an ordinary `requestSubmit`. The dialog shows only when the check takes longer
than `HOLD_NOTICE_MS`. A session that is over or belongs to another account drops what was held,
and the draft stays. The listener sits on `window`, so every other listener hears a submit once.

**Important**: code that stops an event for a moment has to give it back. Guards:
`spec/javascript/controllers/session_timeout_controller.test.js`, "holds a comment sent while the
session is still being checked" in `spec/system/session_timeout_spec.rb`.

### Turbo URL Object Bug (12 August 2025)
**Problem**: Pagination did not work from detail views and generated `/tickets/undefined` URLs.

**Fix** in `app/javascript/application.js` (the line carries its own comment):
```javascript
// ✅ CORRECT - Turbo expects a URL object
event.detail.url = currentUrl;

// ❌ WRONG - would cause the bug!
// event.detail.url = currentUrl.toString();
```

Keep the URL object on this line: Turbo's internal processing expects one, and `.toString()` brings the bug back.

### Stimulus Controller Index Bug (20 August 2025)
**Problem**: JavaScript Stimulus controller 404 errors in production/staging caused by relative imports.

`app/javascript/controllers/index.js` uses a **custom implementation** with `eagerLoadControllersFrom`.

**Do not:**
- Overwrite the file with explicit controller imports
- Run `rails stimulus:manifest:update` directly (destroys the custom version)
- Revert to relative imports (`from "./controller"`)

**Instead:**
- Retain the custom `eagerLoadControllersFrom` solution
- Use `rails stimulus:manifest:update_safe` for updates
- Follow the documentation in `docs/STIMULUS_CONTROLLER_MANAGEMENT.md`

**Why**: Relative imports bypass importmap resolution → unhashed URLs → 404 errors in production.

### Signed Active Storage URLs in Lists (8 September 2026)
**Problem**: The ticket list sometimes returned 429 “Too many requests” in production.
Every avatar tile loaded its image through `rails_storage_proxy_path`, and the route stamps
expiry (`config.active_storage.urls_expire_in`, 15 minutes) into the signature with millisecond precision.
The same image therefore had a different URL in every row: no browser caching, 53 to 59
Rails requests per list load, and Rack::Attack (`requests/ip`, 300 per 5 minutes,
`/rails/active_storage` included) throttled the list itself.

**Fix**: `Neo::Users::AvatarComponent#picture_url_expires_at` rounds expiry to slots of the
configured length and passes it as `expires_at:`; the link is valid until the end of the
slot after the next one. Guards: `spec/components/neo/users/avatar_component_spec.rb` (slot rule)
and `spec/requests/organisations/tickets_name_display_spec.rb` (four rows, one URL).
History: `docs/letzte_arbeiten/2026_09_08_1_letzte_arbeiten_avatar_adresse_slot.md`.

**Important**:
- Anyone rendering an image **per row** through a signed URL (`rails_storage_proxy_path`,
  `rails_blob_path`, `url_for(variant)`) gets the same bug without rounded `expires_at:`.
  Stabilize the URL; **do not** loosen the throttle.
- `freeze_time` makes this bug invisible in a spec: all rows then render in the
  same millisecond, and even the old code returns one URL. Such guards run in
  real time.
- The same holds for a list over the API that is asked again and again
  (`GET /api/v1/tickets/:id/attachments`, 8 December 2026): `blob.url(expires_in:)` signs
  another address per call. `SlotSignedUrl` signs one per file and slot.

---

## Database Schema & Migrations

### UUID Primary Keys
All tables use UUID primary keys with a `gen_random_uuid()` default.

### PostgreSQL Enums
```sql
-- Example event types
CREATE TYPE notification_event_type AS ENUM (
  'ticket_commented', 'ticket_assigned', 'ticket_unassigned', 
  'ticket_status_changed', 'ticket_blocker', 'project_announcement',
  'document_added', 'mention', 'system_message'
);
```

### Migration Best Practices
* Create migrations with `ActiveRecord::Migration[8.1]`
* Enum extensions: `ALTER TYPE ... ADD VALUE IF NOT EXISTS`
* Write reversible migrations
* Avoid long locks (add_column without a default, then UPDATE separately). A constant default
  (`default: 0, null: false`) is no long lock: PostgreSQL 11 and later store it without rewriting
  the table, and the schema's `vector` extension needs a newer PostgreSQL anyway
* Data migrations as tasks/services, **NOT** in schema migrations

---

## Background Jobs & Performance

### Performance-Critical Scopes
```ruby
# app/models/notification.rb
scope :for_notification_center, -> {
  includes(:actor, :notifiable, :project)
}

scope :with_email_log_counts, -> {
  left_joins(:email_logs)
  .group('notifications.id')
  .select('notifications.*, COUNT(email_logs.id) as email_logs_count')
}
```

---

## Testing Strategy

### Bug-Fix Rule
First write a failing test that reproduces the bug, then fix it, and keep the test as a regression guard.

```ruby
# spec/models/notification_spec.rb
it 'prevents duplicate notifications for ticket creation with assignees' do
  ticket = create(:ticket, assignees: [user])
  activity = create(:activity, trackable: ticket, key: 'ticket.created')
  
  expect {
    Notifications::FanoutService.new(activity).call
  }.not_to change(Notification, :count)
end
```

### Test Convention: Status Symbols Go Directly to Rack

**Binding** (guard spec: `spec/architecture/rack_status_symbol_guard_spec.rb`; automatically runs through the
`spec/architecture/` directory entry in the CI guard list, without its own entry):

Rack 3.1 renamed two status symbols; Rack 3.2 warns on every use of the old spelling
and announces their removal. The numeric value remains the same in both cases.

| ❌ Deprecated | ✅ Current | Code |
|---|---|---|
| `:unprocessable_entity` | `:unprocessable_content` | 422 |
| `:payload_too_large` | `:content_too_large` | 413 |

* **In controllers, the old spelling is harmless, but only from actionpack 8.0.5.1 onwards**:
  `ActionDispatch::Response.rack_status_code` translates in both directions before asking
  Rack. Under 8.0.2, this layer does not yet exist, so `render status:` warns too. Rails and
  Rack must therefore move together.
* **In specs, this layer never exists.** rspec-rails passes the symbol unchanged to
  `Rack::Utils.status_code` (`have_http_status.rb:219`). That is exactly why the guard covers `spec/`,
  not `app/`.
* The guard checks against `Rack::Utils::SYMBOL_TO_STATUS_CODE` instead of a word list: anything
  absent there is deprecated. It catches the next rename without maintenance too.

### Plan specs ask through `QueryPlans`

**Binding** (guard spec: `spec/architecture/query_plans_spec.rb`; runs through the directory
entry `spec/architecture/` in the CI guard list):

A spec that asks whether an index CAN serve a statement calls `query_plan(statement, analyze:)`
(or `query_plan_run` for `EXPLAIN (ANALYZE, FORMAT JSON)`) from `spec/support/query_plans.rb`,
never an `EXPLAIN` or a `SET LOCAL enable_*` of its own. The helper switches sequential scans and
sorts off and first analyzes the tables named in `analyze:`, inside a savepoint it rolls back.

* ⚠️ **The statistics are part of the answer.** The planner estimates a table from the rows per
  page recorded at its last ANALYZE. A long run rolls back thousands of inserts, so a table has
  pages and no live rows, and an ANALYZE then records zero: from there the table counts as one
  row, whatever the example inserted. On 2026-12-07 `inbox_query_search_index_spec.rb` was red
  in CI that way (tickets estimated at one row beside 300 inserted; a lookup by key and a read of
  the whole index cost the same). ANALYZE in the example's transaction counts the rows it
  inserted itself, so the estimate is the example's.
* `analyze:` is required: name the tables whose estimate the question depends on. An empty list
  says on purpose that it depends on none.
* The guard reproduces the state (insert, delete, ANALYZE, insert again) and refuses a string
  that starts an EXPLAIN statement or sets `enable_seqscan`/`enable_sort` anywhere else under
  `spec/`. Not seen: a statement put together from parts.

### Two-connection specs ask through `LockWaits`

**Binding** (guard spec: `spec/architecture/lock_waiter_by_pid_guard_spec.rb`; runs through the
directory entry `spec/architecture/` in the CI guard list, no allow list):

A spec where two connections race takes its scaffolding from `spec/support/lock_waits.rb`:
`in_thread` starts a run on a connection of its own and hands back the thread and the pid of its
backend, `hold` keeps a named run inside its transaction until the example lets it go, and `stop`
ends the runs. Whether a run waits for a lock is asked by its pid (`waiting_for_lock?(pid)`,
`waiting_statement(pid)`, `waiting_lock_kind(pid)`), and a wait is ended by pid
(`cancel_lock_waits(*pids)`). No spec reads `pg_stat_activity` for a lock waiter or cancels a
backend itself.

* ⚠️ **Never "the first backend that waits".** Until 2026-12-12 nine specs asked for the first
  lock waiter of the database (`LIMIT 1`) and cancelled every one in their teardown. Another
  backend of the same test database may wait at the same moment: the question then answers with
  its statement (a whole guards run was red that way on 2026-12-04), and the cancel ends a
  statement that is not the example's.
* Never a sleep of a guessed length either: on a slow machine the second run has not reached
  the lock yet, and the spec passes without having raced.
* ⚠️ A tripwire, not a proof. Not seen: a statement put together from parts, a waiter counted in
  another catalog (`pg_locks`, `pg_blocking_pids`), a cancel through the client library, and a
  race timed with a sleep. Five specs still do one of those: the two request specs of the
  conversations API count the ungranted advisory locks of the database, and the release of a
  person link, the app session and the handover request time their race with a sleep. A spec
  that is touched there moves to the module.

### Browser specs: the window goes back after every example

One Chrome per driver lives for the whole run, so a resized window outlives its example.
`BrowserWindow` (`spec/support/capybara.rb`) names each driver's size once and puts the window
back after every system example (guard: `spec/system/browser_window_reset_spec.rb`). Until
2026-11-13 an example saw the size the file before it had left: green alone, red in the full
run. A spec that needs another size still resizes for itself; it no longer has to undo it.

* ⚠️ **Chrome 158 refuses Capybara's storage reset.** Capybara 3.40.0 clears cookies and local
  storage with `Storage.clearDataForOrigin` for the origin `*`, and Chrome 158 answers
  `invalid argument: * is not a valid URL` in the after hook of every system example (284
  failures in one CI run, 2026-11-29). `ChromeStorageReset` (`spec/support/capybara.rb`) sends
  the same clear as two calls: every cookie, and the local storage of the Capybara server's
  origin. A spec that sets an `app_host` adds its origin there. Guard:
  `spec/system/browser_storage_reset_spec.rb`.
  Older Chrome keeps its original wildcard reset, which also clears session storage;
  its origin-specific clear leaves session storage behind. The guard checks cookies,
  local storage and session storage.

* ⚠️ **Chrome 158 calls a stale element an unknown error.** A command about an element whose
  page is just being replaced is answered `unknown error: unhandled inspector error: ... Node
  with given id does not belong to the document`. Capybara 3.40.0 asks again after a stale
  element and gives up at once on an unknown error, so a line that waits for a page to change
  failed in the moment it waits for (the guards job was red that way twice on 2026-12-05, in two
  unrelated files). `NodeGoneIsStale` (`spec/support/capybara.rb`) reads that one message as a
  `StaleElementReferenceError` where every command to the driver passes; every other unknown
  error stays what it is. Red with these words is the driver, not the spec: read the message
  before the file name. Not covered, as with any stale element: a read outside Capybara's
  waiting (`all(...).map(&:text)` on a page that is leaving). Guard:
  `spec/system/browser_node_gone_spec.rb` (it hands the driver's HTTP client that answer and
  counts that it was given).

* ⚠️ **A browser keeps the timing of 250 requests per page and drops the rest without a word.**
  Specs count what a page sent by itself through `performance.getEntriesByType('resource')`
  (the live loads and reads of an open conversation, the rows a list asks for again), and the
  application loads every Stimulus controller and library as a module of its own: 236 on
  2026-12-06. That day two new modules filled the list while the page loaded; the requests an
  example waited for were never listed, and the guards job was red with "the second answer did
  not happen" in `spec/system/all_conversations_spec.rb`, in a change that touched neither the
  list nor that spec. `ResourceTimingRoom` (`spec/support/capybara.rb`) gives every document of a
  test browser room for 5000 entries, through a script the browser runs before any script of
  the page. A count of none where requests were sent is this list, not the application. Not
  seen: a window an example opens. Guard: `spec/system/browser_resource_timing_spec.rb`.

* ⚠️ A width, a position or a colour read once is a frame of whatever is still moving. A lane
  slides open in 0.25 s, `<main>` eases its background and its margin for 0.5 s on every page
  load. A spec that measures calls `wait_until_at_rest` first (`spec/support/motion_helpers.rb`:
  no CSS transition of the page runs, the repainting ones included); `wait_until_still(selector)`
  is for motion a script drives. Never a number of milliseconds, and never a comparison of
  rounded values in front of unrounded ones.
* ⚠️ **A click waits until nothing slides** (since 2026-12-04). The driver measures an element,
  then presses and releases the mouse there; while a lane slides, the element moves between
  those steps, and press and release can land on two rows: Chrome sends the click to an
  ancestor of both, nothing opens, and the driver reports success (the guards job was red that
  way, a row clicked right after the lane's ✕). `ClickWhenStill` (`spec/support/capybara.rb`)
  makes every Selenium click (and `check`, `choose`, `select`) wait while
  `document.getAnimations()` names a running CSS transition that moves or resizes something;
  one that only repaints (a colour, the opacity, a shadow) is not waited for, and no wait
  lasts longer than `MAX_WAIT_MS`. It also waits while a page visit of Turbo runs (asked of
  `Turbo.navigator.currentVisit`, never of `aria-busy` on `<html>`, which a cancelled visit
  leaves behind; at most `MAX_VISIT_MS`): the page that shows is about to be replaced, and the
  click with it. Both waits together stay below the 5 s Capybara gives an async script. A frame that loads and a form that is being sent are not waited for, because
  examples about a late answer act in that moment on purpose. About 1.5 ms per click when
  nothing moves. A click needs no `wait_until_still` of its own any more. Not seen: motion a
  script drives, a row a stream inserts above the target. Guard:
  `spec/system/click_waits_for_still_layout_spec.rb` (it asks when the click arrived, not
  whether it hit).
* ⚠️ **The first page of a browser is held until its scripts listen** (since 2026-12-04).
  Stimulus loads every controller as a module after the page shows. A Chrome with an empty
  cache asks the server for each one, and for that long a click or a change is heard by
  nobody. The list runs in parts side by side, every process starts browsers of its own, and
  the file that comes first in a process met that gap: four of the 47 browser files failed
  every time they ran first, and a new split of the list picks other files. `FirstPageListens`
  (`spec/support/capybara.rb`) lets the first `visit` of each browser (a second session of
  `using_session` included) return only when every controller of the importmap is
  registered. Later pages are not held: an example that acts right after a visit still
  waits for its controller (`wait_for_stimulus`, `spec/support/stimulus_helpers.rb`).
  Guard: `spec/system/browser_first_page_spec.rb`. To see what a file does on an empty
  cache, run its first example alone: a process of its own is a Chrome of its own.
* ⚠️ **An element that went stale is found again by the rule it was found by** (since
  2026-12-17). `find` and `click_on` look for the exact text first, then for a part of it.
  When the page was replaced before the click, Capybara 3.40.0 looked again by part of a text,
  title or label only and took the first hit: `click_on 'ändern'` pressed the button beside it,
  and the driver reported success. `FoundAgainAsFound` (`spec/support/capybara.rb`) keeps the
  first rule. Guard: `spec/system/browser_found_again_spec.rb`.
* ⚠️ **A test sign-in goes to the page an example opens** (since 2026-12-17). `sign_in` leaves
  the user with Warden for the next request, and an open page sends requests by itself: with two
  browsers the page of the first one took the sign-in made for the second, whose visit ended at
  the sign-in page. `PageSignIn` (`spec/support/page_sign_in.rb`) hands it only to a request that
  opens a page (`Sec-Fetch-Mode: navigate`), so nobody has to sign in "on quiet pages first".
  A sign-in is therefore followed by a `visit`, not by a click Turbo fetches. Guard:
  `spec/system/browser_sign_in_spec.rb`.
* ⚠️ **An example that fails exactly five seconds over its usual time lost an event.** Nothing was
  slow: a click, a submit or a sign-in went nowhere and the example waited for its effect. Look
  for who took it, in the application first. With up to 300 ms added to every answer, 17 browser
  examples of the list were red on 2026-12-17: 13 lost a form to the application itself ("Forms
  sent during the session check" under Critical Bug Fixes), 4 a sign-in (above). Reruns had
  hidden both.
* ⚠️ After a Turbo visit the assistant panel may load its frame again and restore the draft
  into a NEW composer: `turbo_visit_awaiting_panel_frame` (`spec/support/assistant_panel_helpers.rb`).

---

## Directory Maps (nested CLAUDE.md)

The most costly areas have directory-local maps, which Claude Code loads automatically
when work begins there: `app/models/`, `app/services/` (+ `notifications/`,
`lalabase/`), `app/controllers/concerns/`, `app/javascript/controllers/`. Maps are ≤ ~40 lines,
carry an as-of date and **reference rather than duplicate**.

### Boy Scout Rules (when already touching the code, no big bang)

* Substantial changes to a flat model belonging to a namespaced domain → move it into the namespace (keep `self.table_name`).
* Touching a nontrivial controller write → extract an actor (seam rule above).
* Substantial changes to a service without the `.call(**kwargs)` convention → migrate it + remove it from the guard allowlist.
* Touching inline `<script>` heredocs in controller actions → move them into Turbo Stream templates/Stimulus.
* Touching a duplicate Stimulus controller → consolidate on the `neo_*` variant (list: `app/javascript/controllers/CLAUDE.md`).

---

## Actor Pattern (Write Seam)

Nontrivial writes go through **command objects** under `app/services/actors/`
(`Actors::SaveTicket`, `Actors::DestroyPost`, …). An actor encapsulates **one** write: transaction,
validation/error mapping, `Current.user` for activity tracking, side-effect jobs after commit.
Hardened in `Actors::BaseActor`; the contract is enforced by a guard spec
(`spec/services/actors/actor_contract_guard_spec.rb`).

### Naming (Resolving the Collision)
“Actor” here means a **command object**. It has **nothing** to do with `Activity#actor` /
`Notification#actor` — those identify the **audit user** who triggered a change.
Deliberately distinct; do not conflate them.

### Seam Rule: When Actor, When Controller?
* **Nontrivial write → actor.** Nontrivial = multiple steps / own transaction /
  activity tracking / fanout / background job / external API call / association sync.
* **Trivial write → controller.** Trivial = a single `update!`/`create!` on one model
  without side effects. Trivial CRUD stays in the controller (no blanket rollout).

### Contract (Binding, Guard-Checked)
* **Keyword arguments** everywhere: `Actors::X.new(project:, params:, id: nil, current_user:)`. The
  user parameter is named `current_user:` (NOT `actor:` — collision, see Naming).
* Prefer `Actors::X.call(...)` as the entry point; `.new(...).call` only when the caller needs `#record`
  before `#call` (e.g. `PostUpdateService`).
* **Tier 1** (default): implement only `#perform` (+ `#record`, optionally `#enqueue_jobs`)
  — `BaseActor#call` handles transaction, error mapping, `Current.user` and enqueuing.
* **Tier 2** (exception, in the guard spec's `tier_2_actors` allowlist): own `#call`, shares only the
  helpers. The authoritative list is the allowlist itself (currently 5: `SaveTicket`,
  `AcceptTicketSuggestion`, `CreateAiPost`, `GenerateGroupCustomerDescriptions`, `CreateSignup`; `MoveTicket` has been
  Tier 1 since 8 September 2026, with its number retry in `Tickets::Mover`) — per-actor reasons
  are comments on the `tier_2_actors` let in the guard spec.
* **Errors:** Domain failures through `raise Actors::ActorError, msg` (→ failure result);
  `RecordInvalid` is mapped automatically. Everything else is “unexpected” →
  `handle_unexpected_error`: dev/test **re-raise** (crash loudly), production log + failure.
* **Jobs:** no raw `perform_later`; use `enqueue_after_commit { SomeJob.perform_later(...) }`,
  so the job fires only after the outermost real commit (correct under nesting).
* **`Current.user`:** do not set it manually; `with_actor_context` sets and restores it (no leak).
* **`#record`:** returns the primary record or `nil` (never a collection).

---

## Service Convention (app/services)

New services: entry point is `Klass.call(**kwargs)`, `#initialize` takes only keyword arguments, at least
one explanatory comment line at the file's top. Read/query objects with domain verbs instead declare
`# Entry point: <method>` in the header. Enforced by
`spec/services/service_convention_guard_spec.rb` (existing code on a shrink-only legacy allowlist —
migrate + remove on substantial changes). Details: `app/services/CLAUDE.md`.

---

## API Namespaces (Core and Separate Website)

Four namespaces under `/api`, distinguished by **who** calls:

| Namespace | Caller | Authentication | Contract |
|---|---|---|---|
| `Api::V1::*`, `Api::McpController` | A person with an account | Personal access token + Pundit | `doc/mcp_server_plan.md` |
| `Api::Public::*` | Anyone, including anonymous callers | None, read-only | `docs/api/public_v1.md` |
| `Api::Provisioning::*` | The separate website | A shared secret from ENV | `docs/api/provisioning_v1.md` |
| `Api::Auth::*` | A program signing a person in, without a token yet | Email and password in the body, once | “Sign-in door” section below, specs under `spec/requests/api/auth/` |

* Both new namespaces inherit from their **own** `ActionController::API` base, never from
  `ApplicationController`: no session, no Pundit, no tenant from the session. Guards:
  `spec/architecture/{public,provisioning}_api_contract_guard_spec.rb` check **classes**,
  not text.
* The provisioning entry point is **disabled when no secret is set** (404, not 403):
  another instance exposes no entry point it does not use. A personal access token is
  never accepted there; it belongs to a person with organisations.
* The write itself belongs to the actor also used by the core's form
  (`Actors::CreateSignup`). A second registration implementation alongside it is the mistake W2
  just eliminated.
* **Two forms, one write.** Our registration form lives in
  `gboyke/lalabase-website` and may look however we want; the core's form belongs to
  self-hosted instances and invited users (an invitation token cannot be redeemed by
  an external sign-in page). The **forms** are separate, never the actor. Anything specific
  to our business therefore belongs in the website form: the new-founder discount was
  removed from the core form on 20 September 2026; `FounderSignup` and the provisioning entry point
  remain.
* Responses carry **one** envelope: `data.<thing>` on success, `error.{code,messages}` on error.
  `code` is machine-readable, `messages` are translated text. Deliberate exception: `Api::Auth`
  returns errors in the `/api/v1` shape (`Api::V1::ErrorBody`) because the same client reads both
  entry points.

**Sign-in door `/api/auth/v1` (K6b, 2026-11-16, API 1.14.0, capability `app_sessions`).** A client
signs a person in with e-mail address and password and gets a device token
(`PersonalAccessToken`, kind `app_session`) once. `GET /api/auth/v1/methods` says what the instance
offers (`data.sign_in.methods`, the pages for reset, unlock and confirmation), names no version and
no instance, and has no method in demo mode. `POST /api/auth/v1/app_sessions` takes
`user.email`, `user.password` and `device.name` as `application/json` of at most 4 KB and answers
201 with `data.token`, `data.session` and `data.user`, `Cache-Control: no-store`.
`Api::Auth::BaseController` is its own `ActionController::API` base: no token, no Pundit, no
tenant, no session, routes with `format: false`; the guard
`spec/architecture/auth_api_contract_guard_spec.rb` checks the classes. Rules that must hold for
the next change:

* **The door never tells more than the web sign-in.** An unknown address, a wrong password and a
  locked account answer the same 401 (`reason: invalid_credentials`), a locked account also for
  the right password. There is no `account_locked` and no warning before the last attempt.
  `email_unconfirmed` and `account_deactivated` (403) answer the right password only.
* **It does not run through Warden.** `AppSessions::Authentication` asks Devise's questions in
  Devise's order (`find_for_database_authentication`, `valid_for_authentication?` with the
  password in the block, `active_for_authentication?`), hashes a password for nothing when the
  address is unknown, and resets the counter itself after a success. Failed attempts count
  towards the lock of the web.
* **The language comes from `Accept-Language`, else the default, never from the account:** the
  language of a refusal would tell whether the address exists.
* **No `Idempotency-Key`.** The answer holds the token, and that store keeps answers. A client
  that lost the answer signs in again.
* **The brake is shared with the web.** `Rack::Attack::APP_SIGN_IN_PATH` counts in `logins/ip`
  and `logins/email`; a bucket of its own would double the guesses. The address is read from the
  JSON body only, so the door refuses any other content type (415) and a larger body (413,
  `Lalabase::AuthBodyLimit`, a middleware in front of the parser like the provisioning limit).
* **Closed in demo mode (404):** the demo account has a published password and is exempt from
  the lock and the per-address brake.
* The write is `Actors::CreateAppSession`: under a lock on the user's row it makes room (at most
  `PersonalAccessToken::MAX_APP_SESSIONS` live devices, one more revokes the device unused
  longest, never a personal token), creates the token and notes the login
  (`login_method: app_session`, the device name). Two sign-ins at once wait for each other
  on that lock (`create_app_session_concurrency_spec.rb`, two connections).
* **The content type is read as sent** (`Rack::MediaType`), the way the brake reads it. Rails'
  own reading takes `text/x-json`, `application/jsonrequest` and `application/problem+json` for
  JSON and parses them; the door would have looked an account up where the brake found no
  address. The brake also reads the body of this path whatever the type says.
* **`Lalabase::AuthBodyLimit` refuses in front of the parser**: a body over 4 KB (claimed or
  measured, 413) and a body of bytes that are no UTF-8 (400, in the error shape). Rails refuses
  such bytes itself and names the value in the error line of its log, at the level of
  production and past the parameter filter; here the value may be a password. A body that is
  not sent as `application/json` is taken away before any parser reads it (the form parser
  names a value with a stray per cent sign the same way), and the door answers its 415. In
  demo mode the class answers 404 like the door. The brake reads an address it cannot decode as no
  address (`Rack::Attack.login_email`; it raised there, on the web sign-in as well).
* **The activity log reads the request through `AppSessions::RequestFacts`.** Only a known
  account is noted, so a header that made the note raise (a User-Agent the database refuses,
  a Client-IP that contradicts X-Forwarded-For) became an answer only a known address gave.
  A note that still fails never decides the answer of a refusal.
* **The password is asked once more under the lock** (`Actors::CreateAppSession`, code
  `stale_credentials`, answered as `invalid_credentials`): a new password revokes every token
  once, at the change, and a sign-in checked just before it must not write just after it.

Guards: `spec/requests/api/auth/v1/{methods,app_sessions,body_limit}_spec.rb`,
`spec/services/app_sessions/authentication_spec.rb`, `spec/services/actors/create_app_session_spec.rb`
and `create_app_session_concurrency_spec.rb`,
`spec/requests/auth_throttle_spec.rb` (the shared buckets), `spec/architecture/api_v1_error_body_guard_spec.rb`
(the folder `api/auth`).

**Sign-out `DELETE /api/v1/app_session` (K6c, 2026-11-16, API 1.15.0, capability
`app_session.revoke`).** It revokes the token the request came with, a device token or a personal
one, and no other: there is no id to name. It lives under `/api/v1` because a person with a token
calls: `authorize current_token, :destroy?` through `PersonalAccessTokenPolicy`, the write is
`Actors::RevokeAppSession` (`track_logout` with `logout_type: app_session` and the name of the
token). A read-only token is stopped by the gate of the base (403 `read_only`) and stays alive.
A second call with the same token gets 401, and a client reads 401 on a sign-out as done.

* `PersonalAccessToken#revoke!` writes without validation. A token that no longer passes a
  validation of its own (its only organisation is gone) still authenticates, so it must still
  be revocable; a validating save refused it, on the token page as well. It writes only a row
  that is not revoked yet and says whether it did: the first revocation keeps its moment, and
  the actor notes one logout for two calls that both read the token before either wrote.
* If the note of the logout fails, nothing happened: the write rolls back, the answer is 500
  and no answer is kept for the key. A token of another account raises when the actor is made.
* ⚠️ **The one step of `/api/v1` in front of authentication.** A retry with the same
  Idempotency-Key reads the first answer again, as on every write. But this write revokes the
  token the retry comes with, and the replay of the base sits behind authentication. So this
  action, and no other, looks for its stored answer first (`#replay_stored_sign_out`,
  `PersonalAccessToken.find_revoked`): the token must be revoked, the row its own, under this
  key, of this action and of the same request. It answers a revoked token only with what that
  token was told before. Every other call with it gets 401. Do not copy the step to another
  action: there a stored answer may hold more than a moment.

Guard: `spec/requests/api/v1/app_session_spec.rb`.

For the REST ticket member routes (including `GET /tickets/:ticket_id/posts/:id`) and the
number route, `Api::V1::ReadableTicket` resolves tickets
through the token's effective organisation/project reach and `TicketPolicy::Scope`:
missing and unreadable tickets return 404 with `{"error":"not_found","code":"not_found"}`.
Denied actions on readable tickets remain 403; read-only tokens reject writes with 403
(`"code":"read_only"`) before any ticket lookup, including missing IDs. Status and body are equal for missing and
unreadable tickets, but queries are not: discovering the unknown tenant reads only
`organisation_id` and `project_id` first. Ticket IDs are random UUIDs, not sequential
numbers; this deliberately accepts query asymmetry instead of searching every
organisation the token reaches. It makes no constant-time guarantee.

What a token holder can find is decided by `Tickets::ReadableForToken` alone (REST, MCP tools,
`Tickets::RelationAccess`), reach before policy scope. `token:` is required on it and on
`Tickets::RelationAccess`: `nil` means no second limit and is written out by the callers without
a token. Guards: `spec/architecture/ticket_token_lookup_guard_spec.rb` (also refuses these
finders and `TicketRelation.visible_to` without a token on the token surfaces) and
`ticket_relation_actor_callers_guard_spec.rb`.

**A project opens through the project gate, never through `ProjectPolicy#show?`** (2026-12-03,
API 1.16.1, MCP 0.19.1). The gate is the token's reach and
`AccessCheck::ProjectAccessService.can_access_project?`, and everything else is one "not found":
`Mcp::ToolCall#authorized_project` for a project tool, `Api::V1::ReadableProject` for a REST door
with a project in its path (the ticket list, the ticket write, the ticket fields, knowledge,
meetings), `Meetings::Intake` for a meeting sent to a named project. A write the owner may not do
in a project they can open stays 403.

* `ProjectPolicy#show?` is another rule: a role that reads every project passes it where a grant
  shuts its holder out of this one, and its refusal is a 403 that tells the project exists. Until
  2026-12-03 the three ticket doors of REST asked it, and one handed the ticket fields of a
  project to somebody shut out of it. Guard: `spec/architecture/api_project_gate_guard_spec.rb`
  (a tripwire: it sees `authorize <...>project, :show?` and the policy asked by hand, not a project
  under another name). A new door joins `spec/requests/api/project_not_openable_spec.rb`
  (`:ci_guard`), which knocks at each door with a project that is shut, ungranted, archived and
  missing and compares the answers.
* ⚠️ **The fields of a project's tickets are part of its tickets.** Their names, labels and
  options, the status keys among them, are read through `TicketAttributeDefinitionPolicy::Scope`
  (whoever reads the project's tickets, the rule of `TicketPolicy::Scope`): the REST field list,
  and `meta.available_statuses` of both ticket lists through `Tickets::Filter#available_statuses`.
  A reader who opens the project for another area gets an empty list and no status. The table has
  no tenant of its own, so that scope never answers `all`. Guard:
  `spec/requests/api/ticket_fields_access_spec.rb` (`:ci_guard`).
* **A meeting names one state only, to an account admin**: `project_archived`. To a member an
  archived project is closed, so it is not found like on every other door. The owner's access is
  asked before anything about the project is told; until 2026-12-03 "forbidden",
  "project_archived" and "not_found" told any caller which ids are projects and which are archived.
* **Not the glossary, on purpose.** `project_id` of `Glossary::Lookup` takes any project of the
  organisation within the token: the glossary right covers the whole organisation, the heard forms
  of projects its holder cannot open included, and the glossary page names those projects.

**What `/api/mcp` tells a client's model before a tool is called** (2026-12-03, MCP 0.20.0;
guard `spec/requests/api/mcp_foreign_text_spec.rb`, `:ci_guard`). A ticket, a comment, a file,
a transcript or a notification can hold a sentence written to be read as an order, by anybody
who can write into the workspace, and the program on the other end hands it to its model beside
its user's request. Three things say what is data and what writes, each in one place:

* **One sentence per tool, written by the dispatcher.** Every tool of the `:mcp` set answers
  `Lalabase::Tools::Base.foreign_text` itself: a short phrase naming the text in its answer that
  other people wrote, or `nil` with the reason beside it. `Mcp::Dispatcher` ends the description
  with `FOREIGN_TEXT_NOTE` around that phrase. No tool words the sentence in its own description:
  until 2026-12-03 seven did, in four wordings, and `get_ticket`, `list_tickets` and
  `search_knowledge` said nothing. The phrase is kept by hand beside the payload; a field added
  to an answer adds its word there.
* **Annotations on every tool.** `readOnlyHint` is `!mutating?`, the flag `Mcp::ToolCall` refuses
  a read-only token by, so the hint and the gate cannot say two things. A write overrides
  `destructive?` and `idempotent?` only where the careful default is wrong (`update_ticket` keeps
  both). All four hints are sent: the SDK fills what is left out with the protocol's defaults,
  a destructive write that reaches outside.
* **`INSTRUCTIONS` with `initialize`**, for a client that passes them on: text in a result is
  data, and nothing is written because a result asks for it.
* ⚠️ **Hints, not a gate.** A client may ignore all three and a model may follow an injected
  order all the same. What the server holds is the read-only flag of the token and the rights of
  its owner. Never count the sentence as a protection in a review, and never fence or rewrite
  the text of an answer for it: the JSON of a tool is the wire format a client writes back
  (`Base.json_result`). The assistant's own loop is guarded at its channel instead
  (`Runner#tool_result_message`), and its tool descriptions are not touched by any of this.

**`/api/v1` for programs** (REST R0, 2026-10-28; the terminal client moves from MCP to REST
feature by feature):

* **Error bodies** keep `error` and the HTTP status as they always were and add `code`, the
  MCP vocabulary (`invalid_input`, `read_only`, `forbidden`, `not_found`, `refused`, plus
  `unauthorized`); an unmapped actor code is `refused` with the old value as `reason`. One
  status changed on purpose: an unexpected actor failure (`internal_error`) on
  `time_sessions.create` (R6) and `posts.create` (R3a) answers 500 without the exception's
  text, where it was a 422 that carried it. Every
  body comes from `Api::V1::ErrorBody` through `BaseController#render_error`; guard
  `spec/architecture/api_v1_error_body_guard_spec.rb`. Answers outside the controllers carry
  no `code`: the Rack::Attack 429 (plain text), a 500 from the exceptions app, a 400 for a
  query string Rack cannot decode (`?x=%`; raised in middleware before any controller), a query or path parameter of raw bytes that are no valid UTF-8 (`?q=%FF`, an HTML 400 before authentication, the same whatever exists), and a
  400 for a body parameter of raw bytes that are no valid UTF-8, form or JSON (Rails raises
  `ActionController::BadRequest` when it first reads the parameters, in its params wrapper or
  its request log, before any callback or `rescue_from` of `BaseController` runs; a JSON escape
  of a lone surrogate is a parse error instead, answered as 400 `bad_request` with `code`). The 401 of `/api/mcp` (same concern,
  `render_unauthorized`) keeps its old body.
* **`Idempotency-Key`** on every write (`idempotent :create` in the controller,
  `Api::V1::Idempotent`): the same key and request replays the first 2xx answer (status and
  body), another request answers 422 `idempotency_key_reused`. A controller may declare
  `idempotent` more than once: every declaration names all the actions declared so far, because
  Rails keeps one callback per method name and the last `only` wins (until API 1.30.1 the
  second declaration of the conversations took the key away from `conversations.read`, while
  `idempotent_actions` still listed it; guards `spec/requests/api/v1/conversations_spec.rb`,
  "with its key", `spec/controllers/concerns/api/v1/idempotent_spec.rb`, two declarations with
  an around_action between them, and `spec/architecture/api_v1_writes_idempotent_guard_spec.rb`,
  which reads the callback chain Rails runs, not that list). Same table and store as MCP
  (`Mcp::IdempotencyStore`); the REST fingerprint includes method and path, so a key never
  crosses surfaces. Runs inside authentication and the read-only gate. A key is at most 255
  bytes of valid UTF-8 without NUL (else: 422 `invalid_idempotency_key`, nothing written).
  One rule for both surfaces, `Mcp::IdempotencyStore.client_key` (strip, blank is no key) and
  `.storable_key?` (`IdempotencyStore.new` raises on any other key, before the write, so a
  third caller cannot skip it): since MCP 0.13.1 a write tool refuses such an `idempotency_key` as
  `invalid_input` before it runs, after the project and read-only gates (guard
  `spec/requests/api/mcp_idempotency_key_bound_spec.rb`; it used to write, fail to remember
  the key with -32603 and write again on every retry). A replay checks no rights
  (it repeats what the same token already got; keys do not expire), and a retry must send
  the same bytes. Multipart bytes Rack accepts but JSON cannot encode are fingerprinted
  without decoding, so the action still applies its permissions and input validation.
  Existing JSON fingerprints stay unchanged. Every write route must be `idempotent`
  (`spec/architecture/api_v1_writes_idempotent_guard_spec.rb`).
* ⚠️ **A `rescue_from` handler runs outside the token owner's language**: the action's
  `around_action :with_token_owner_locale` has ended by then. A text built at the raise is right;
  one built in the handler needs `with_token_owner_locale { ... }` (`TermsController#glossary_forbidden`).
* **One strict reading of a page value**: the lists that refuse a `page`/`per_page` they cannot
  read (the glossary on both doors; over REST the people directory, knowledge and meetings) read it
  through `ListPaging.strict_number`: a whole number from 1 to the maximum (as text digits only,
  as a JSON number also `2.0`), absent or empty the default, one wording in the token owner's
  language. Each door keeps its own error class and status (400 or 422). A new strict list uses it;
  the inbox, the posts of a ticket and `list_projects` keep rules of their own (they clamp).
  Guard: `spec/services/list_paging_spec.rb`.
* **`GET /api/v1/me`** names `api_version` and `capabilities` from `Api::V1::Capabilities`,
  pinned against the routes both ways (`spec/requests/api/v1/capabilities_spec.rb`): a new
  endpoint adds its line there. Additive changes bump the minor.

`POST /api/v1/tickets/:ticket_id/time_sessions` books by the rule the MCP tool
`create_time_session` books by (REST R6, 2026-10-29; feature `time_sessions.book` in
`/me`): `TimeSessions::Booking` refuses no duration, both `duration_string` and
`duration_minutes`, `duration_minutes` that is no whole number, and an `occurred_on` that is
no ISO 8601 date or timestamp (422
`validation_failed`/`invalid_input`, inside the read gate), dates the booking as the
calendar day in the token owner's profile zone (stored as midnight; absent = today there),
and writes through `Actors::SaveTimeSession`; an unexpected actor failure (`internal_error`)
answers 500 without its message. Rights stay in the controller. A booking
writes no activity and no notification; it touches the ticket's `updated_at`. Guard:
`spec/requests/api/v1/time_session_booking_spec.rb`.

**Ticket view** (REST R1, 2026-10-29, API 1.3.0):

* `GET /projects/:project_id/tickets` names `meta.available_statuses`, the project's status
  keys from the same source as MCP `list_tickets`, to a reader of the project's tickets (see
  "A project opens through the project gate" above).
* `GET /tickets/:id` takes opt-in pages: any one of `posts_page`, `posts_per_page` (at most
  50, above is 422), `posts_order` (`oldest`, `newest`), `attachments_page` (10 per page)
  switches the answer to the paged fields of MCP `get_ticket` (`posts_total`,
  `posts_truncated`, `attachments`, ...). **Without them the body stays what it was** (the
  contract records it; gboyke/lalabase-mcp reads it and passes it on), but for the additive
  `attachments` on a comment since R7, below. Invalid values: 422 `invalid_input`,
  checked before the ticket is looked up. A key without a value switches too. REST does not
  truncate bodies, nor the extracted `text` of attachments (up to 10 per page). These
  `attachments` are the ticket's own files only, with text and without URL (`attachments_total`
  counts those); `GET /tickets/:id/attachments` lists ticket and comment files with signed URLs.
* `GET /projects/:project_id/tickets/number/:number` answers what `GET /tickets/:id` answers,
  paging included. Missing, malformed (`abc`, `0`), unreadable, out of reach or foreign: the
  same 404. The number is looked up only inside that project.
* `GET /tickets/:ticket_id/posts/:id`: one readable comment, whole, in the shape of a comment
  in the ticket. Hidden private, foreign and missing comments: the same 404.
* Options and pages come from `Tickets::Reading`, shared with MCP `get_ticket`; MCP keeps its
  caps. Guard: `spec/requests/api/v1/ticket_view_spec.rb`.
* **A comment lists its files** (REST R7, 2026-10-30, API 1.8.0, MCP 0.14): `attachments`
  beside `attachments_count`, wherever a comment is served (`Tickets::Serializer#post_payload`:
  the ticket, whole or in pages, the number route, the comment route, MCP `get_ticket`), each
  with `id`, `filename`, `content_type`, `byte_size`, in id order. ⚠️ `id` is the
  `PostDocument`'s, which the file proxy takes (`/org/:org/files/post_document/:id`), NOT the
  Active Storage attachment's that `GET /tickets/:id/attachments` hands out with a signed URL.
  No URL and no text, so `get_ticket`'s caps hold as they were. No capability: a client takes
  the field's presence as the signal. Visibility is the comment's (`readable_by`), no second
  rule. `attachments_count` counts rows: a document that lost its blob stays in the count and
  leaves the list. Guard: `spec/requests/api/v1/comment_files_spec.rb`.
* **The file list names the embedded files on request** (2026-12-08, API 1.21.0, capability
  `tickets.embeds`): `GET /tickets/:id/attachments?include_embeds=true` also lists the files
  embedded in the description and in the comments the reader may read (`readable_by`), after
  the attached files of the same text, in the order of the text. **One row per file per
  text**, so `id` stays unique: a file placed twice in a text is one row. ⚠️ A file that two
  texts hold (an image copied from the description into a comment keeps its sgid) is a row
  under each, with the same `embed_sgid` and another `id`: a client finds the row of a node
  by `attached_to` + `parent_id` + sgid, never by the sgid alone. Every row then names
  `embed_sgid`, the sgid of the file's first node in `description_html` or `body_html`, and
  `embed_sgids`, the sgids of all its nodes there in order (more than one only when nodes of
  different ages name the same file), both null on an attached file; `url_expires_at`, the
  moment its `url` stops opening the file; and `width`, `height`, `decode_refused`
  (`MediaLimits::KnownCanvas`): the canvas as far as the blob's row knows it (a standing
  `RefusalNote`, else the analysis; null when nobody measured; a canvas with a side above
  `KnownCanvas::LARGEST_SIDE` is not named, its refusal stands) and whether the server
  refuses the decode. The `url` is the ORIGINAL, past the decode gate the web stands behind,
  and `decode_refused: false` is no promise (unmeasured file, client-written metadata): a
  client bounds its own decode. For a client that draws the text itself: the stored node has
  no `url` (`RichTextEmbedGuard` strips it). Without the switch the rows have the fields they
  had. The switch reads like the ticket view's: the key switches, also without a value;
  `true` and `false` count trimmed and in any case; anything else, a list or a hash too, is
  422 `invalid_input` in the owner's language (`services.ticket_embeds.*`; a text quoted by
  its start, a list or an object named by its kind, never `inspect`), checked before the
  ticket is looked up. Owner: `Tickets::EmbeddedFiles`.
  ⚠️ **One `url` per file and slot** (`SlotSignedUrl`, with and without the switch): the
  list is asked again and again, and a `url` signed per call made a client load every image
  again, each download a request in `requests/ip` (see "Signed Active Storage URLs in
  Lists"). Signed to the end of the slot after the current one, so it lives 5 to 10 minutes
  (`SIGNED_URL_LIFETIME` is the slot). Only on the Disk service (production's): another
  service signs per call for the rest of the slot. Rails signs the Disk address for a span only, so
  `SlotSignedUrl` signs it itself; its spec compares with the gem's address. The Disk
  route answers `max-age=0, must-revalidate`: a kept address saves the bytes (304), not the
  request, so a client keeps the bytes by `id`, which never changes its file. ⚠️ `EmbeddedFiles` asks the preloaded attachments BEFORE the body: `body`, `nil?` and
  `blank?` of a rich text all parse it, and most comments hold no file.
  ⚠️ An sgid here is the NODE's string, never a fresh `attachable_sgid`: a text stored under
  the Marshal serializer resolves while a new sgid of the same blob reads differently. ⚠️ Only
  a blob attached to that text (its `embeds`) is signed, a node alone proves nothing; a node
  of a previous `secret_key_base` has no row. Guards:
  `spec/requests/api/v1/ticket_embeds_spec.rb`, `spec/services/tickets/embedded_files_spec.rb`,
  `spec/services/slot_signed_url_spec.rb`, `spec/models/media_limits/known_canvas_spec.rb`.

`GET /api/v1/time_sessions/open` lists the person's own open hours within the token's
reach, organisations AND projects, and only the rows the web time list shows them
(`TimeSessions::ViewingScope`). A booking on a ticket they cannot read keeps its row and
its minutes, with `ticket: null`. Owner: `TimeSessions::OpenHours`; guard:
`spec/requests/api/v1/time_sessions_open_access_spec.rb`.

`GET /api/v1/organisations` and `GET /api/v1/projects` read through
`PersonalAccessTokens::ReachListing`, the reader of the MCP tools `list_organisations` and
`list_projects` (MCP 0.15.0). The rows are the same, the rest differs on purpose: REST answers 200
with `[]` for an organisation out of reach and shows an admin archived projects unpaged and uncut;
MCP answers `not_found`, shows archived projects on request, pages by 100 and cuts a description.
MCP also lists only what the project gate opens; REST lists what the policy scope shows, which
is wider for a role holding nothing but time tracking. Since API 1.18 a REST organisation row
also carries `conversations_enabled`, true on every row since API 1.27.1 (conversations are on in
every organisation), added in the controller, not in the listing: the MCP rows stay as they were
(`spec/requests/api/v1/organisations_conversations_enabled_spec.rb`).
Guards: `spec/services/personal_access_tokens/reach_listing_spec.rb`,
`spec/requests/api/mcp_list_projects_spec.rb`, `spec/requests/api/v1/projects_listing_spec.rb`.

`GET /api/v1/projects/:project_id/knowledge` (REST R2, 2026-10-29, API 1.6.0, capability
`knowledge.search`) lists a project's notes and documents by title through `Knowledge::Lookup`,
the read the MCP tool `search_knowledge` uses: the same rows, order (`updated_at` newest first,
then id), fields (`type`, `id`, `title`, `updated_at`, `link`) and `total` for the same search.
Rows only through the per-type policy scope: no title and no count of a type the reader may not
read; a reader who may open the project but read no knowledge gets an empty list. Without `q`
(or blank) REST lists every readable row; MCP keeps `q` required. `type` other than `note` or
`document`, and `page`/`per_page` that are no whole number from 1 to the maximum (`per_page` at
most 100, where MCP clamps) and a NUL in `q` or `type` answer 422 `invalid_input`, checked
before the project; an absent or empty `page`/`per_page` is the default. A page beyond the total
reads no rows. The project gate is MCP's (token reach and `ProjectAccessService`): missing,
malformed, beyond the reach, not openable (an archived project for a non-admin included) and foreign answer the same 404.
Guards: `spec/requests/api/v1/knowledge_spec.rb`, `spec/services/knowledge/lookup_spec.rb`.

`GET /api/v1/projects/:project_id/meetings` and `GET /api/v1/meetings/:id` (REST R8, 2026-11-03,
API 1.10.0, capabilities `meetings.list`, `meetings.show`; no MCP tool) read a project's meetings
and one meeting. Fields are `Meetings::Serializer`'s two allowlists: a row has no text of the
meeting, the whole answer adds `participants` (names only), `generated_summary` (Markdown),
`notes`, `transcript` (uncut, a leading metadata block left off as on the web), `updated_at`,
`path`. `creator.name` is null when the account is gone, the id stays. No analyses, ticket suggestions or linked tickets: each has a visibility rule of its own.
The list runs `Meetings::ListQuery`, the web list's order (`occurred_at`, then the entry time,
then `id`, all newest first) and `Meeting.search_by_content`, on `policy_scope(project.meetings)`
and nowhere else, because the search matches inside transcripts. Paging and `q` by the strict
rule of knowledge, before the project (a 422 says nothing about it). The list's gate is
`Api::V1::ReadableProject`, shared with knowledge; a reader without the meetings area gets an
empty list. `Api::V1::ReadableMeeting` answers one 404 in status and body for missing, malformed,
out of reach, foreign and no area, and turns a policy refusal into that 404 as well: unlike a
ticket, a meeting never answers 403. An archived project is the web's: closed to a member, open
to an account admin. Guard:
`spec/requests/api/v1/meetings_read_spec.rb`.

`GET /api/v1/organisations/:organisation_id/meetings` (2026-12-13, API 1.28.0, capability
`organisation_meetings.list`; no MCP tool) lists the meetings of one organisation across its
projects, what the web's "Alle Meetings" lists, in `Api::V1::OrganisationMeetingsController`:
`POST` on the same path stays `MeetingsController#create`. **The list holds the meetings
`GET /api/v1/meetings/:id` opens for the same token, and no other**: the organisation of the
path through `with_organisation_scope` (an active membership), inside its tenant
`Meetings::Readable.relation(user:, token:)`, the list form of the read gate: the policy scope
narrowed to the projects of the token's reach (`token:` is required, a list without it would
ignore a token limited to some projects). An organisation the
token does not open is the one 404 (missing, malformed, not named by the token, a deactivated
or removed member); one it opens without a readable meeting answers 200 with an empty list.
`Meetings::OrganisationList` asks for that relation itself and only narrows it: `mine=1` (the token's
owner created the meeting or takes part in it with the account: `meeting_participants.user_id`,
or a participant linked to the owner's own row of the people list, as
`Meetings::AccountParticipants` counts it; a contact of nobody's account or a name alone counts
for nobody; `Meeting.own_by`, a subquery, so each meeting is one row), the
search (`Meetings::ListQuery`, inside transcripts as well), the total and the page, in one order
over all projects. A row is the row of the project list plus `project` (`id`, `name`) and
`mine`; the list of a project and the single read carry neither. `q`, `page` and `per_page` by
the strict rule of the project list, `mine` empty or `1`, anything else (a list too) a 422
`invalid_input` before the organisation is looked up. ⚠️ The list reads through the policy
scope and asks no `show?` per row: the scope and `show?` agree on every grant, and the guard
compares, per organisation, the rows of all pages with the single reads of the same token, for
a token of two organisations as well. A change to either rule keeps that comparison green.
Guard: `spec/requests/api/v1/organisation_meetings_spec.rb` (`:ci_guard`).

`GET /api/v1/organisations/:organisation_id/people` and `.../people/:id` (People S3b) read
the people directory through `People::Lookup`, the object the assistant's `find_people` /
`get_person` and their MCP twins read as well: one rights question (the people right, 403
without it), one search, one field selection (a list row never carries contact details or
notes; the card carries the notes, MCP and the assistant never do). Only a token that
reaches every project of the organisation reads its directory: a token limited to some
projects, an organisation outside the token (a deactivated membership included) and a
missing one answer the same 404, as do a missing and an invisible person. The list pages
by 50, at most 100; a value outside is a 400, never cut. Guards:
`spec/requests/api/v1/people_spec.rb`, `spec/requests/api/mcp_people_spec.rb`,
`spec/requests/api/people_parity_spec.rb` (REST and MCP answer the same rows).

`GET /api/v1/people` and `GET /api/v1/people/:id` (API 1.19.0, 2026-12-06, capabilities
`all_people.list`, `all_people.show`; no MCP tool) are the web's `/people` for a token: one list
over the organisations of the token's owner and the card of one person, merged as that page
merges them for its owner (the account rule and the owner's own merges). One read,
`Api::V1::AllPeopleController` opens `People::AcrossOrganisations` with `reach:` (an organisation
contributes only when the token reaches it with every project: `Organisation.reached_with_every_project`,
a condition of the statement that finds the organisations, by the rule of the door above,
`PersonalAccessToken::Reach#every_project?`) and hands that reader to `People::MergedCard` (`across:`);
a card without it would read without the reach. ⚠️ The token card skips the web's action checks
(`include_actions: false`): it computes no edit, takeover or detachable, so a field taken from
them is always empty there (nil, `detachable` false). The card route takes the whole address as
`:id` (`format: false`): `<address>.json` names nobody and answers the 404. The door reads the
address in lower case, so ids in capitals open the same card; the shared parser of an entry
(`Meetings::ParticipantLinkChoice`) keeps a capitalised id unknown for every other door. `q` is
filtered in Rails request lines and logged redirect destinations, including values containing a raw
`;` (`config/initializers/filter_parameter_logging.rb`, guard
`spec/requests/directory_search_logging_spec.rb`). The people API returns a fixed JSON 400
for unreadable query parameters before Rails can log the parser exception. The separate `query` argument
of the MCP tool `find_people` is still visible in parameter logs.
Everything else is left out silently: no row,
no source, no count, no name. Read only; no 403: an `organisation_id` that does not contribute
and an id that names nobody shown answer the one 404, a parameter outside its form 400 (`per_page`
at most 100, never cut). A page beyond the end answers no rows with the number asked for and
the total, as the door of one organisation does (`hold_last_page: false`; the web page and the
conversations above the organisations hold it at the last page). The id of a row is the address
of its first source as listed: narrowed by `organisation_id`, that organisation's source. The
card is always the whole person and names the first source of all; the address of every source
opens it, so a client keeps the card's id. A detail field is keyed `detail:<key>` by
`People::FieldComparison.label_key`, the same for every language of the token's owner (the name
of a kind in any language is the kind: `detail:phone`). ⚠️ **The serializer copies named keys only**
(`Api::V1::AllPeopleSerializer`): no merge id, no holdings, lanes, edits, takeover or picture, and
a row has no contact details and no notes. ⚠️ **Who opens that reader stands in a closed list**
(part 3 of `spec/architecture/people_above_organisations_guard_spec.rb`): a call from the
assistant, MCP or a page of one organisation would hand its owner's merges to whoever reads the
answer. Guards: `spec/requests/api/v1/all_people_spec.rb`,
`spec/services/api/v1/all_people_serializer_spec.rb`, "the reach of a token" in
`spec/services/people/across_organisations_spec.rb`.

`GET /api/v1/organisations/:organisation_id/terms` (K4c, 2026-11-06, API 1.11.0, capability
`terms.list`) and the MCP tool `get_glossary` (MCP 0.18.0, `:mcp` only) read an organisation's
glossary through `Glossary::Lookup`, for a device that hands the terms to its speech recognition
and replaces learnt wrong forms before it sends. Only what works: confirmed terms, and at them the
heard forms of `TermCorrection.effective` (a confirmed term without one has an empty `heard`),
grouped by the compared form with the spelling last heard, `count` the sum of `replaced_count`,
`speakers` as refs of the people directory. The glossary right of the token's owner
(`GlossaryPolicy`, an active membership) or 403 with `reason: glossary_forbidden` (MCP `refused`,
the same reason and text). Unlike the people directory, a token limited to some projects is
answered: every term, the heard forms of its projects only, and a form without a project only for
a token that reaches every project. An organisation outside the token, a foreign, a missing and a
malformed one answer the same 404 (MCP `not_found`, also for a malformed id); a member deactivated in
an organisation the token names gets the 403 of the missing right instead (the reach still leaves that
organisation out, `PersonalAccessToken#deactivated_member_of?` only words the refusal), a removed
membership the 404; `project_id` puts the
forms of its project first, outside the organisation or the token the same 404. `people` and
`speakers` only with the people right (`PersonPolicy`), named as the directory names them to the
reader; whom it does not list counts in `count` alone. No meeting, place or corrector in the
answer. Pages by 50, at most 100, a whole number outside is a 400 (MCP `invalid_input`, the same text
after the same checks: the bounds are the reader's, not the tool schema's). The types stay the schema's:
a value of another type, `null` included, the MCP SDK refuses before any tool runs, in its own words,
as for every tool; a whole number written as `2.0` is one (JSON Schema's integer). Guards:
`spec/requests/api/v1/terms_spec.rb`, `spec/requests/api/mcp_glossary_spec.rb`,
`spec/requests/api/glossary_parity_spec.rb` (REST and MCP answer the same),
`spec/services/glossary/lookup_spec.rb`.

`POST /api/v1/tickets/:ticket_id/posts` (REST R3a) writes by the rule the MCP tool
`post_comment` writes by, `Posts::Comment`, through `Actors::SavePost` like the web form:
`post[format]` `html` (the default, the body stored as sent) or `plain` (literal text through
`Posts::PlainTextBody`: escaped, blank lines into paragraphs, single breaks into `<br>`). An
unknown format, one that is no string (read raw: strong parameters would drop a list and fall
back to html), NUL in a plain body and a plain body that converts to nothing answer 422
`validation_failed`/`invalid_input` with a text from `services.post_comment.*`, checked inside
the read gate. Without `format` the answer stays byte for byte: an empty body is the model's
refusal, after the write check, with every model message (the contract case `html_empty` was
recorded before R3a), and a JSON `false` as body counts as none, as before. Raw invalid bytes
in a form or JSON body never reach the rule (the 400 above); MCP refuses them. Only a multipart
part can name a charset of its own (`text/plain; charset=...`): `html` hands it to ActionText as
it came, as before (a Latin-1 comment keeps its letters), `plain` transcodes it to UTF-8, and a
`plain` part declared binary must hold UTF-8. An unexpected actor failure (`internal_error`) answers 500 without the exception's
text, every other failure 422 `validation_failed` as before; MCP answers `comment failed:
unexpected error`. ⚠️ A failure after the commit (an after_commit callback or a job enqueue
that raised) leaves the comment written: `Posts::Comment#save` counts it as saved, so REST
answers 201 and keeps its Idempotency-Key, and MCP returns the comment. Answered as an error,
a retry with the same key wrote it twice, because the key keeps only successes. Capability
`posts.plain`. Guards:
`spec/requests/api/v1/post_comment_format_spec.rb`, `spec/services/posts/comment_spec.rb`,
`spec/requests/api/mcp_plain_comment_spec.rb`, `spec/locales/token_rule_refusal_texts_spec.rb`
(the refusals of `Posts::Comment`, `TimeSessions::Booking` and `Tickets::Change`, the MCP texts and
the de and en keys are three lists kept by hand; the guard holds them together).

`POST /api/v1/tickets/:id/changes` (REST R3b, 2026-10-30, API 1.7.0, capability
`tickets.changes`) changes ONE thing by the rule the MCP tool `update_ticket` changes by,
`Tickets::Change`: `change[title]`, `change[status]` (a key of `meta.available_statuses`), or
`change[add_assignee_ids]` and `change[remove_assignee_ids]` (at most 50 each, `"me"` is the token
owner) against the current list. The kind is decided by the keys present, not their values. It
answers 200 with the ticket summary, like `PATCH /tickets/:id`, which stays as it is: its
`assignee_ids` REPLACE the list, and `gboyke/lalabase-mcp` relies on that. `parent_id` on that
PATCH reaches the model (`Ticket#parent_unchanged`, a saved ticket keeps its parent): another
parent or an empty value is a 422 `validation_failed`/`invalid_input`, the current parent is no
change, so a client may send back what it read. That PATCH writes and answers under the same row
lock in the authorized project (`locked_ticket` in the controller, since 2026-11-05: a move after
the rights check let it write into a project the caller may not write; guard
`spec/requests/api/v1/ticket_update_concurrency_spec.rb`). Status and assignees
go through `Actors::ApplyTicketChanges` like a board drag (a `TicketBulkRun` included), the title
through `Actors::SaveTicket` alone under a lock on the row in its project, so the side effects are
the web's and MCP's, once. Order: read-only token 403, then the read gate (missing, malformed,
foreign, out of reach, hidden: one 404, whatever the body), then `authorize :update?` (403, whatever
the body), and only then the input, so a refusal of it only ever answers a caller who may write. A
body Rails cannot read comes before the gate: a 400, the same for every ticket.
Input refused (mixed kinds, an unknown key, no `change`, the title rule, a list that is no list,
over 50, the same person in both lists, text that is no UTF-8): 422
`validation_failed`/`invalid_input`, a text from `services.ticket_change.*` that repeats nothing the
client sent. One difference to MCP is Rails', not the rule's: a JSON `null` in a list is gone before
the rule reads it, so `[id, null]` is `[id]` here and refused there; it names nobody either way.
Stopped by the project's state: 422 with `code: refused`, and `error` and `reason` the
same word (`value_not_allowed`, `user_not_assignable`, `no_status_field`, `validation_failed`), a
text from `services.ticket_change_failure.*` in `errors` and, for a title the model refuses, its
messages behind it. The code is named in the controller: `Api::V1::ErrorBody` alone would read
`validation_failed` as invalid input. Nobody is removed by a refused change, and a stale assignment
stays unless it is named. A ticket that moved or was deleted after the rights check answers the same
404. After the write commits, the response takes a fresh lock in that same project and reads
the whole summary under it, so a concurrent move cannot disclose destination data.
A failure the rule does not name answers 500 without its text. Guards:
`spec/requests/api/v1/ticket_changes_spec.rb`, `spec/requests/api/v1/ticket_changes_side_effects_spec.rb`
(the same trail as MCP), `spec/requests/api/v1/ticket_changes_concurrency_spec.rb`
(the response against a concurrent move), `spec/services/tickets/change_spec.rb`.

## Plugin API under construction

There is no compatibility guarantee until the changelog announces one.
Plugin project lists and ticket counts come from one reader,
`Lalabase::PluginApi::Reader#project_summaries`. It returns immutable values and
keeps all Active Record objects inside the core. Only the reader sets the tenant
for each organisation. It asks `ProjectPolicy::Scope` for visible projects,
`TicketPolicy::Scope` for ticket access and `Tickets::OpenWork` for counts.
Without ticket access, `tickets` is `nil`. Four zeroes mean a readable, empty list.

A plugin registers in `config.to_prepare` with `Lalabase::PluginApi.register(id, **manifest)`.
Nothing in Lalabase does so yet. The manifest is data: copied, checked and never run. `register`
raises for no value in it. A rejection is one log line and one `Rails.error` report for the
operator, and with a valid identifier the plugin stays in `Internal::Registry` with its reason.
Nothing calls it then, but Rails loads its gem and its locale files all the same. An identifier
registers once: the same data again are the same registration, other data are rejected and
reported, and the registry keeps the first registration as it was, accepted or not. The order of
the checks is in `Internal::Inspection#call`, the closed lists of keys, surfaces and data uses are
in `Internal::Manifest`, the names derived from the identifier in `Internal::Names`. Translations
are checked on files: at the first `to_prepare` of a boot I18n has not loaded them yet. A plugin is
off until the system setting `plugin.<id>.enabled` (`data_type` `boolean`) is `true`, which
`Internal::Switches.enabled` reads. Nothing behind `Internal` is part of the API.

A spec registers a fixture with `kit` after `require 'lalabase/plugin_api/test_kit'`. That file loads
in the test environment only and is left out of the autoloader (`config/application.rb`).
Guards: `spec/plugin_api/{registration,manifest,translations,assets,switches,test_kit,boot}_spec.rb`.

Guard of the reader: `spec/plugin_api/reader_spec.rb`. The public names and signatures are in
`spec/plugin_api/fingerprint.txt`, checked by `spec/plugin_api/fingerprint_spec.rb`.

---

## Admin: Operator Features Enter Only Through Slots

**Binding** (guard spec: `spec/architecture/admin_operator_boundary_guard_spec.rb`; runs through
the `spec/architecture/` directory entry in the CI guard list):

The admin area is being split (`doc/oss_core_split_plan.md` 5.5 through 5.7). 17 controllers remain
in the core for instance administration. Seven become a private engine loaded only by an internal process:
`accounts`, `account_discounts`, `price_lists`, `billing_lists`, `founder_signups`,
`founder_signup_settings`, `acquisitions`. Their routes do not exist in the public process or
on any other instance.

* **No core code calls a route of these seven controllers.** An `admin_account_path` in a
  core view does not render a dead link there; it **raises**, and the page is gone. The guard reads
  route names and paths from the router, not a word list, and recognizes three forms: the
  named helper, the polymorphic array (`[:admin, account]`) and the literal path
  (`'/admin/accounts'`, also in `.js`). Grep sees only **names**: `[:admin, record]` with
  an account in `record` is caught only by the request spec with an empty registry.
* **No exception list.** There was one, with the two founder-email templates; it has been
  empty and deleted since 22 September 2026.
* ⚠️ **A link from the core to the console is a stored URL, never a route.** The
  founder email renders in the public process and points to a console page under
  another host (tunnel). The operator therefore stores a template with a
  placeholder (`SystemSetting.founder_signup_console_url`, `%{account_id}`), and the core inserts
  only the ID. Empty means no link. Insertion uses replacement, **not**
  `Kernel#format`: that raises on a second placeholder or a stray percent sign,
  inside a mailer job, for a value someone typed weeks earlier.
* A core page that should display an operator section names a **slot**:
  `<%= admin_extension_slot(:user_sections, user: @user) %>`. A loaded extension registers a partial
  (`Lalabase::AdminExtensions.register`). Without a registration, the slot renders nothing.
* The slot list is a **closed constant** (`Lalabase::AdminExtensions::SLOTS`). A
  mistyped name raises instead of silently rendering nothing on a page where “nothing” is a
  valid state. A new slot means adding to the constant.
* **Register only in `config.to_prepare`.** `lib/` is autoloaded; a code reload
  replaces the registry, and `to_prepare` runs again afterwards.
* A core-page controller loads nothing displayed only by the console. The partial fetches it
  itself (reference: `Admin::Operator::UserBillingAccounts`).
* `spec/requests/admin/without_operator_extensions_spec.rb` pins how
  the public process serves the admin area: pages with an empty
  registry (`Lalabase::AdminExtensions.with_empty_registry`).

## What lalabase.com Claims About This Code

Since W3, public pages live in `gboyke/lalabase-website` and can no longer read this
code. **Three** guards in `spec/architecture/` preserve the connection, all automatically in the
CI guard list through its directory entry:

| Guard | Pins |
|---|---|
| `website_quoted_facts_guard_spec.rb` | **Values** quoted literally by a page: Devise `confirm_within`, `UnconfirmedSignupPurgeJob::RETENTION`, `AcquisitionSource::RETENTION`, `FounderSignup::REVENUE_BANDS`, the `path_prefix` default. The website keeps its copy in `CoreFacts` |
| `website_feature_claims_guard_spec.rb` | **Mechanisms** behind feature-page promises: no stopwatch, no monetary amounts, seven switches, only GitHub, chat does not write, … |
| `ai_provider_disclosure_guard_spec.rb` | **Which AI providers** the code can offer. The privacy policy in the other repository must formally name each of them; this is the half only this repository can answer |

* **Red never means only “code” here.** Either the change is wrong, or a sentence on a
  public page has just become untrue and must be rewritten there. The
  failure message names the file in the other repository.
* Every guard quotes the sentence it supports; the spec in the other repository names the example
  supporting it. Anyone changing a page can find the mechanism, and vice versa.
* ⚠️ **Do not delete these along with the pages in W6.** When the core removes its copies of the pages, the
  page specs go with them. These two remain: they are the only thing still tying a public
  promise to the code (`doc/oss_core_split_plan.md` § 11.4).

## Third-party licenses: every dependency is permissive

**Binding** (guard spec: `spec/architecture/third_party_license_guard_spec.rb`; runs through
the directory entry `spec/architecture/` in the CI guard list):

The core is AGPL-3.0-only and has one copyright holder. While every dependency is permissive, how this
project is licensed is that holder's decision alone. One dependency under GPL or AGPL alone
ends that, and a `bundle update` can bring one without anybody noticing.

| What | Rule |
|---|---|
| Gems (the installed bundle) | every declared license is on the allowlist: MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause, ISC, 0BSD, Ruby |
| npm packages (`package-lock.json`) | the same rule, without exceptions |
| Third-party code checked into the repository | every file has a `Path:` line in `THIRD_PARTY_NOTICES.txt`, and its section states a license from the same list (plus OFL-1.1 for fonts) |

* **Every** declared license has to be allowed, not one of them. A gemspec does not say whether
  its list is a choice (`ttfunk`: Ruby terms or GPL) or a sum (`nio4r`: MIT plus BSD for the
  bundled libev). A real choice is an entry in `GEM_EXCEPTIONS`, with the license taken and
  the reason.
* `GEM_EXCEPTIONS` only shrinks (nine entries on 2026-09-30). An entry holds while the gemspec
  declares what the entry recorded: a gem that changes its declaration turns red and has to
  be read again. An entry for a gem that left the lockfile, or that would pass on its own, is
  red as well.
* **Every gem of the lockfile is read**, not only the installed ones. A bundle installed
  without a group turns red instead of checking less. The three build tools that are
  installed on no platform we run stand in `NOT_INSTALLED`, read by hand.
* Red after a `bundle update` means: read the license text of the new gem. GPL or AGPL alone:
  find another gem.
* **What counts as checked-in third-party code:** everything git tracks under `vendor/`,
  `public/fonts/` and `app/assets/stylesheets/bootstrap-icons/`, and anywhere else a file
  named `*.min.js`, `*.min.css` or like a font, and a script or stylesheet under `app/` or
  `lib/` that opens with a license header. The paid theme scripts lived in `app/javascript`
  until #814, outside every vendor directory.
* **A notice is not a permit.** A new vendored file needs its name, version, source,
  `License:` and copyright line in `THIRD_PARTY_NOTICES.txt`, and the guard reads the
  `License:` line: a GPL file with a tidy notice is still red. A directory `Path:` may not lie
  above another entry (`Path: vendor/` would cover everything to come).
* **A copy brings no package manifest.** The manifests of the repository are `Gemfile`,
  `Gemfile.lock`, `package.json` and `package-lock.json` at the root; any other file a package
  manager reads (`MANIFEST_NAME`: npm, Bundler, Cargo, Go, Python, Composer) is red, in any
  directory. GitHub's dependency graph reads every manifest as ours. Until 2026-12-04 the
  `package.json` of Bootstrap Icons lay beside the icon font, and an advisory against one of
  its build tools, which nothing here installs, opened as an alert on this repository. From a
  copy, check in the files that are served and the license.
* ⚠️ **Not covered**, because no lockfile and no file name shows it:
  * what a gem carries inside itself: the Rust crates compiled into `commonmarker`, native
    libraries (the macOS build of `nokogiri` ships LGPL `libiconv`, the Linux build does
    not), the JavaScript inside `lexxy`, `turbo-rails` and `stimulus-rails`, the gems
    `brakeman` vendors;
  * system libraries loaded into the process (`libvips`, LGPL, through `ruby-vips`);
  * programs the application calls as separate processes (ImageMagick; for PDF previews
    Poppler or MuPDF);
  * a release that changes its license text and keeps its gemspec: an exception is tied to
    the declaration, not to the version;
  * single icon paths copied into views (Heroicons, Lucide) and locale files generated by
    gems (`devise`).

---

## Definition of Done

A change is done when:

* the specs of what it touches are green, and a spec for permissions, tenant boundaries or a
  fixed vulnerability carries `:ci_guard` and is listed (see “CI” under Build & Test Commands);
* a bug fix brought the failing test that reproduces it;
* `rubocop` reports no new offense and `bundle exec brakeman` no new finding; `erblint` adds no
  new offense (the full run has known drift);
* every new or changed user-facing text goes through `t()` and exists in German and English,
  also when only one language was discussed (see “Internationalization”);
* a new action has its policy, with a spec for somebody who may and one for somebody who may
  not. Whether a refusal is a 403 or the 404 of something that does not exist is the rule of
  its area (a conversation never answers 403).

---

## Common Scripts & Tools

* **Style guide**: Available in development at `/style-guide`
* **Server operations (backup, log retention)**: `ops/backup/` — production scripts, systemd units and logrotate configurations, plus restore instructions in `ops/backup/README.md`. These files are **not** deployed automatically: update **both** repository and server when changing them. **Our actual connection details are not stored here** (Storage Box subaccounts, hosts, key paths): scripts read them at runtime from `/etc/lalabase-backup/backup.conf` (template: `ops/backup/backup.conf.example`) and fail loudly without them.

---

## Authentication for Development
- Create a local demo account for development.
- **Demo from seeds** (fresh development database): `anna@example.com` (admin), `ben@example.com` (standard role), `clara@example.com` (project manager), `david@example.com` (viewer), `/admin` with `admin@example.com`, password for each: `lalabase-demo`

---

## Internationalization (i18n)

### Basic Rule
Do not hardcode user-facing strings in views, controllers, models or mailers; use `t()`.

### Locale Structure
* **Files**: View strings live per area in `config/locales/views/<area>.{de,en}.yml`
  (`tickets`, `ansichten`, `zeiterfassung`, `meetings`, `inbox`, `wissen`, `dokumente`, `hilfe`, `organisation`,
  `personen`, `glossar`);
  the rest (common/shared/layouts/devise/admin/components) in `views.{de,en}.yml`. Rails loads
  subdirectories automatically. The guard (`spec/locales/no_duplicate_keys_guard_spec.rb`)
  rejects cross-file duplicates with different values — every key has exactly ONE owner.
* **Key convention**: `views.organisations.<controller>.<action>.<key>` for views
* **Shared keys**: `views.organisations.<controller>.shared.<key>` for strings shared across partials
* **Flash messages**: `controllers.<controller>.<action>.<key>`
* **Models/validations**: `activerecord.errors.models.<model>.<key>`
* **Numbers/amounts**: `rails-i18n` is **not** included — formats are maintained manually
  under `number.*` in **both** `de.yml` and `en.yml`. Without the German branch,
  `number_to_currency` and similar helpers silently fall back to English Rails defaults, and the German
  interface displays “€14.50” instead of “14,50 €”. Never format prices manually; use
  `PriceHelper#format_price_cents` (guard: `spec/helpers/price_helper_spec.rb` pins both
  locales).
* **Enumerations**: For the same reason, `support.array` is maintained manually in `de.yml`
  **and** `en.yml`. Without the German branch, `to_sentence` joins items on German pages with
  “, and” (`Status, Priorität, and Titel` in the German UI), including every flash message that
  concatenates validation errors (guard: `spec/helpers/timeline_helper_spec.rb`).
* **Dates** (guard: `spec/architecture/locale_date_format_guard_spec.rb`): a date on a page
  goes through `l()` with a named format from `date.formats` / `time.formats`, never through
  `strftime` with a format of its own. strftime writes English month names on the German
  page, and a typed `%d.%m.%Y` is German on the English one. A literal format stays only
  where it reads the same in both languages (ISO dates, the clock, the stamp of a file name,
  month or day names alone through `l()`). The guard reads all of `app/`, the admin area too,
  and has no list of exceptions (51 formats in 29 files on 2026-10-18, none since 2026-12-17).
* **Prompts** (guard: `spec/services/lalabase/llm/prompts_spec.rb`): what the application tells
  a model on a person's behalf (summaries, meeting analyses, ticket suggestions, customer
  descriptions, the AI answer in a ticket) lives in `config/locales/prompts.{de,en}.yml` and is
  read through `Lalabase::Llm::Prompts.text` alone. **What a model writes for people is in the
  language of the person who asked for it** (`Prompts.language`, the request's `I18n.locale`:
  the profile language of the person signed in, a token's owner), whatever the language of the
  source. A job keeps the language of the request that enqueued it (Active Job carries the
  locale); one that nobody started runs in German. A stored text (a ticket summary) stays in
  the language of whoever caused it. ⚠️ Never a fixed language: on 2026-12-17 a constant made
  every AI text English, and it was reverted the next day (user decision). An instruction
  whose answer somebody reads names the language. The chat of the assistant answers in the
  language of the chat, and the translation of a message has its own target. Tool
  descriptions and protocol texts for a model (MCP, the assistant's tools, `project_rag`) are
  English in the code on purpose.
* **Both languages, always** (guard: `spec/locales/german_and_english_match_guard_spec.rb`):
  the key sets of `de` and `en` are equal, a sentence takes the same `%{values}` in both, and no
  word is read as a boolean (`Off`, `No` and `Yes` need quotes in YAML: the English page offered
  "false" for "Off" until 2026-12-17). A missing English key raises nothing, it shows the
  German sentence.

### A Request's Language (Since 20 August 2026, Core Version Since D5)

Public pages have lived in `gboyke/lalabase-website` since W6, and documentation in
`gboyke/lalabase-documentation` since D5. What remains here is the question of which language
the core uses in its response.

* **It is decided in `ApplicationController#switch_locale`**, an `around_action`
  before `authenticate_user!` (Devise translates its sign-in messages into the language in
  effect at that moment). Precedence: valid `?locale=`, signed-in user's profile language,
  remembered language of this session (`session[:public_locale]`), the language of the
  invitation the request names, `Accept-Language`, German.
  The invitation rung (since 4 December 2026) exists on two pages only, the acceptance page and
  the sign-up form with a token (`#invitation_default_locale`, overridden there, read through
  `Invitation.locale_for_token`). It is a default the inviter set, not a choice of the person:
  it is **never** remembered in the session, so the next page follows the usual order again.
  It stands below the remembered choice because a person who picks another language on the
  invitation page sends the form without `?locale=`, and above `Accept-Language` because the
  inviter knows the person and the browser of a shared machine does not. A new account starts
  in the language its form was shown in; an existing account keeps its profile. The mail is
  written in the invitation's language (`InvitationMailer`, `I18n.with_locale`), not in the
  language of the request that enqueued it. Guard: `spec/requests/invitation_language_spec.rb`.
  In demo mode (`LALABASE_DEMO=1`), `Lalabase::Demo::LOCALE` always takes precedence: the demo world is
  written in that language, and the shared account must not retain a choice
  (guard: `spec/requests/demo_mode_spec.rb`).
  A valid `?locale=` is remembered. Registration copies the form's language
  into the profile. Guard: `spec/requests/locale_per_request_spec.rb`.
  ⚠️ **There used to be one higher precedence level: the language in the PATH.** `/docs/:locale/…`
  were the last routes carrying it, and they disappeared with D5 (public
  pages took theirs with them in W6). No route can set `request.path_parameters[:locale]`
  anymore, so this level was deleted instead of retained without checks. Anyone building a
  route with a language in the path must restore it: read it first, and remember it like `?locale=`.
* ⚠️ `I18n.locale` is thread state and **outlives the request**. `switch_locale` sets it
  through `I18n.with_locale` and restores it afterwards; an action may change it inside that context
  (the language setting). Outside this context, for example in a controller that does not
  inherit from `ApplicationController`, it remains for the next request on the same
  Puma thread. This is exactly how registration and login received the previous request's
  language until 10 September 2026.
* The language comes from `request.query_parameters['locale']`, **not** `params`:
  `params` forces request-body parsing, and this callback runs on every
  controller, including mail webhooks with their external payloads.
* **I18n** determines which languages exist, no longer a table belonging to the public
  pages (`supported_locale`). Missing English text does not fail loudly:
  `config/initializers/i18n.rb` sets `fallbacks = [:de]`.

### Legal Information Belongs to the Operator, Not Us

The core hosts no legal pages and names our company nowhere. The operator's name and the
URLs of the legal notice, privacy policy and terms are stored in system settings
(`LegalIdentity`, four `SystemSetting` rows, one query per request through `Current`).

* Render **exclusively** through `legal_operator_credit`, `legal_page_link` and
  `legal_footer_links`. Without an operator name, the translated text
  `powered by Lalabase` appears; without a URL, no link appears.
* **Operators without their own website** enter text in the admin area; the instance serves
  it under `/legal/<page>` (`LegalPagesController`, Markdown, sanitized). An
  entered **URL takes precedence** over text.
* ⚠️ No core code reads the public website: no `StaticHelper` constant, no
  public legal route, no `static.*` text. Guard:
  `spec/architecture/app_legal_identity_guard_spec.rb`, **without an exception list**.
* Two further guards pin what lalabase.com claims about this code — see
  the dedicated section.

### The Core Does Not Advertise Our Cloud

**Binding** (guard spec: `spec/architecture/app_operator_claims_guard_spec.rb`; runs through
the `spec/architecture/` directory entry in the CI guard list):

Visitors to pages before sign-in do not know whose instance they are on. Anything stated
there must be something the **operator** can say, not just us. Until 20 September 2026, every
sign-in page said “Hosting in Germany | DPA included”, the panel's window bar showed
`lalabase.app/inbox`, and registration offered our founder discount.

The guard checks the I18n areas of the seven pages before sign-in against five patterns
(examples retain the German words matched by the guard):

| Pattern | Example |
|---|---|
| Our domain | `lalabase.app`, `lalabase.com` |
| Hosting location | `Deutschland` (“Germany”), `Germany`, `hosted` |
| Contract with us | `AVV`, `DPA` (data processing agreement), `Auftragsverarbeitung` (“data processing”) |
| Price or discount | “50 %”, “14,50 €” |
| Payment terms | `Rechnung` (“invoice”), `kündbar` (“cancelable”), `Abo` (“subscription”) |

Also the markup itself: no `lalabase.*` in `app/views/devise/**` or the auth layout.
The instance name comes from `request.host`.

* ⚠️ **`app_legal_identity_guard_spec.rb` does NOT cover this.** It looks for `StaticHelper::`,
  public legal routes and `t('static.`. These texts lived under `views.devise.*` because
  their keys had been copied specifically from the pricing page so they would no longer be named
  `static.*`. The promise moved with them. Two guards, two questions: one keeps the core
  separate from the **website**, this one from our **business**.
* **No exception list.** There was one, with one entry, and the founder discount left the
  registration form on 20 September 2026. An empty list invites the first new entry.
* ⚠️ **Markup is read with ERB tags stripped out**
  (`AppOperatorClaimsGuard.literal_text`). Otherwise, `<%= index + 1 %>` reads as “1 %” and
  triggers the price pattern, and every comment explaining a removed promise triggers
  that promise's own pattern.
* An auth page's eyebrow text names a **state** (“Account locked”, “Confirmation missing”),
  never a promise.

### For Every New Feature / Change
0. **Change existing text** → ALWAYS both languages. A wording change to
   German text without the English version is unfinished and goes unnoticed:
   the key exists, the page renders, only the sentence is stale. This applies even when
   only the German page was discussed (user instruction, 21 August 2026).
1. **New strings** → write as a `t()` call immediately, add the key in German + English locales
2. **Change existing views** → check for remaining hardcoded strings and extract them at the same time if present
3. **JavaScript strings** → through ERB interpolation (`<%= t("...") %>`) in `.js.erb` or via `data-*` attributes
4. **Confirmation dialogs** → keys under `views.confirm.<key>` in both locales

### Example
```erb
<%# ✅ Correct %>
<h1><%= t('views.organisations.tickets.index.title') %></h1>
<%= link_to t('views.organisations.tickets.shared.back'), tickets_path %>

<%# ❌ Incorrect — hardcoded string %>
<h1>Tasks</h1>
<%= link_to "Back", tickets_path %>
```

