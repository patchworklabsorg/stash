# Read an archive

A signed-in person opens an archive, reads the stored copy in the viewer and downloads the files. An archivist runs the captures again. An admin deletes an archive with a reason, and the audit log keeps it.

## Sub-features

- `read-view` shows the stored page in a frame, without the live site.
- `read-download` downloads a file as it was stored.
- `read-rerun` makes new captures and keeps the old ones.
- `read-delete` deletes an archive with a reason, for admins only.

## How to get to it (user POV)

- Choose the URL of an archive in the list on `/archives`.
- On the archive page: `View the archived page`, the name of a file, `Run again`, or `Delete`.
- `/admin/audit` shows deletes and reruns to an admin.

## Driving it with stash-verify

Preconditions: `archive-one` of [archive-a-url](./archive-a-url.md) passed in this run.

- **Read and download as a viewer.** The frame shows the page, and the download has the text of it. A viewer has no `Run again` and no `Delete`.

  ```sh
  "$SV" drive read-view <<'RUBY'
  sign_in "Vic Viewer"
  visit "/archives"
  click "https://example.com/"
  see "page.txt"
  gone "Run again"
  gone "Delete"
  text = download("page.txt")
  expect "the stored text is not empty", text.strip.length > 20
  click "View the archived page", within: "Open original"
  see_in_frame "Archived copy of https://example.com/", text.strip.lines.first.strip
  shot "01-viewer"
  RUBY
  ```

- **Check the download against the database.** The hash of `download-page.txt` is the `sha256` of the row.

  ```sh
  shasum -a 256 "$EV/read-view/download-page.txt"
  "$SV" db read-view "SELECT filename, byte_size, sha256 FROM artifacts WHERE filename = 'page.txt'"
  ```

- **Run it again.** The browser asks first. The archive runs again and ends as `done`, and the database has attempt 1 and attempt 2.

  ```sh
  "$SV" drive read-rerun <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives"
  click "https://example.com/"
  click "Run again"
  asked "Run every capture again?"
  see "Captures are running"
  shot "01-running"
  gone "Captures are running", within: 120
  see "page.mhtml"
  shot "02-done"
  RUBY
  "$SV" db read-rerun "SELECT method_name, attempt, status FROM captures ORDER BY attempt"
  ```

- **Delete it as an admin.** The browser asks first. The list no longer has the archive, and the audit log has the reason.

  ```sh
  "$SV" drive read-delete <<'RUBY'
  sign_in "Ada Admin"
  visit "/archives"
  click "https://example.com/"
  fill "Reason", "verify run delete"
  shot "01-before"
  click "Delete"
  asked "Delete this archive and its files?"
  see "Deleted"
  shot "02-list"
  visit "/admin/audit"
  see "verify run delete"
  shot "03-audit"
  RUBY
  "$SV" db read-delete "SELECT action, subject_type, reason FROM audit_events ORDER BY created_at"
  "$SV" db read-delete "SELECT COUNT(*) FROM archives WHERE url = 'https://example.com/'"
  ```

## Gotchas

- `read-delete` removes what the other journeys here need. Run it last.
- An archive page can hold `View the archived page` twice: in the header and in the capture. Say which one with `within:`.
- A rerun adds captures and never deletes one. The page shows the newest attempt only, so check the old one in the database.
