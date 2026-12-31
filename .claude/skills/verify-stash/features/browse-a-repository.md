# Browse a repository

Stash archives a git repository with its history. A person reads its README and its files in Stash, and downloads one file or all of them.

## Sub-features

- `repo-archive` archives a GitHub repository with the `git` and `github` captures.
- `repo-browse` lists the files and shows one.
- `repo-download` downloads one file as it was committed.

## How to get to it (user POV)

- Archive the URL of a repository, then choose `Browse the files` on the archive page.
- The archive page shows the README and links to it.

## Driving it with stash-verify

Preconditions: the run is launched, and `git` is on `PATH`. The machine can reach `https://github.com/octocat/Hello-World`, which has one file, `README`.

- **Archive it.** The archive page has a `git` capture and offers the files.

  ```sh
  "$SV" drive repo-archive <<'RUBY'
  sign_in "Archie Archivist"
  visit "/archives/new"
  fill "URLs", "https://github.com/octocat/Hello-World"
  click "Archive"
  see "Archiving https://github.com/octocat/Hello-World"
  gone "Captures are running", within: 180
  see "Browse the files"
  shot "01-done"
  RUBY
  "$SV" db repo-archive "SELECT c.method_name, c.status, c.error, a.revision FROM captures c JOIN archives a ON a.id = c.archive_id WHERE a.kind = 'repo'"
  ```

- **Read a file.** The file page shows the text of `README`, and the download holds the same text. The commit on the list is the head of the live repository.

  ```sh
  "$SV" drive repo-browse <<'RUBY'
  sign_in "Vic Viewer"
  visit "/archives"
  click "https://github.com/octocat/Hello-World"
  click "Browse the files", within: "Open original"
  see "The files of the repository as archived"
  shot "01-files"
  click "README"
  see "Hello World!"
  shot "02-file"
  expect "the download has the text", download("Download").include?("Hello World!")
  RUBY
  git ls-remote https://github.com/octocat/Hello-World HEAD
  ```

## Gotchas

- A run has no GitHub token on purpose, so the `github` capture uses the open API: 60 calls an hour for each address. When it fails with `blocked`, the archive is `partial` and the `git` part still counts.
- `repo-archive` also makes a `page` capture, so it takes longer than a page.
