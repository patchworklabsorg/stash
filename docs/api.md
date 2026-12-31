# API

The archive API for patch apps, such as Krater. JSON over HTTPS. Every request carries a Weave `client_credentials` token with the scope `stash`:

```
Authorization: Bearer <token>
```

Stash checks the token with Weave's introspection endpoint. The answers:

| Status | Body | Meaning |
|---|---|---|
| 401 | `{"error":"invalid_token"}` | no token, or Weave says it is not active |
| 403 | `{"error":"insufficient_scope"}` | the token has no `stash` scope |
| 503 | `{"error":"weave_unavailable"}` | Weave did not answer. Retry |
| 429 | `{"error":"rate_limited"}` | more than 120 requests a minute with one token. Wait `Retry-After` seconds |

Every time in an answer is in UTC, as ISO 8601 with `Z`. Send a time with an offset, `Z` or `±hh:mm`. A date in `from` or `to` is a day in UTC. Only the Stash pages use the time zone of the reader.

## Check access first

```
GET /api/v1/access?url=https://github.com/someone/project
```

Before a patch app takes a GitHub repository URL from a person, it can ask whether Stash can read the repository. Stash asks the GitHub REST API with its own token (pwlbot's, `deploy.md`). The patch app never needs a GitHub token. A collaborator invitation gives pwlbot access only once pwlbot accepts it, so on a 404 Stash accepts a pending invitation of pwlbot to that repository, and asks again.

```json
{
  "url": "https://github.com/someone/project",
  "result": "needs_access",
  "bot": "pwlbot",
  "hint": "Stash cannot read this repository: it is private, or it does not exist. If it is private, invite pwlbot to it with read access, or make it public, then submit it again."
}
```

| `result` | Meaning | What the patch app does |
|---|---|---|
| `readable` | GitHub shows the repository to Stash. `hint` is `null` | take the URL |
| `needs_access` | GitHub answers 404: the repository is private and `bot` cannot read it, or it does not exist. GitHub answers the same for both | refuse the URL, and show `hint` to the person |
| `not_checked` | not a GitHub repository URL, or GitHub did not answer (a rate limit, an error, a timeout) | take the URL; the archive tells later |

`bot` is the GitHub account to invite, or `null` when Stash has no GitHub token (then only public repositories can be archived). A missing `url` is `422` `{"error":"url_required"}`. Stash answers in about 10 seconds at most. Treat a timeout, a `5xx` or a `429` from Stash as `not_checked`: never refuse a URL because Stash did not answer. A `readable` answer is cached for 10 minutes and a `needs_access` answer for 30 seconds, so ask again after the person invites the bot, and expect up to 30 seconds' delay. This endpoint allows 20 requests a minute per token, inside the general limit.

## Archive a URL

```
POST /api/v1/archives
Content-Type: application/json

{
  "url": "https://github.com/someone/project",
  "note": "Ganymede submission by PWL5A1B2C3D4",
  "reference": { "patch": "ganymede", "project": "<the patch app's own project id>", "submission": "<the patch app's own submission id>" },
  "follow": { "ends_at": "2027-03-01T00:00:00Z" }
}
```

- `url` is required: an `http` or `https` URL, at most 2048 characters.
- `note` is optional, at most 2000 characters. It shows on the archive page.
- `reference` is optional, a flat JSON object of strings. Stash stores it as given and shows it on the page. The search box on the archive list matches its values (not its keys), so a person can find every archive of one project or member by typing an id. Send `reference.project` (the project id in your app, at most 200 characters) with every archive and follow: Stash groups them by your `client_id` and that id on one project page, `/projects?app=<client_id>&project=<id>`. An archive without it is not on that page. `reference.submission` makes the call idempotent: a second `POST` from the same app with the same `submission` and the same URL (after normalization) returns the first archive with `200`.
- `follow` is optional, an object. It also starts a follow of the URL (below), so an app that does not start and stop follows itself needs one call only. The follow belongs to the caller and gets the same `reference`. `ends_at` has the rules of `POST /api/v1/follows`: an ISO 8601 time, at most 365 days ahead, and `{}` gives 90 days. `watch` is optional there too. A follow that the caller already has for the URL and `reference.project` is renewed. The answer has the follow in `follow`; without the field in the request, the answer has no `follow`. An idempotent second call does not renew or restart the follow: it returns the follow as it is, and starts one only when there is none.

Answers:

| Status | Meaning |
|---|---|
| 201 | a new archive. The body is the archive (below), with `status` `queued` and no captures yet |
| 200 | the archive already existed for this `submission` and URL |
| 422 | `{"error":"invalid","details":[...]}`: the URL is not `http(s)`, its host is or resolves to a private or internal address, a field is too long, or `follow` is not an object or has a bad `ends_at` or `watch`. Stash saves nothing |
| 403 | `{"error":"client_not_allowed"}`: the request has `follow`, and the token cannot own one (see "Follow a URL") |
| 413 | the body is larger than 16 KB |

## One archive

```
GET /api/v1/archives/arc_4k8xJm2pN9qW
```

```json
{
  "id": "arc_4k8xJm2pN9qW",
  "status": "done",
  "url": "https://github.com/someone/project",
  "normalized_url": "https://github.com/someone/project",
  "host": "github.com",
  "kind": "repo",
  "reference": { "patch": "ganymede", "project": "prj_123", "submission": "krater-submission-123" },
  "note": "Ganymede submission by PWL5A1B2C3D4",
  "created_at": "2026-11-08T05:00:00Z",
  "completed_at": "2026-11-08T05:01:12Z",
  "page_url": "https://stash.patchworklabs.org/archives/arc_4k8xJm2pN9qW",
  "previous_revision": "0123456789abcdef0123456789abcdef01234567",
  "history": "continues",
  "source_state": "live",
  "source_checked_at": "2026-11-15T05:03:00Z",
  "problem": null,
  "captures": [
    {
      "id": "cap_...", "method": "github", "status": "done", "error": null, "error_code": null,
      "started_at": "...", "finished_at": "...",
      "artifacts": [
        { "id": "art_...", "role": "metadata", "filename": "github.json", "content_type": "application/json",
          "byte_size": 48213, "sha256": "...", "download_url": "https://stash.patchworklabs.org/artifacts/art_..." }
      ]
    },
    { "id": "cap_...", "method": "git", "status": "done", "error": null, "error_code": null, "artifacts": [ "..." ] },
    { "id": "cap_...", "method": "page", "status": "failed", "error": "ToolFailed: Chromium: ...", "error_code": "tool_failed", "artifacts": [] }
  ]
}
```

`status` is one of `queued`, `running`, `done`, `partial` (some captures failed), `failed`. Poll until `completed_at` is set, or wait for the `archive.finished` event (see "Events"). A capture's `status` is `queued`, `running`, `done`, `failed` or `skipped`.

`completed_at` is always set in the end, so a client can poll without a limit of its own. When Stash loses a job, the archive finishes as `failed` or `partial` once it has gone without progress for three times `CAPTURE_TIMEOUT` or once `HUGGINGFACE_TIMEOUT`, whichever is longer, and an hour (two hours with the defaults), with the code `unexpected`. Time that a job waits for a worker comes on top: such an archive is late, not lost. When no method applies to the URL, Stash adds a `page` capture, so the list of captures can grow while the archive runs.

`previous_revision` and `history` are for a git repository that Stash archived before. `previous_revision` is the commit of the newest earlier archive of the URL whose git capture was done before this one started, or `null` when there is none. The git capture sets both, so read them when `completed_at` is set.

| `history` | Meaning |
|---|---|
| `continues` | the earlier commit is in the history of this archive's default branch |
| `rewritten` | it is not: a force-push or a new repository replaced it, or the default branch is now a branch without it. The earlier archive still holds the old commits, unless it was deleted |
| `null` | nothing to compare: no earlier commit, not a git repository, or git gave no answer |

`source_state` says if the original is still at the URL. Stash looks at each URL at most once a week, so a new archive starts with what the last look at its URL said, or with `unknown`. A finished capture other than `page` makes it `live` at once. `source_checked_at` is the last time the source gave the answer in `source_state`, or `null` before the first answer.

| `source_state` | Meaning |
|---|---|
| `live` | the source answered |
| `gone` | two looks in a row, a week apart, found nothing at the URL (404, 410 or 451), or no such host name. Stash holds what is left |
| `not_public` | two looks in a row were told that the source is private or gone. GitHub, other git hosts and Google Docs answer the same for both, so read it as "gone or private" |
| `unknown` | no look yet, no answer that says anything, or a video or post host that answers `200` for a deleted item too |

A look that gets no answer (a timeout, a `5xx`, a refusal of the archiver) changes nothing.

A person can run an archive again from its page. The archive keeps its `id`, and the answer keeps its shape: `captures` has one entry for each method, the newest run of it, with a new `cap_...` id. `status`, `problem` and `completed_at` follow those captures: `status` goes back to `queued` and `completed_at` to `null` until the new run finishes. Until the new captures exist (a few seconds), `captures` and `problem` still show the earlier run. `previous_revision` and `history` change only when a new git capture is done. The files of an earlier run stay stored: a `download_url` that you kept still works, and the archive page lists them under "Earlier runs".

### When a capture fails

A failed capture carries `error` (the message, for a log) and `error_code` (the reason, for your code). A failed `page` capture can have `artifacts`: when the page answers with a 4xx or 5xx, Stash keeps the error page. Do not show those files as a good copy. The archive carries `problem`: the failed capture that matters most to the person who submitted the URL, or `null` while nothing has failed. Show `problem.hint` to that person, and `problem.message` to whoever debugs.

```json
"problem": {
  "code": "not_public",
  "method": "document",
  "message": "NotPublic: Google answered 404 for the Google Slides deck: it is not shared with anyone with the link, or it does not exist. Ask the owner to share it, then run the archive again.",
  "hint": "The source is private. Ask the owner to share it with anyone with the link, or to send a public URL, then run the archive again."
}
```

When Stash has a GitHub token (`deploy.md`), the `not_public` hint also says: for a GitHub repository, invite pwlbot with read access.

| `error_code` | Meaning | Who fixes it |
|---|---|---|
| `not_public` | the source needs a sign-in or a share: a private repository that pwlbot cannot read, a Google document that is not shared with anyone with the link, a private video | the submitter: invite pwlbot to the GitHub repository with read access, share it, or send a public URL |
| `not_found` | nothing is at the URL: 404, 410, a deleted video, a repository that is gone (with a GitHub token, a gone GitHub repository is `not_public`: GitHub answers the same for both) | the submitter: send the right URL |
| `private_address` | the URL, or a redirect or a link the capture followed, points to a private or internal address (`NetworkGuard`) | the submitter: send a public URL |
| `blocked` | the host refused the archiver: 403, 429, an anti-bot wall | nobody; try again later |
| `too_large` | the file passed `CAPTURE_MAX_BYTES`, or a Hugging Face repository passed `HUGGINGFACE_MAX_BYTES` or 1,000 large files | Stash's operators, or a smaller source |
| `timeout` | the capture ran past `CAPTURE_TIMEOUT` (`HUGGINGFACE_TIMEOUT` for `huggingface`) | try again; then Stash's operators |
| `tool_failed` | the tool failed and nothing more specific is known, or the page answered with another HTTP error, such as a 500 (`error` has the status) | try again; then Stash's operators |
| `unexpected` | Stash itself hit an error | Stash's operators |

The codes come in that order of importance: when two captures fail, `problem` names the one with the earlier code. A `partial` archive with a `problem` of `not_public` means Stash kept what it could (often the `page` capture of the sign-in wall) and the source still needs the owner's action. Run the archive again from its page after the fix.

`download_url` needs a signed-in person: it is a Stash page URL that redirects to a short-lived storage URL. An app that needs the bytes should ask for that later; today the API gives the checksums and the sizes. Page URLs hold the id without its prefix (`/archives/4k8xJm2pN9qW`); the API accepts both forms.

An unknown id answers `404 {"error":"not_found"}`.

## The archives of a URL, or by filter

```
GET /api/v1/archives?url=https://github.com/someone/project
GET /api/v1/archives?app=<client_id>&status=failed&from=2026-12-14
```

```json
{ "archives": [ { "...the archive shape above..." } ], "total": 1 }
```

Newest first, 50 on a page. `total` counts every match, and `page` (from 1) gets the next ones. The call needs a `url` or at least one filter; a blank `url`, or neither, is `422` `{"error":"url_required"}`. All the parameters apply together, and a blank filter does not filter.

| Parameter | Value |
|---|---|
| `url` | the URL. It is normalized before the lookup, so `?utm_source=` and a trailing slash do not matter |
| `q` | the search term of the archive list: a part of the URL, host, note or a `reference` value |
| `kind` | `page`, `repo`, `document`, `video`, `gallery` or `file` |
| `status` | `queued`, `running`, `done`, `partial` or `failed` |
| `error_code` | the `code` of the archive's `problem` (the table above) |
| `failed_method` | a capture method whose newest attempt failed: `page`, `git`, `github`, `huggingface`, `document`, `video`, `gallery` or `file` |
| `host` | a host name. `youtube.com` and `www.youtube.com` find the same archives; other subdomains do not match |
| `app` | the `client_id` of the patch app. An archive that a person added to a project of the app has it too |
| `via` | what made the archive: `request` (a patch app sent it), `person` (on a Stash page) or `follow` |
| `from`, `to` | the creation time. A date (`2026-12-14`) is a whole day in UTC, and both ends are included. An ISO 8601 time with an offset, `Z` or `±hh:mm` (`2026-12-14T08:00:00Z`), is exact |
| `reference[project]`, `reference[patch]` | the value in the archive's `reference`, in full |

The list has the archives of every app, not only the caller's: add `app` to get one app's. A value that is not valid, such as an unknown `status`, a bad date or another `reference` key, is `422` `{"error":"invalid","details":[...]}`, never a filter that is ignored. The archive list page (`/archives`) takes the same parameters, except `url`, but reads a date in `from` or `to` as a day in the time zone of the reader. A link to the page that must show the same archives to everyone uses a time with an offset.

## Follow a URL over time

A follow archives a URL again and again until it ends, so a reviewer can see how a project grew. Each copy is a normal archive (the shapes above), with the follow's `reference` minus `submission`. The design doc (`design.md`, "Follows") has the schedule.

```
POST /api/v1/follows
Content-Type: application/json

{
  "url": "https://github.com/someone/project",
  "reference": { "project": "prj_123" },
  "ends_at": "2027-03-01T00:00:00Z",
  "watch": "all"
}
```

- `url` is required.
- `reference` is optional and free-form. `reference.project` keys the follow: one follow per caller, URL and project. The same call again renews that follow: it sets the new end time and starts a stopped or ended follow again. A follow that stopped at 100 archives (`archive_limit`) stays stopped, and the answer says so. `201` for a new follow, `200` for a renewal.
- `ends_at` is optional, ISO 8601, in the future and at most 365 days ahead. Without it the follow lasts 90 days. Stash stops the follow at that time by itself, so a client that does not drive needs this one call only.
- `watch` is optional: what makes a new archive of a git repository. `default` is a new head commit on the default branch. `all` is any branch or tag that is added, moved or removed, so work on a feature branch and a new tag count too. Pull requests and the branches `gh-pages`, `dependabot/*` and `renovate/*` never count, unless one of them is the default branch. A new follow without `watch` gets `default`, and a renewal without it keeps the value it has. It changes nothing for a source that is not a git repository. A repository with more than 100,000 branches and tags, or more than 8 MB of their names and commit ids, is too large for `all`: then it gets one archive a day, changed or not.

The answer:

```json
{
  "id": "fol_4k8xJm2pN9qW",
  "state": "active",
  "url": "https://github.com/someone/project",
  "normalized_url": "https://github.com/someone/project",
  "reference": { "project": "prj_123" },
  "watch": "all",
  "ends_at": "2027-03-01T00:00:00Z",
  "stopped_at": null,
  "stop_reason": null,
  "next_check_at": "2026-12-20T18:00:00Z",
  "last_checked_at": null,
  "last_unchanged_at": null,
  "archives_count": 0,
  "last_archive_id": null,
  "created_at": "2026-12-20T12:00:00Z",
  "timeline_url": "https://stash.patchworklabs.org/archives/timeline?url=https%3A%2F%2Fgithub.com%2Fsomeone%2Fproject"
}
```

`last_checked_at` is the last look at the source. `null` before the first look, and again after a call that starts a stopped or ended follow again or that changes `watch` of an active one, until the next look.

`last_unchanged_at` is for a followed page: the last time that Stash captured the page and found the same text as in the last archive, and made no new archive. `null` when that did not happen since the last archive.

| `state` | Meaning |
|---|---|
| `active` | Stash looks at a git repository, on any host, every 15 minutes. It makes a new archive when the head commit of the default branch (with `watch` `all`, any branch or tag) changed and then stayed the same for 30 minutes, or 6 hours after the first change when the pushes do not stop. Two such archives are at least 6 hours apart, and more once the follow has made 50 of its 100 archives. Any other source, and a repository whose host gives no answer, gets one a day. A web page is captured once a day, and gets a new archive when its visible text changed, or when its last archive is 7 days old. A change of pictures, of a frame, of a canvas or of a link target alone waits for that weekly copy, and is not kept when the follow ends or stops first. The weekly copies count towards the 100 archives. A follow with 90 archives makes no more of them, so that the last ones are left for changes of the text. A failed archive is tried again once a day, and after 3 failures in a row once a week or when the source changes |
| `stopped` | the owner stopped it (`stop_reason` `requested`), or it made 100 archives (`archive_limit`) |
| `ended` | its end time passed (`stop_reason` `ended`) |

A bad URL, end time or `watch` answers `422 {"error":"invalid","details":[...]}`.

```
GET    /api/v1/follows/fol_4k8xJm2pN9qW
GET    /api/v1/follows?url=https://github.com/someone/project
DELETE /api/v1/follows/fol_4k8xJm2pN9qW
```

The list has the follows of the URL, by any caller, newest first, at most 50. `DELETE` stops the follow and answers the follow; only the caller that started it can stop it (`403 {"error":"not_owner"}`). The archives stay. Stash archives nothing for the follow after that, also not a push that it saw a short time before: to keep the last state, send `POST /api/v1/archives` too.

A token without a `client_id`, or with the `client_id` `stash` (the owner of the follows that archivists start), cannot start or stop a follow: `403 {"error":"client_not_allowed"}`.

## The results of a completed project

A patch app can keep the results of a completed project for its own staff: models, metrics, logs. Stash holds a record of them, so staff find them next to the archives of the same project. The record is metadata only. The files stay in the app's storage, and Stash never fetches them.

Only Stash's admins see a record: on the results page (`/results`), its search, the project page and the count on the archive list. A viewer and an archivist cannot tell that it exists. No API call reads a record, also not for the app that made it.

```
PUT /api/v1/results/<your own project id>
Content-Type: application/json

{
  "url": "https://krater.patchworklabs.org/admin/archives/5f0c...",
  "reference": { "patch": "ganymede", "project_title": "Rover" },
  "files": [ { "name": "jobs/1/outputs/model.pt", "size_bytes": 48213, "sha256": "<64 hex digits>" } ]
}
```

- The project id is the same one that you send as `reference.project` with an archive, at most 200 characters. Escape it for a URL path. It cannot hold a `/`.
- `url` is required: your page of the results, at most 2048 characters. Your app checks who opens it. Stash refuses a URL with a query, a fragment or a password, because a signed storage URL has its signature there. Never send one.
- `files` is required: the whole list, at most 20,000 files, each with its `name` (at most 1024 characters), its `size_bytes` and its `sha256`. Stash adds up the total size and drops any other key.
- `reference` is optional: a flat JSON object of at most 30 strings, each at most 2048 characters. The page shows it and the search matches its values. Stash sets `project` in it. `project_title` is the title of the page.

Stash never holds a signed storage URL. In a file name and in the reference it cuts the query of a URL, and a signature parameter such as `X-Amz-Signature` or `sig`, and leaves the `?`. In `url` and in the project id it refuses them.

The call is idempotent on the project id: the first one makes the record, and each later one replaces all its values.

```json
{
  "id": "res_4k8xJm2pN9qW",
  "project": "prj_123",
  "url": "https://krater.patchworklabs.org/admin/archives/5f0c...",
  "reference": { "patch": "ganymede", "project_title": "Rover", "project": "prj_123" },
  "files_count": 1,
  "total_bytes": 48213,
  "created_at": "2026-12-30T05:00:00Z",
  "updated_at": "2026-12-30T05:00:00Z",
  "page_url": "https://stash.patchworklabs.org/results/4k8xJm2pN9qW"
}
```

```
DELETE /api/v1/results/<your own project id>
```

removes the record. Send it when you remove the results.

| Status | Meaning |
|---|---|
| 201 | a new record |
| 200 | the record was there, and it has the new values |
| 204 | `DELETE` removed the record |
| 404 | `{"error":"not_found"}`: `DELETE` found no record of yours. Treat it as done |
| 403 | `{"error":"client_not_allowed"}`: the token has no `client_id` of its own (see "Follow a URL over time") |
| 413 | the body is larger than 8 MB |
| 422 | `{"error":"invalid","details":[...]}`. Stash changes nothing |

## Events

Stash can tell a patch app at once when something changed, so the app does not have to wait for its next poll. Polling keeps working. An app that gets no events only learns later.

The endpoint of each patch app and its signing secret are in Stash's environment (`deploy.md`). A request cannot name an endpoint: the API takes no callback URL. Ask Stash's operators to add the app's `client_id`, its URL and a secret. Staging and production have their own endpoints and secrets.

Stash sends a `POST` with a JSON body:

```json
{
  "id": "evt_4k8xJm2pN9qW",
  "type": "archive.finished",
  "created_at": "2026-12-22T05:01:12Z",
  "data": { "archive": "arc_4k8xJm2pN9qW", "status": "partial", "problem": "not_public", "follow": null }
}
```

The body holds ids and states only. Read the rest with `GET /api/v1/archives/<id>` or `GET /api/v1/follows/<id>`.

| `type` | When | `data` |
|---|---|---|
| `archive.finished` | an archive of the app has all its captures, a follow's archive too. An archive that runs again sends a new event each time it finishes, with the same `archive` id | `archive`, `status` (`done`, `partial`, `failed`), `problem` (the `code` of the archive's `problem`, or `null`), `follow` (the follow that made it, or `null`) |
| `follow.archived` | a follow of the app started a new archive. `archive.finished` comes when that archive has its captures | `follow`, `archive` |
| `follow.history_rewritten` | an archive of a follow of the app finished, and its `history` is `rewritten`: the default branch no longer has the commit of the archive before it. It comes with `archive.finished`, once for each run whose git capture found the rewrite. `GET` the archive for `previous_revision` | `follow`, `archive` |
| `follow.stopped` | a follow of the app stopped: the app stopped it, an admin did, its end time passed, or it reached the archive limit | `follow`, `state` (`stopped`, `ended`), `stop_reason` (`requested`, `ended`, `archive_limit`) |

