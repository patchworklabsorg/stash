---
name: verify-stash
description: Launch a throwaway Stash (the Rails web app and API of this repo), drive it in a real browser as an admin, archivist or viewer, and save proof. Use to check that a change works for a user, to reproduce a bug, to take screenshots of a page, or when a task asks to verify, run or prove behavior and not only run tests.
---

# Verify Stash

`scripts/stash-verify` starts a new, empty Stash with its own database and ports, and drives it as a person in Chrome or as a patch app over HTTP. Run it from the root of the checkout:

```sh
SV=.claude/skills/verify-stash/scripts/stash-verify
```

What to drive is in [features/README.md](features/README.md): one file for each feature, with commands to copy. Read the file of the feature that you check.

## Launch

```sh
"$SV" launch
```

It ends with `OK` when a person can sign in. It uses the Postgres of `docker compose` on port 5436 and starts it when it is down. It creates and migrates the database, builds the JavaScript and the CSS, and starts the server and a stand-in for Weave. The code is the one of this checkout. A changed view or class is live on the next request. After a new migration, a JavaScript or CSS change, or a commit, run `stop` and `launch` again.

It needs the setup of the README (`bin/setup --skip-server`), Docker, and Chrome or Chromium (`BROWSER_PATH` names another one).

Two runs can go side by side, also in one checkout: give each its own name with `export VERIFY_RUN=<a-z0-9_>` (default `main`). Set it again in each shell call when your shell does not keep it: without it, `stop` stops `main`. A second `launch` of the same name is refused: another session can own that run, so take another name and leave it alone.

## Doctor

```sh
"$SV" doctor
```

It changes nothing. It checks that both processes are the ones this run started, that Stash answers on its port, that the checkout is at the launched commit, and that the sign-in page and the database work. Run it first when something looks wrong. The log is in `tmp/verify/<run>/server.log`.

## Drive

A browser script is Ruby on stdin. It stops at the first step that fails and exits 1.

```sh
"$SV" drive archive-note <<'RUBY'
sign_in "Archie Archivist"
visit "/archives/new"
fill "URLs", "https://www.iana.org/help/example-domains"
shot "01-form"
click "Archive"
gone "Captures are running", within: 120
see "page.mhtml"
shot "02-done"
RUBY
```

| Step | What it does |
| --- | --- |
| `sign_in "Vic Viewer"` | signs in on the dev sign-in page, as a new session. It waits when Stash limits the sign-ins (about 6 a minute) |
| `visit "/path"` | opens a page, and fails on a 429 or a 5xx |
| `click "Name"`, `click "Name", within: "text"` | presses a visible button, link or disclosure by its full name. `within` is a text of its row, card or form |
| `fill "Label", "value"`, `pick "Label", "Option"` | fills a field, picks an option |
| `see "text"`, `gone "text"`, `within: seconds` | waits until the page shows it, or does not (15 s) |
| `see_in_frame "Title", "text"` | waits for the text in the frame with that title |
| `asked "text"` | fails when the browser did not ask this. A question is always answered with yes |
| `download "page.txt"` | downloads a link, saves the file as proof, returns its bytes |
| `rows`, `text`, `path` | the cells of the table, the text of the page, its address |
| `expect "what", condition` | fails when the condition is false |
| `shot "name"` | saves the page as proof |

The other commands:

```sh
"$SV" api my-proof GET "/api/v1/archives?url=https://example.com/"   # token verify-app; VERIFY_TOKEN= for none
"$SV" db my-proof "SELECT url, status FROM archives"                 # read-only
"$SV" days 7                                                         # everything gets 7 days older
"$SV" look                                                           # runs the follow job now, waits for its jobs
"$SV" old-text https://example.com/ "Another text"                   # the live page now counts as changed
```

`days`, `look` and `old-text` stand in for time and for a change of a site. Use them to get to a state, never as the proof of it.

## Evidence

Everything goes to `tmp/verify-evidence/<run>/<time of the launch>/<id>/` (`VERIFY_EVIDENCE` sets another folder for `tmp/verify-evidence`). The folder is not in git. `stop` prints the path, and while the run is up you get it with:

```sh
EV=$("$SV" evidence)
```

- `drive` writes `script.rb`, `transcript.txt`, and for each `shot` a full-page PNG and a `.txt` with the address, the accessibility tree and the text. A failed step leaves `failure.png` and `failure.txt`. A new `drive` of the same id replaces them all.
- `api` and `db` write numbered files with the call and the answer.

A proof is good when all of this is true:

- It uses the path of a real user: the page or the API, not a Rails runner or a changed row.
- It shows the action and the state after it. Open the PNG and look at it.
- It checks the effect in a second place: `db`, a downloaded file, another page.
- The only stand-ins are the dev sign-in and the fake Weave, so it proves nothing about the real Weave. Captures use the real network and the real Chrome.

## Cleanup

```sh
"$SV" stop
```

It stops the two processes that the run started, drops the run's database, and deletes the run's stored files. The evidence stays. Run it after a failed launch or drive of your own too. Never stop a run that you did not launch. Delete the evidence yourself when nobody needs it. Never stop a server by its name: another session can own it.

## Helpers

- `scripts/stash-verify`: the only one to call. Without arguments it prints its commands.
- `scripts/verify_browser.rb`: the steps of `drive`. Add a step here when a page needs one.
- `scripts/fake-weave`: answers the token checks of the API. `launch` starts it.

A run ignores the GitHub token, the event clients and the yt-dlp settings of `.env`, so it cannot accept an invitation or send an event.

When the app changes, change the feature file in the same PR.
