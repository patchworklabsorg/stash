# Stash

Stash is the Patchwork Labs archive. It takes a URL and keeps a durable copy of what was there: web pages, GitHub and other git repositories, presentations and documents, videos and photo posts. Patch apps call it when a member submits a project, so a reviewer can see what was submitted even after the member changes or deletes it. People with the `archivist` role can also archive a URL, or a list of URLs, by hand. A follow archives a URL again on a schedule while a project runs, and the timeline page shows the copies in time order. The project page shows every URL of one project together.

- Design: [docs/design.md](docs/design.md)
- API for patch apps: [docs/api.md](docs/api.md)
- Deploy contract: [docs/deploy.md](docs/deploy.md)

## Stack

Rails 8.1 on Ruby 4.0, server-rendered ERB with Tailwind in the Patchwork look (see [Look](#look)), GoodJob for the captures, Active Storage for the files, Weave for sign-in. The capture tools are headless Chromium (through Ferrum), git, the GitHub API, yt-dlp, gallery-dl and LibreOffice.

## How an archive happens

```mermaid
sequenceDiagram
  participant K as Krater (or a person)
  participant S as Stash web
  participant J as Stash worker
  participant N as The URL
  K->>S: POST /api/v1/archives {url}
  S-->>K: 201 {id: arc_..., status: queued}
  S->>J: ArchiveJob
  J->>N: HEAD (what does it serve?)
  J->>J: Router picks the methods, makes the captures
  J->>J: CaptureJob per method: Chromium, git, yt-dlp, ...
  J->>N: fetch
  J->>J: store artifacts (Active Storage), update status
  K->>S: GET /api/v1/archives/arc_...
  S-->>K: 200 {status: done, captures: [...]}
```

## Development

Needs Ruby 4.0 (`.ruby-version`), Bun, Docker (for Postgres), git, and for the capturers you want to try: Chrome or Chromium, yt-dlp, gallery-dl, LibreOffice.

```sh
cp .env.example .env            # STASH_AUTH_MODE=dev is set; add BROWSER_PATH for the page capturer
docker compose up -d            # Postgres on localhost:5436
bin/setup --skip-server         # gems, bun, database
bin/dev                         # server on :3000, Tailwind, GoodJob
```

On a Mac, point Ferrum at Chrome in `.env`:

```sh
BROWSER_PATH="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
```

Open <http://localhost:3000>, pick the dev sign-in, sign in as Archie Archivist, and archive a URL.

The first time, the `stash` schema does not exist in the local database. `bin/setup` runs `db:prepare`, which loads `db/central_schema.rb`; its first line creates the schema.

## Checks

```sh
bin/rails test
bin/rubocop
npx @herb-tools/linter && npx @herb-tools/formatter --check
bin/brakeman --no-pager && bin/bundler-audit
docker build -t stash .         # the production image (docs/deploy.md)
```

Tests never call the network. `FakeWeave` in `test/support` stubs Weave; `FakeCapturer` stands in for the capturers.

## Sign-in and roles

Weave OIDC. The roles come from the `roles` claim:

| Role | Can |
|---|---|
| `viewer` | open archives, download artifacts |
| `archivist` | also archive a URL by hand (or with the bookmarklet at `/help`), run an archive again, and start a follow |
| `admin` | also delete an archive (with a reason), see the staff-only results of completed projects at `/results`, and open the jobs dashboard at `/admin/jobs` and the event log at `/admin/events` |

Patch apps use the API with a Weave `client_credentials` token with the scope `stash`.

## Data

Stash uses `patchwork-central`, schema `stash`. Models inherit `CentralRecord`. Migrations go in `db/central_migrate`. Stash stores a requester's Weave `sub` only, never a name or email.

Every record has a public id: `arc_` archives, `cap_` captures, `art_` artifacts, `fol_` follows, `evt_` events to patch apps, `aud_` audit events. Routes hold the encoded id without the prefix; the pages and the API show the full id. Nothing exposes a database id.

## Look

The web UI follows the Patchwork design guide (internal-docs, `design/`). The apps share the fonts, the Lucide icons, the patch hues, the state colors, the class names and the behavior. Each app has its own cloth. These are the choices of Stash:

| Choice | Stash |
|---|---|
| Idea | The linen shelf. A quilter's stash is the cloth that they keep: folded, stacked and easy to find |
| Lead patch | Sky, the blue patch: buttons, links and the current place |
| Ground | A cool pale blue, with white cards. Dark blue-black in the dark theme |
| Shell | A dark shelf along the left side. The current place is a cloth pulled out of it: it has the color of the page and joins it. On a phone the places are a bar at the bottom |
| Shape and density | Small radii, solid lines, no shadows on cards, tight table rows. It is a tool that people scan |
| Signature | The folds: the colored edges of the cloth under a pile (`.stack`). Only under the archive list, the timeline of a URL, and the card of a focus or error page. The mark beside the name is the same pile |

The guide names the lead tokens after the lead patch of Weave. In Stash `grape` is only the patch, so `grape`, `grape-deep`, `grape-soft` and `on-grape` of the guide are `lead`, `lead-deep`, `lead-soft` and `on-lead` here. `shelf`, `shelf-raised`, `on-shelf` and `on-shelf-soft` are only in Stash.

⌘K (Ctrl+K) opens the command bar (`shared/_command_bar`): the pages that the person can open, the theme, sign out, and a search of the archives. Add a new page there too.

A time on a page goes through `time_label` (`TimeHelper`). It shows in the time zone of the reader's browser, with the UTC time in the title. A day that a person picks (the date filters, the end of a follow) is a day in that zone too, and `zone_hint` names the zone next to the field. The API and the logs stay in UTC.

A color is a token of `app/assets/tailwind/application.css`. The error pages in `public/` and the README frame load no stylesheet, so they hold a copy. `test/lib/look_test.rb` checks the copies and the contrast of the text.

## Agent sessions

[Entire](https://entire.com) records Claude Code and Codex sessions in this repo when its CLI is installed, and uploads them on `git push`. From a clone of this repo they go to a private repo.

**If you work from a fork, they go to your fork, and a public fork makes your transcripts public.** To stop the upload, run this once in the clone before you push. It covers every worktree:

```sh
entire configure --checkpoint-push-policy manual
```
