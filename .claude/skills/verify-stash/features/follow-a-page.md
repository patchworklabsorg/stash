# Follow a page

An archivist follows a URL until a day. Stash looks at it on a schedule and makes a new archive when it changed, or once a week when its text did not change. The timeline shows every archive of the URL and why the follow made it.

## Sub-features

- `follow-start` starts a follow and makes its first archive.
- `follow-unchanged` keeps no copy when the text is the same.
- `follow-weekly` keeps a copy after a week without a change.
- `follow-changed` keeps a copy when the text changed, and compares the two.
- `follow-stop` stops the follow and keeps its archives.

## How to get to it (user POV)

- Choose `Timeline` on an archive page, or open `/archives/timeline?url=<url>`.
- On the page of an archived repository, use the follow form there.
- A patch app sends `follow` or calls `/api/v1/follows`: see [api](./api.md).

## Driving it with stash-verify

Preconditions: the run is launched, and nobody follows `https://example.net/` in it. `days` and `look` stand in for the clock and for the job that looks at the follows that are due. Without them, Stash looks at a follow each 15 minutes. The code that looks, compares and archives is the real one.

- **Start it.** A person archives the page and follows it from its timeline, which shows an `active` follow. The first look makes the first archive of the follow, so the timeline then has two.

  ```sh
  "$SV" drive follow-start <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives/new?url=https://example.net/"
  click "Archive"
  gone "Captures are running", within: 120
  click "Timeline"
  see "Nobody follows this URL"
  fill "Follow until", (Date.today + 60).iso8601
  shot "01-form"
  click "Follow"
  see "Following https://example.net/"
  see "active"
  shot "02-following"
  RUBY
  "$SV" look
  ```

- **Two days later, nothing changed.** The timeline says `no change of the text` and still has two archives.

  ```sh
  "$SV" days 2
  "$SV" look
  "$SV" drive follow-unchanged <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives/timeline?url=https://example.net/"
  see "no change of the text on"
  expect "two archives", rows.size == 2
  shot "01-timeline"
  RUBY
  ```

- **A week later, nothing changed.** The newest archive says `weekly copy`.

  ```sh
  "$SV" days 7
  "$SV" look
  "$SV" drive follow-weekly <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives/timeline?url=https://example.net/"
  see "weekly copy"
  expect "three archives", rows.size == 3
  shot "01-timeline"
  RUBY
  ```

- **The text changed.** `old-text` gives the newest archive another text, so the live page is the changed one. The newest archive says `text changed`, and the comparison shows the old line.

  ```sh
  "$SV" old-text https://example.net/ "This line is from the older copy."
  "$SV" days 2
  "$SV" look
  "$SV" drive follow-changed <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives/timeline?url=https://example.net/"
  see "text changed"
  expect "four archives", rows.size == 4
  shot "01-timeline"
  click "Compare with the one before", within: "text changed"
  see "This line is from the older copy."
  shot "02-compare"
  RUBY
  ```

- **Stop it.** The browser asks first. The timeline says `requested`, the reason of the stop, and keeps the archives.

  ```sh
  "$SV" drive follow-stop <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives/timeline?url=https://example.net/"
  click "Stop"
  asked "Stop this follow?"
  see "Stopped following https://example.net/"
  visit "/archives/timeline?url=https://example.net/"
  see "requested"
  expect "four archives", rows.size == 4
  shot "01-stopped"
  RUBY
  "$SV" db follow-stop "SELECT f.stop_reason, f.archives_count, a.follow_reason, a.status FROM follows f JOIN archives a ON a.follow_id = f.id ORDER BY a.created_at"
  ```

## Gotchas

- The timeline of a URL that Stash never archived and nobody follows is a 404. Archive the page first.
- `days` moves every archive, follow and audit event of the run, so run other journeys that check a date in another run.
- A page is looked at once a day. `look` without `days` before it does nothing to a page that has an archive.
- `days` past the end day of the follow ends it at the next look.
- An admin who stops the follow of an app must fill `Reason to stop`. The archivist's own follow needs none.
