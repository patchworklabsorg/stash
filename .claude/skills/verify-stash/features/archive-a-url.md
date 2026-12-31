# Archive a URL

An archivist gives one or more URLs, and Stash captures each one: its files, a copy to read and a screenshot. A list of URLs opens a batch page that says what is new, what is already archived and what is refused.

## Sub-features

- `archive-one` archives one URL and shows the captures as they finish.
- `archive-batch` takes one URL per line and sorts them into new, recent and refused.
- `archive-refuse` refuses a private address and text that is no URL.
- `archive-rights` lets only archivists and admins archive.

## How to get to it (user POV)

- Choose `Archive a URL` in the side bar, or open `/archives/new`.
- Use the bookmarklet of `/help`, which opens `/archives/new?url=<url>`.
- A patch app sends the URL to the API: see [api](./api.md).

## Driving it with stash-verify

Preconditions: the run is launched and has no archive of the URL. The machine can reach `https://example.com/`.

- **Archive one URL.** The archive page opens with `Archiving <url>.`, says `Captures are running`, and updates itself to `done` with five files.

  ```sh
  "$SV" drive archive-one <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives"
  click "Archive a URL", within: "Archives Archive a URL"
  fill "URLs", "https://example.com/"
  fill "Note", "verify run"
  shot "01-form"
  click "Archive"
  see "Archiving https://example.com/"
  shot "02-started"
  gone "Captures are running", within: 120
  see "page.mhtml"
  see "page.txt"
  see "verify run"
  shot "03-done"
  visit "/archives"
  expect "the list has the archive as done", rows.any? { |row| row.join(" ").match?(/example\.com.*done|done.*example\.com/) }
  shot "04-list"
  RUBY
  ```

- **See what is stored.** One `page` capture is `done`, and each file has a size.

  ```sh
  "$SV" db archive-one "SELECT a.url, a.status, c.method_name, c.status, f.role, f.filename, f.byte_size FROM archives a JOIN captures c ON c.archive_id = a.id JOIN artifacts f ON f.capture_id = c.id ORDER BY a.created_at, f.filename"
  ```

- **Archive a list.** The batch page names the two refused lines, the URL of the first journey under `Archived in the last 24 hours`, and the new one under `New archives`.

  ```sh
  "$SV" drive archive-batch <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives/new"
  fill "URLs", "https://example.com/\nhttps://example.org/\nhttp://127.0.0.1/secret\nnot a url"
  click "Archive"
  see "Refused"
  see "New archives"
  shot "01-batch"
  sections = text.split(/(?=Refused|Archived in the last 24 hours|New archives)/)
  under = ->(heading) { sections.select { |section| section.start_with?(heading) }.join }
  expect "the private address and the text are refused", under["Refused"].match?(/127\.0\.0\.1.*not a url|not a url.*127\.0\.0\.1/)
  expect "example.com is the recent one", under["Archived in the last 24 hours"].include?("https://example.com/")
  expect "example.org is the new one", under["New archives"].include?("https://example.org/")
  RUBY
  ```

- **Try it as a viewer.** The side bar has no `Archive a URL`, and the form answers `403: Not allowed`.

  ```sh
  "$SV" drive archive-rights <<'RUBY'
  sign_in "Vic Viewer"
  visit "/archives"
  see "Everything Stash keeps, newest first."
  gone "Archive a URL"
  shot "01-list"
  visit "/archives/new"
  see "403: Not allowed"
  gone "URLs"
  shot "02-refused"
  RUBY
  ```

## Gotchas

- `NetworkGuard` refuses every private address, so a page on `localhost` cannot be the test page. Use a public one.
- `Archiving <url>.` only proves that the archive exists. The proof is `done` with its files.
- The text of `https://example.com/` can change. Do not check for a sentence of it.
- The network can fail. When a capture is `failed`, read its error on the archive page before you call it a bug.