Events go only to the app whose `client_id` made the archive or the follow. Ignore a `type` that you do not know: more can come.

| Header | Value |
|---|---|
| `Content-Type` | `application/json` |
| `X-Stash-Event` | the `type` |
| `X-Stash-Event-Id` | the `id`, the same on each try |
| `X-Stash-Timestamp` | the Unix time of this try, in seconds |
| `X-Stash-Signature` | `sha256=<hex HMAC-SHA256>` of `<timestamp>.<body>`, with the app's secret as the key. Weave's webhooks use the same format |

### Verify an event

1. Read the raw body before you parse it.
2. Compute the HMAC of the timestamp, a dot and the raw body, and compare it with `X-Stash-Signature` in constant time.
3. Refuse the request when the timestamp is more than 5 minutes from now.
4. Drop an event whose `id` you already handled. An event can arrive twice.

```ruby
expected = "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{raw_body}")}"
valid = ActiveSupport::SecurityUtils.secure_compare(expected, signature) &&
        (Time.now.to_i - timestamp.to_i).abs <= 300
```

Read the `type` and the `id` from the body. The signature covers the body and the timestamp, not the other headers.

### Delivery

Answer with a `2xx` status in less than 10 seconds, and do the slow work after the answer. Stash reads only the status code. Any other status (a redirect too), an error or a timeout is a failed try. Stash tries again after 1 minute, 5 minutes, 15 minutes, 1, 2, 4, 8 and 8 hours: 9 tries in about 23 hours. Then it gives up. So events can arrive late and out of order: take the present state from `GET`, not from the order of the events. After a long outage, poll once.

## Capture methods

| Method | What it keeps |
|---|---|
| `page` | the rendered page as MHTML, the same page as one HTML file (`view`, shown in Stash's viewer), a full-page PNG, a print PDF, the visible text (`page.txt`, role `metadata`; left out when the page shows no text) |
| `github` | the repository record, README, releases, last 100 commits and contributors, from the GitHub API |
| `huggingface` | each large file (weights, Parquet shards) of a Hugging Face model, dataset or Space at the head of the default branch, as an `original` with its path as the filename, and the Hub's record with the list of all files (`huggingface.json`). All large files or none: a repository past the limit fails with `too_large` |
| `git` | a mirror clone as a git bundle, the list of refs, a zip of the files at HEAD (with Git LFS files and submodules filled in; for Hugging Face, the LFS files are in the `huggingface` capture) and the list of those files |
| `document` | the document as served (`.pptx`, `.docx`, `.pdf`, a Google export) and a PDF rendition |
| `video` | the media file, yt-dlp's info JSON and the poster |
| `gallery` | a ZIP of a post's photos and sidecars, and a normalized post record |
| `file` | any other file as served |

The design doc (`design.md`) has the routing rules.
