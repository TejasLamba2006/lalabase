<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/readme/lala-assistant-dark.svg">
    <img src=".github/readme/lala-assistant-light.svg" width="760" alt="Lala, the Lalabase mascot, asks the assistant how many hours went into the shop relaunch in September. The answer: 38.5 hours across 12 tickets, most of it checkout and payment, with the tickets and the time list as sources.">
  </picture>
</p>

<h1 align="center">Lalabase</h1>

<p align="center">
  <strong>A self-hosted project brain for devs and customers.</strong><br>
  <sub>RUBY ON RAILS · POSTGRESQL</sub>
</p>

<p align="center">
  <a href="https://github.com/lalabase/lalabase/releases/latest"><img src="https://img.shields.io/github/v/release/lalabase/lalabase?label=release" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-blue" alt="License: AGPL-3.0-only"></a>
  <a href="https://lalabase.com/docs/en/self-hosting/getting-started/overview"><img src="https://img.shields.io/badge/docs-lalabase.com-blue" alt="Documentation"></a>
  <a href="https://demo.lalabase.com"><img src="https://img.shields.io/badge/demo-live-brightgreen" alt="Live demo"></a>
</p>

The shared space for client projects, from the first call to production: requirements, meetings,
tickets, docs and time tracking, with an AI assistant that answers from your own project data and
cites its sources. Your client works in the same space, from the first requirements to bug reports
and the docs for running the software after go-live. Free on your own server, or hosted by us in
Germany.

