# Stash verification map

This folder is the maintained source for how to prove what a user of Stash sees. Read this page before you drive the app, then use the matching feature file as the recipe.

## Baseline preconditions

- A run is launched, and `stash-verify doctor` says `OK`. A new run has no archive.
- The feature files use two names for the paths. Set them first, in the root of the checkout:

  ```sh
  SV=.claude/skills/verify-stash/scripts/stash-verify
  EV=$("$SV" evidence)
  ```

- The journeys of one file run in its order, in one run. Different files can use one run, but `days` in [follow-a-page](./follow-a-page.md) moves every date in it.
- The machine can reach the public pages that a file names.
- Never drive a Stash that this run did not start.

## Driving conventions

- People: `Ada Admin`, `Archie Archivist`, `Vic Viewer`, and `Nora Norole` who has no role. Each `drive` starts signed out.
- Use the words on the page: the label of a field, the name of a button. Do not use a CSS selector.
- When a name is on the page twice, say which one: `click "Stop", within: "<text of its row, card or form>"`.

## Proof and skip reporting

- Save a `shot` before and after the action.
- `gone` passes on a page that is broken or empty. Put a `see` for the right page before it.
- After a change, check a second view: `db`, the list page, or the audit log.
- Name the feature id and the entry point with each proof.
- Report a journey that you could not run with the command and the reason. A pass through another entry point does not cover it.
- When a journey fails, find out why. Do not weaken it to make it pass.

## Feature entry contract

A feature file has a title, one paragraph for what the user sees, and four H2 sections in this order: `Sub-features`, `How to get to it (user POV)`, `Driving it with stash-verify`, `Gotchas`.

## Features

- [Archive a URL](./archive-a-url.md): one URL, a list of URLs, refusals, and who can do it.
- [Read an archive](./read-an-archive.md): the viewer, downloads, a rerun, a delete and the audit log.
- [Follow a page](./follow-a-page.md): the timeline, the weekly copy, a change, the comparison and the stop.
- [Browse a repository](./browse-a-repository.md): the captures of a git repository and its files.
- [API for patch apps](./api.md): tokens, archives and follows.

Not mapped yet: search and filters, the command bar, projects, the admin status and events pages, event delivery, documents, videos, galleries, Hugging Face repositories, and the real Weave sign-in.