**[Try the live demo](https://demo.lalabase.com)**: no sign-up, the login is on the page, and
everything resets every night.

[Website](https://lalabase.com/en) · [Self-hosting](https://lalabase.com/docs/en/self-hosting/getting-started/overview) ·
[Cloud pricing](https://lalabase.com/en/pricing) · [Changelog](CHANGELOG.md) · [Roadmap](ROADMAP.md)

<table>
  <tr>
    <td width="50%" valign="top">
      <a href=".github/readme/ticket-assistant.png"><img src=".github/readme/gallery/ticket-assistant.png" width="400" alt="A ticket open in Lalabase with the assistant beside it. The ticket is the question's reference; the answer says who works on it and what is still open, and cites the ticket, a comment and a meeting."></a><br>
      <strong>Ask about a ticket.</strong> The answer cites the ticket, a comment and a meeting.
    </td>
    <td width="50%" valign="top">
      <a href=".github/readme/meeting-assistant.png"><img src=".github/readme/gallery/meeting-assistant.png" width="400" alt="A meeting with its summary, action items and transcript, and the assistant beside it answering what was agreed, with the meeting and a ticket as sources"></a><br>
      <strong>Ask about a meeting.</strong> Summary, action items and transcript next to the answer.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <a href=".github/readme/board.png"><img src=".github/readme/gallery/board.png" width="400" alt="The tickets of a project as a board with the columns New, In Progress and Resolved"></a><br>
      <strong>Tickets as a board</strong> or a list, with your own statuses per project.
    </td>
    <td width="50%" valign="top">
      <a href=".github/readme/time.png"><img src=".github/readme/gallery/time.png" width="400" alt="The time list of the week: hours per person and ticket, day by day"></a><br>
      <strong>Time tracking per ticket.</strong> Every session billable on its own.
    </td>
  </tr>
</table>

Click a picture for the full size. The pictures show the same invented company as the
[live demo](https://demo.lalabase.com).

In production for customers since September 2025. This repository starts with the first public
release, 2026.10.0; [more under Status](#status). If Lalabase is useful to you, a star helps
others find it.

## What it does

- **Clients and projects.** One organisation per client, any number of projects below it.
  Clients get their own access, and roles decide what they see.
- **Tasks.** As a list or a board, with the statuses, priorities and fields you define per
  project.
- **Time tracking.** Several sessions per ticket, each one billable on its own, with exports
  for the invoice.
- **Documentation.** Notes and documents in the project, and a folder in your GitHub repository
  becomes the project's docs.
- **Meetings.** Transcript, AI summary and the tasks that follow from it.
- **AI assistant.** One question across tickets, docs, time and meetings, or about the one ticket
  or meeting you are looking at, answered with its sources.
- **Your data, your AI.** The AI stays off until you switch it on. Then you pick the provider:
  OpenAI, Anthropic, Google Gemini through Vertex AI in the EU, Mistral, IONOS, OVHcloud, or any
  OpenAI-compatible endpoint, including a model in your own network. No project data goes to a
  provider you did not choose.
- **MCP server and REST API.** Connect Claude, Cursor or your own agent with a personal access
  token: list, create and update tickets, comment, log time, search the knowledge base, read the
  inbox, and look things up in the indexed code of your repositories.
- **Terminal client.** [Lalabase CLI](https://github.com/lalabase/lalabase-cli) is a separate
  program for macOS and Linux, for people who live in the terminal: work through the inbox, read
  and answer tickets, book time, hand a ticket to Claude Code and keep an eye on the running agents.

## Built with

Rails 8.1 on Ruby 4, PostgreSQL with pgvector for the assistant's search, Hotwire (Turbo and
Stimulus) with ViewComponent and Tailwind, and no React. Background jobs run on Solid Queue.
Non-trivial writes go through command objects (`app/services/actors/`), tenants are kept apart
with `acts_as_tenant`, and the project's own rules are enforced by guard specs in CI
(`spec/architecture/`) rather than by review comments. More in [DEVELOPMENT.md](DEVELOPMENT.md).

## Who it is for

Software agencies, freelancers and small software companies that work on projects for clients
and want their project data, and the AI that works on it, under their own control. Lalabase
replaces the usual mix of ticket tool, wiki, time tracking, chat and reporting spreadsheets.

Most teams come from Redmine, Jira, OpenProject, Asana or spreadsheets. The website
[compares Lalabase with each of them](https://lalabase.com/en/comparison), starting with what
the other tool does well.

## Two ways to run it

| | Your own server | Our cloud |
|---|---|---|
| Cost | Free under AGPL-3.0. You pay for the server. | Monthly, see [pricing](https://lalabase.com/en/pricing) |
| Operation, updates, backups | You | Us, hosted in Germany, with a DPA |
| Features | All of them, with each release | All of them, always current |
| AI | Your own key or your own model | The provider you choose |

### Self-host with Docker

You need a server with at least 2 vCPU, 4 GB RAM and 20 GB disk, Docker 24 or later with
Docker Compose v2, and a domain pointing at it.

```bash
git clone https://github.com/lalabase/lalabase.git && cd lalabase
git checkout "$(git describe --tags --abbrev=0)"   # the latest release, not main
cp .env.docker.example .env      # fill in the values it asks for
docker compose up -d             # pulls the image of that release
docker compose exec web bin/rails lalabase:setup
```

`compose.yml` starts the application, a job worker, PostgreSQL with pgvector, Valkey and Caddy,
which fetches a TLS certificate for `LALABASE_HOST`. If a proxy of your own terminates TLS, drop
the `COMPOSE_PROFILES=tls` line. Each release has an image `ghcr.io/lalabase/lalabase:<version>`
for linux/amd64 and linux/arm64, and the `compose.yml` of the release pulls it. To build the image
from your checkout instead, use `compose.build.yml` (see its first lines).

The guide covers installation, configuration, AI keys, backups and updates, in English and
German: [lalabase.com/docs](https://lalabase.com/docs/en/self-hosting/getting-started/overview).
We help with the installation on request: hello@lalabase.com.

### Try it on your own computer

The same steps work without a server, a domain or a mail account. In `.env`, fill in the keys
and the database password as the file describes, then change three things:

```bash
LALABASE_HOST=localhost:3000
LALABASE_FORCE_SSL=false
# and delete the line COMPOSE_PROFILES=tls
```

After `lalabase:setup`, sign in at <http://localhost:3000/admin> and create your first user
there. A user created by the admin needs no confirmation mail, so the mail settings can stay as
they are.

## Status

Lalabase has been developed since October 2024: more than 2,300 commits and about 970 pull
requests, in production for customers since September 2025. This repository starts with the first
public release, 2026.10.0. The earlier history stays private, because it holds customer data
and details of our servers. Development continues here, in the open.

## License and contributing

Lalabase is licensed under the **GNU Affero General Public License, version 3 only**
(SPDX: `AGPL-3.0-only`). Later versions of the license do not apply unless a release says so.
The full license text is in [LICENSE](LICENSE). Contributions are also available under the
[Apache License 2.0](LICENSES/Apache-2.0.txt); their commits end with the line
`License: Apache-2.0`.

Bug reports and ideas are welcome as issues, questions in the
[discussions](https://github.com/lalabase/lalabase/discussions), and pull requests from
anybody. Only the maintainer merges, once every check is green. For a larger change, an issue
first saves you time. Details in [CONTRIBUTING.md](CONTRIBUTING.md#issues-and-pull-requests).
Bundled third-party components keep their own licenses, listed in
[THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt).

The license covers the code, not the name or the logo. A modified version or a service built on it
goes by its own name: [TRADEMARKS.md](TRADEMARKS.md).

The license covers the code. It grants no rights to the name Lalabase, and none to Lala, the
mascot in `.github/readme/lala-*.svg`: the figure is not covered by the AGPL, all rights are
reserved, and it may not be copied, modified or used outside this repository.

Working on the code: stack, setup, releases and where things live are in
[DEVELOPMENT.md](DEVELOPMENT.md).
