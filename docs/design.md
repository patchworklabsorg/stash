# Design

Stash is the Patchwork Labs archive. It takes a URL and keeps a durable copy of what was at that URL: web pages, GitHub and other git repositories, presentations and documents, videos and photo posts. Patch apps call it when a member submits a project, so a reviewer can see what was submitted even after the member changes or deletes it. People can also archive a URL by hand.

Stash is general purpose. It is not tied to one patch or one kind of submission. The same archive model serves a repository, a Google Slides deck, a YouTube video and a plain web page.

## Why not arker

Hack Club runs [arker](https://github.com/hackclub/arker) for the same job. Jasper and Adam decided on 2026-11-08 to build Stash instead, so that it covers documents and presentations as well as pages, repos and videos, and so that it follows the Patchwork conventions: Weave sign-in, public ids, the central Postgres, the staging border and a NixOS module in `infra`.

## Model

```mermaid
erDiagram
  Archive ||--o{ Capture : has
  Follow |o--o{ Archive : makes
  Capture ||--o{ Artifact : produces
  Artifact ||--|| ActiveStorageBlob : "file"
  Archive {
    uuid id PK
    string public_id "arc_..."
    string url "as requested"
    string normalized_url
    string host
    string kind "page, repo, document, video, gallery, file"
    string status "queued, running, done, partial, failed"
    string requested_by_sub "Weave sub, or null"
    string client_id "Weave client_id of the patch app that made it or owns its project, or null"
    jsonb reference "patch, project, submission id, free-form"
    text note
    string revision "the commit a git capture holds, or null"
    string previous_revision "the commit of the archive before it, or null"
    string history "continues, rewritten, or null"
    string default_branch "the branch HEAD named, or null"
    string follow_reason "text_changed, weekly_copy, or null"
    string source_state "live, gone, not_public, unknown"
    timestamptz source_checked_at "when the source last gave that answer, or null"
    timestamptz completed_at
  }
  Follow {
    uuid id PK
    string public_id "fol_..."
    string url
    string owner "client_id of a patch app, or stash"
    jsonb reference "project, free-form"
    timestamptz ends_at
    timestamptz stopped_at
    string stop_reason "requested, ended, archive_limit"
    timestamptz next_check_at
    string fingerprint "the source at the last archive"
    string watch "default or all"
    string pending_fingerprint "a change that is not archived yet"
    timestamptz pending_at
    timestamptz first_change_at
    timestamptz fingerprint_read_at
    int archives_count
  }
  Capture {
    uuid id PK
    string public_id "cap_..."
    string method "page, git, github, huggingface, document, video, gallery, file"
    int attempt "1, and one more for each rerun"
    string status "queued, running, done, failed, skipped"
    text log
    text error
    timestamptz started_at
    timestamptz finished_at
  }
  Artifact {
    uuid id PK
    string public_id "art_..."
    string role "original, rendition, screenshot, metadata"
    string filename
    string content_type
    bigint byte_size
    string sha256
  }
  ResultRecord {
    uuid id PK
    string public_id "res_..."
    string client_id "the patch app; unique with project"
    string project "the app's own project id"
    string url "the app's page of the results"
    jsonb reference "project, project_title, free-form"
    jsonb files "name, size_bytes and sha256 of each file"
    int files_count
    bigint total_bytes
  }
```

- **Archive**: one request to archive one URL. It is the unit that a patch app references and that a reviewer opens.
- **Capture**: one method run against the URL. `Capturers::Router` picks the methods from the URL. A capture that does not apply is `skipped`, never deleted, so the record shows what was tried.
- **Artifact**: one stored file from a capture, in Active Storage. A document capture has an `original` (the `.pptx`) and a `rendition` (the PDF). A git capture has an `original` (the bundle), a `rendition` (a zip of the files at HEAD) and `metadata` (the ref list and the file list).

- **Follow**: Stash archives one URL again and again until the follow ends. See "Follows".
- **ResultRecord**: what a patch app keeps of a completed project for its staff. Metadata only, for admins only. See "Results for staff only".

Primary keys are UUIDs. Every record has a public id from `encoded_ids` (`arc_`, `cap_`, `art_`, `fol_`, `evt_`, `rpt_`, `res_`; registered in internal-docs). URLs, the API and the pages use the public id only. Timestamps are UTC.

An archive's status comes from its current captures (the newest attempt of each method): `done` when every capture that applies is done, `partial` when at least one is done and one failed, `failed` when none is done.

### Running an archive again

The source can change or go away after the first run, so a rerun never deletes a stored file. Only an admin's delete (with a reason and an `AuditEvent`) does.

- A rerun keeps the archive and its id, because a patch app holds that id. It adds captures with the next `attempt` number. The earlier captures stay, with their artifacts.
- The newest attempt of each method is the current one (`Capture.latest`, `Archive#current_captures`). The status, the `problem`, the API and the archive page read the current captures. The page lists the others under "Earlier runs".
- On a `partial` archive the default is to run the failed captures only. "Run all again" runs every method.
- A full rerun asks the router again. A failed method that no longer applies gets a `skipped` capture in the new attempt, so its old failure does not count for the status. A done method that the URL no longer asks for stays current, because the source may be gone (a 404 page where a PDF was). An error answer to `HEAD` drops nothing.
- A method that skips in a rerun, but is done in an earlier run, fails as `not_found`: what it kept is no longer at the URL.
- `archives.revision`, `previous_revision`, `history` and `default_branch` change only when a git capture of the new attempt succeeds and its files are stored.
- An archive that is still running does not start another run.

## Capturers

Each capturer is one class in `app/services/capturers/`, with one public method `call(capture, workdir)`. It writes files into `workdir` and returns the artifacts to store. `CaptureJob` makes the workdir, runs the capturer under a timeout, stores the artifacts, and deletes the workdir.

| Method | Tool | Applies to | Artifacts |
|---|---|---|---|
| `page` | headless Chromium (Ferrum), one load | every `http(s)` URL that serves HTML | `original`: MHTML of the rendered page, `view`: the same page as one HTML file for the viewer, `screenshot`: full-page PNG, `rendition`: print PDF, `metadata`: the visible text (`page.txt`) |
| `git` | `git clone --mirror`, `git bundle`, `git archive`, the LFS batch API | GitHub, Hugging Face, GitLab, Codeberg, Bitbucket, sr.ht, any `.git` URL | `original`: `.bundle`, `rendition`: `.zip` of the files at HEAD with LFS files and submodules filled in (left out past `CAPTURE_MAX_BYTES` or 200,000 entries, or for an empty repository, which has no bundle either), `metadata`: refs and HEAD, the file list with a line per submodule and for LFS |
| `github` | GitHub REST API | `github.com/<owner>/<repo>` | `metadata`: repo JSON, releases, last 100 commits, contributors; README as served |
| `huggingface` | Hugging Face Hub API, HTTP download | a model, dataset or Space on `huggingface.co` or `hf.co` | `original`: each large file, `metadata`: the Hub's record with the list of all files |
| `document` | HTTP download, Google export URLs, LibreOffice | Google Docs, Slides, Sheets, Drawings; direct `.pdf`, `.pptx`, `.docx`, `.xlsx`, `.odp`, `.odt`, `.key` and others | `original`: the file as served; `rendition`: PDF |
| `video` | `yt-dlp` | YouTube, Vimeo, TikTok, Loom, Twitch, and the other hosts in the router | `original`: media file, `metadata`: info JSON, `screenshot`: poster |
| `gallery` | `gallery-dl` | post URLs on Instagram, X, Reddit, Bluesky, Tumblr, Flickr, Imgur, Pinterest, DeviantArt, ArtStation | `original`: ZIP of the post's media and sidecars, `metadata`: normalized post JSON |
| `file` | HTTP download | a URL whose `Content-Type` is not HTML and that no other method claims | `original`: the bytes as served |

`Capturers::Router.methods_for(url, content_type:)` returns the list of methods for a URL. `ArchiveJob` first asks the server with a `HEAD` request and passes the answer in. The rules, in order:

1. A `github.com/<owner>/<repo>` URL: `github`, `git`, `page`.
2. A model, dataset or Space on Hugging Face: `huggingface`, `git`, `page`. A `/resolve/` URL is one file, so rule 7 takes it.
3. A URL that ends in `.git`, or a repository on a known git host: `git`, `page`.
4. A Google Docs, Slides, Sheets or Drawings URL: `document`, `page`.
5. A video host: `video`, `page`.
6. A post URL on a gallery host: `gallery`, `page`.
7. A file, by extension or by the `HEAD` content type: `document` when it is an office or PDF type, else `file`.
8. Everything else: `page`.

The router never pulls a whole account: a profile URL on a gallery host is a page, not a gallery. A GitHub owner URL is a page, not a repo.

Each capturer has a timeout (`CAPTURE_TIMEOUT`, default 10 minutes) and a size limit (`CAPTURE_MAX_BYTES`, default 2 GB). A capture past either limit fails with that reason in `error`. Nothing is deleted on failure: the other captures of the archive still run. A tool that downloads can also run with a size watch (`max_dir_bytes`): `Capturers::Subprocess` measures the work directory each second and stops the tool when it passes the limit, so a large repository cannot fill the disk before the size check.

### Hugging Face

The Hub keeps large files (weights, Parquet shards) outside git, and git has a pointer for each one. So an archive has two parts:

- The `git` capture keeps the history, the small files and the pointers. Its zip leaves the pointers as they are.
- The `huggingface` capture keeps the bytes behind the pointers, at the head of the default branch. Each file is one artifact with its path as the filename (files with the same content share one), because one zip of a model would pass every limit. `huggingface.json` has the path, the size and the SHA-256 of each file, so the repository can be put together again. The large files of other branches and of older commits are not kept.

The capture keeps every large file or fails, so a copy without some of its weights never looks complete. The total comes from the Hub's record and is checked before the first download: at most `HUGGINGFACE_MAX_BYTES` (default 10 GB) and 1,000 files, in `HUGGINGFACE_TIMEOUT` (default one hour). `CAPTURE_MAX_BYTES` does not apply to these files. Each file must match its SHA-256, and a download that breaks is tried three times. These captures have a queue of their own with one thread (`huggingface`), so an hour of downloads never holds the other captures.

A follow makes a new archive for each push, and most pushes leave the weights alone. A file that an earlier archive of the same URL holds is not downloaded again: the new artifact shares the stored blob. Only the same URL counts, because the hash comes from the Hub's record, and the owner of another repository could name the hash of a file that they never had. The admin status page counts a shared file once for each artifact, so it can show more bytes than the disk holds.

Stash has no Hugging Face token. A private or gated repository fails with `not_public`.

### The files of a git repository

The `git` capture zips the tree at HEAD, so a reviewer can read the code without git. The archived repository is untrusted: its `.gitmodules`, `.gitattributes`, `.lfsconfig`, LFS pointers and file names come from whoever made it. The zip holds the files as committed:

- The repository's own `.gitattributes` cannot drop files or change their bytes: `info/attributes` turns off `export-ignore`, `export-subst`, `text`, `eol`, `ident`, `filter` and `working-tree-encoding`.
- Git LFS pointer files are replaced by their objects, with the file mode of the pointer. `Capturers::GitLfs` asks the LFS batch API of the clone URL (`<repo>.git/info/lfs`) in Ruby, so a `.lfsconfig` cannot move the endpoint, and each object must match its SHA-256. The LFS answers have the capture's deadline and a 10 MB cap, and a garbled answer leaves the pointers as they are. A pointer whose object does not come (a used-up LFS quota, the size limit) stays a pointer.
- Each submodule is fetched at the commit the tree records and put in at its path, one level deep, at most 20. A relative URL is read against the clone URL, and an ssh or scp-style URL becomes https on the same host. A path that leaves the zip's root is ignored. A path that is not valid UTF-8 is skipped, with a line in the file list. File modes are kept; a symbolic link in a submodule becomes a small file that holds its target.
- Git may use http and https only (`GIT_ALLOW_PROTOCOL`), so a `.gitmodules` URL cannot reach a local file or run a command (`ext::`). Every connection goes through the egress proxy ("Private addresses" below).
- A part that cannot be fetched stays out, with the reason in `files.txt`. The capture still succeeds.

Every git step gets the time left in the capture. The work directory never passes 4 times `CAPTURE_MAX_BYTES` (the clone, the bundle, the zip and the LFS objects). The zip never passes `CAPTURE_MAX_BYTES` or 200,000 entries: a tree that reuses its subtrees can name millions of paths in a few kilobytes, and the entry count is read from the zip's end record before the zip is opened. A read of a zip entry has its own byte limit, because the size in a zip header proves nothing: 1024 bytes for an LFS pointer, and the disk that is left for the files of a submodule together. Past a limit, the zip is left out and the bundle still holds every file. The refs are read from `packed-refs`, so a repository with many refs is not cut at the 64 KB output cap.

On gitlab.com, a path with more than two segments and no `/-/` can be a project in a subgroup or a page in a project. The capture asks the host with `git ls-remote`, longest path first, and falls back to the first two segments only when the host says the longer path is not a repository. A probe that gets no answer fails the capture, so it never clones a different repository.

### Reading the files

A reviewer reads the files on the Stash pages (`RepositoryFilesController`), without the download of the zip: a page for each directory from `files.txt`, a page for one file, and the README at the top of the archive page. The routes are under the git capture (`/captures/:id/files`, `/file`, `/file/raw`, `/readme`), so an earlier run keeps its own pages. `ArchivePolicy#show?` guards each one.

```mermaid
flowchart LR
  F[files.txt] --> R[RepositoryFiles]
  Z[source.zip in storage] -->|end record, directory, one entry: ranged reads| S[StoredZip]
  S --> R
  R --> D[directory page]
  R --> T[file page: Rouge, escaped]
  R --> I[raw bytes: image or download]
  R --> M[README: Commonmarker, sanitized]
  I --> P{{policy of SandboxedContent}}
  M --> P
```

`StoredZip` reads one entry from the zip in storage with ranged reads (`ActiveStorage::Blob#download_chunk`, on disk and on S3). The zip is never downloaded: for a zip of 21 MB, one file takes 4 reads and less than 1 MB. There is no second artifact and no copy on the server, so this also works for the archives made before it. The browser keeps raw bytes and the README for 10 minutes.

The content is hostile, as an archived page is:

- A file is known by its name in `files.txt`, in a query parameter. The name is only compared with the names in the zip. It never becomes a path on the host, so `../` finds nothing. When two files in the zip have one name (`a\b` and `a/b`), Stash shows neither, so no file hides another.
- A read counts the bytes that come out of the zip and stops at its limit: 1 MB for a text on a page, 20 MB for an image or a download. The size in the zip header is only a claim. A larger file comes with the zip of the repository.
- Text is escaped, token by token (`SourceHighlighter`). The file name picks the language. A text over 512 KB, or one that takes more than 2 seconds, has no colors.
- Raw HTML in the README keeps its text and loses its tags, because a few kilobytes of tags that are not closed can cost an HTML parser gigabytes. The rendered README is sanitized with a list of tags and served in a frame with the policy of `ArtifactsController#frame` (`SandboxedContent`). An image becomes its alt text, because the frame has no network. An absolute web link opens in a new tab, and a relative link becomes plain text. A README over 128 KB, one that makes more than 192 KB of HTML, and one that takes more than 5 seconds are shown as text. A README that is a symbolic link shows the file it points to.
- Raw bytes carry the same policy. Only an image is served inline, by its extension. An SVG is shown with `<img>`, which runs no script and loads nothing.

A directory page shows at most 1,000 directories and 1,000 files, and reads at most 32 MB of `files.txt`.

### Private addresses

Stash fetches URLs that people send, and the content it fetches names more URLs: redirects, the links a page loads, submodule URLs, LFS download URLs. Without a guard, a URL like `http://10.0.0.5/` or `http://169.254.169.254/` (a cloud metadata service) would make the worker read a host on its own network and store the answer. `NetworkGuard` refuses every host that is, or resolves to, an address that is not on the public internet: the IANA special-purpose ranges for IPv4 and IPv6 (private, loopback, link-local, CGNAT and so the tailnet, multicast, documentation) and the IPv6 ranges that carry an IPv4 address. A host is refused when any of its addresses is private.

```mermaid
flowchart LR
  A[Archive URL] -->|validation, 422| G{NetworkGuard}
  J[CaptureJob] -->|checked again| G
  R[Ruby HTTP: Download, GitHub API, GitLfs] -->|resolve, check, connect to that address| G
  T[git, yt-dlp, gallery-dl, ffmpeg, Chromium] -->|every request| P[EgressProxy on 127.0.0.1]
  P --> G
  G -->|public| I((internet))
  G -->|private| X[refused: private_address or 403]
```

- `Archive` refuses such a URL at once (422 in the API).
- `CaptureJob` checks the URL again before each capture, because a DNS answer can change.
- Ruby HTTP (`Capturers::Download`, the GitHub API, `GitLfs`) resolves the host, checks every address and connects to the address it checked (`Net::HTTP#ipaddr`), on every redirect. A refusal is the error code `private_address`.
- The tools reach the network through `Capturers::EgressProxy`, a small HTTP proxy in the worker process on 127.0.0.1. `CaptureJob` opens one proxy for each capture (`EgressProxy.open`) and stops it after, so its refusals belong to that capture.
  - `Subprocess` points every proxy variable at it. yt-dlp and gallery-dl get it as `--proxy`.
  - Chromium gets `--proxy-server` with `<-loopback>`, so localhost goes through it too, and has QUIC and non-proxied WebRTC off.
  - LibreOffice gets it in its own profile (`-env:UserInstallation`), which also blocks linked content and macros. LibreOffice does not read the proxy variables.
- The proxy resolves each host, refuses a private one with 403 and connects to the address it checked. It tunnels https with `CONNECT` and never sees inside TLS. An absolute `https://` URL without `CONNECT` gets 400, so it never goes out as plain text. It holds at most 128 connections at a time and closes a connection that is idle for 2 minutes.
- A tool reports a refused host as a plain failure (a 403, a failed tunnel). So when a capture fails after the proxy refused a host, `CaptureJob` fails it as `private_address`, with the host in `error`. A capture that still finishes keeps a log line for each refused host: a page can link to a private address and still capture.
- With `YTDLP_PROXY` set, yt-dlp and gallery-dl use that outside proxy, which resolves hosts on its own network, not on Stash's.

**The one exception.** Patch apps are on the private network, and Stash sends them events. `Events::Sender` is the only code that connects to a private address of a patch app on purpose. It does not change the guard's rule for captures:

- The URL comes from the environment only (`Events::Endpoints`). No URL from a request, a database row or archived content reaches the sender. The delivery row names the `client_id`, not the endpoint.
- Every address of the host must be public or in 10/8, 172.16/12, 192.168/16, 100.64/10 or fc00::/7. Loopback, link-local, the cloud metadata services and the other special ranges stay refused. Plain `http` is for those private ranges only.
- It connects to the address that it checked, never through a proxy, and follows no redirect. It reads only the status code, so no answer from the private network is stored or shown.
- An archive or a follow of a configured private endpoint is still refused with `private_address`.

The guard is in the app. A network rule on the worker host that drops traffic to private ranges is still worth having as a second layer (`deploy.md`).

### Why a capture failed

A failure is a `Capturers::Error` subclass, and the class is the reason: `NotPublic` (a private repository, a Google document that is not shared with anyone with the link, a private video), `NotFound` (404, 410, gone), `PrivateAddress` (a private or internal address), `Blocked` (403, 429, an anti-bot wall), `TooLarge`, `Timeout`, `ToolFailed` (nothing more specific is known). `CaptureJob` stores the class as `captures.error_code` (`not_public`, `not_found`, `private_address`, `blocked`, `too_large`, `timeout`, `tool_failed`; `unexpected` for a bug) next to the message in `error`.

HTTP downloads and the `page` capture map the status (`Capturers.http_error`). Google exports turn 401, 403 and 404 into `NotPublic`, because Google answers 404 for a document that exists but is not shared. GitHub's 404 is `NotPublic` for the same reason. Tools that only exit non-zero (git, yt-dlp, gallery-dl) run through `classify_tool_failure`, which reads the last lines of their output for the known phrases ("could not read Username", "Private video", "login required", "not found").

A page that answers with a 4xx or 5xx fails the `page` capture, and the files of the error page stay on the failed capture. The status is the one of the last document in the browser, after the walk, so an anti-bot check that lets the browser through does not count. An error answer with an empty body has no page, so that capture has no files. One exception: GitHub gives a visitor a 404 for a private repository that pwlbot can read. On a 404 for a GitHub repository, or a path in it, Stash asks the API (`Github::AccessCheck#hidden_from_visitors?`), and for such a repository the `page` capture stays `done`. A wrong path in a public repository fails.

`Archive#problem` picks the failed capture whose code comes first in `Capturers::CODES` and gives it with a hint for a person (`Capturers.hint`). The archive page shows it in a callout, and the API returns it as `problem`, so the patch app that submitted the URL can tell the submitter what to fix (see `api.md`).

Every external tool runs in a subprocess with a clean environment and the URL as an argument, never through a shell string. A capturer never runs code from the archived content.

### Private GitHub repositories

With `GITHUB_TOKEN` set, the `github` and `git` captures read every repository that the bot account `pwlbot` can read, private ones too. Owners invite pwlbot to a repository with the Read role; pwlbot is in no organization, because every Stash member can read every archive. The token is a classic token with the `repo` scope (`deploy.md`). `Capturers::GithubToken` is the only place that knows it. It goes to the REST API, to the clone of a `github.com` repository and to that repository's LFS batch request, and nowhere else: not to a submodule fetch, and not to another host. One risk is accepted: git keeps the header across a redirect of the first request, so it would go to another host if github.com ever redirected a clone there. GitHub does not. `git` gets it as config in its environment (`GIT_CONFIG_COUNT`, `http.https://github.com/.extraHeader`), so it is never on a command line, in the log or in a file. With the token, GitHub answers 404 (the API) or "Repository not found" (git) for a private repository that pwlbot cannot read, and for one that is gone, so both become `NotPublic` with the advice to invite pwlbot, and `Capturers.hint` names pwlbot too. A sign-in failure on the clone means the token itself is bad, so it is `ToolFailed`, as the API's 401 is. Without the token, the advice is to make the repository public. A collaborator invitation gives pwlbot access only once pwlbot accepts it. When the API answers 404 or git says "Repository not found", the capture accepts a pending invitation of pwlbot to that repository (`Github::Invitations`, never to another one) and tries once more. The access check for patch apps (`Github::AccessCheck`, `GET /api/v1/access`, `api.md`) does the same.

### Dynamic pages

Many pages draw themselves as the reader scrolls: sections start at opacity 0 and fade in through an IntersectionObserver, images load lazily, animations run for seconds. A capture of the page as first loaded is mostly blank below the fold. So the `page` capturer, before it writes a file:

1. Asks for `prefers-reduced-motion: reduce` and sets the animation playback rate to 50x, both through the DevTools protocol, before the page loads. Pages that honor reduced motion skip their entrance animations. The ones that do not are over in a moment.
2. Waits for the network to go idle (10 seconds at most), then up to 5 seconds for `document.fonts.status` to read `loaded`.
3. Walks the page one viewport (900px) at a time with instant scrolls, a quarter second per step, at most 60 steps, then returns to the top. Observers fire and lazy images load on the way. When the window does not move after the first step (an inner element scrolls instead), the walk stops and the log says so.
4. Waits for the network to go idle again, then one second for the last reveals.
5. Freezes the page: pauses every video and audio element and takes away `requestAnimationFrame` in every frame, then sets the animation playback rate to 0, so a render loop keeps its last frame while the files are written. A software-rendered WebGL scene that kept drawing made one screenshot take 16 minutes.

Then the MHTML, the PNG and the PDF are written from that state. The PNG is as tall as the page was after the walk, capped at 16384px (Chromium blanks taller captures) and at the walked height, so a feed that grows on every scroll does not ask for a screenshot the size of the feed. The MHTML keeps the DOM as revealed, so the archived copy is not blank either.

Chromium runs with SwiftShader (`--use-angle=swiftshader --enable-unsafe-swiftshader`), so WebGL draws in software and a canvas site renders without a GPU; with the GPU off, such a page captured as a blank gradient. The second flag is what turns WebGL on since Chromium 128: its shader compiler is not hardened against hostile shaders, so an archived page gets that attack surface, with the container as the boundary (the browser already runs with `--no-sandbox` there). A heavy page can take the browser or its renderer down once; the capturer then tries once more in a new browser, when less than half of `CAPTURE_TIMEOUT` is spent. The log notes the elapsed seconds at each step.

What this does not fix: a page that pins sections to the scroll position (a scroll-driven hero) still looks like a long strip in the screenshot; a reveal library that hides sections again when they leave the viewport un-reveals them on the return to the top; a JavaScript entrance animation that the return to the top starts is frozen where it was. Those pages are captured as they are; the PDF and the MHTML keep the content.

`bin/capture-sample <urls>` runs the capturers on a list of URLs without the database and writes an `index.html` with every screenshot and log, to check a change like this against real pages before it ships.

## Follows

Teams work on their projects during a program. One archive per submission shows the work at that time only, and work that a team rewrites between two submissions is lost. A follow makes a new archive of a URL on a schedule while it is active, and the timeline page (`/archives/timeline?url=`) shows every archive of the URL in time order.

Each copy is a normal archive with `follow_id` set: the archive page, the API, the failure hints and pwlbot's access stay as they are. The follow only decides when the next archive starts and when to stop.

**Who drives.** Krater starts a follow for a project's repository when the project is approved, and stops it when the project is completed or withdrawn (`POST` and `DELETE /api/v1/follows`). A patch app that does not drive gives an end time, or gets `FOLLOW_DEFAULT_DAYS` (90), and Stash stops the follow at that time by itself. An archivist can start a follow with an end date: with "Keep watching until" on the "Archive a URL" form (for each repository of the list, also one with an archive of the last 24 hours that gets no new one), on the archive page of a repository without an active follow, or on the timeline page of any URL. That follow belongs to Stash and has no project, also when the archive has one. From the form it never gets an earlier end than it has, and one that cannot start is reported while the archives stay. A patch app can start a follow in the same call as the archive (`follow` on `POST /api/v1/archives`). Every follow has an end time, at most `FOLLOW_MAX_DAYS` (365) ahead, so a follow that a client forgets still ends. A follow is one per owner, URL and `reference.project`: the same call again renews it, and starts a stopped follow again, except one stopped at the archive limit.

**The schedule.** GoodJob's cron runs `FollowsJob` every five minutes. It locks each follow that is due and runs `Follows::Check`:

1. A follow past its end time stops (`ended`). A follow with `FOLLOW_MAX_ARCHIVES` (100) archives stops (`archive_limit`), so a busy repository followed for months cannot fill the bucket.
2. While the follow's last archive runs, nothing new starts. An archive that has not changed for `Archive.stuck_after` (a lost job, see "Jobs") counts as failed, so it cannot block the follow.
3. A git repository has a fingerprint: the head commit of its default branch (`Follows::Fingerprint`), stored as `git:<commit>` for every host. For GitHub it comes from the GitHub API with pwlbot's token. For any other host it comes from `git ls-remote`, which reads the refs without a clone (`Capturers::GitRemote`, 30 seconds at most, through an egress proxy, so `NetworkGuard` applies). That is the commit the git capture keeps, so a push to another branch (`gh-pages`, a bot's branch) is no change. With `watch` set to `all`, the fingerprint is another one (see "What a follow watches"). A look reads the fingerprint only. When it differs from the last archive's, the follow keeps it as a pending change (`pending_fingerprint`, `pending_at`, `first_change_at`), and the repository gets a new archive when one of these is true:
   - The fingerprint did not change for `FOLLOW_QUIET_MINUTES` (30), so a burst of pushes makes one archive.
   - The first change that a look saw is `FOLLOW_MAX_WAIT_HOURS` (6) old, so a repository that never goes quiet is archived too.
   - The follow's end time passed. The change is archived, then the follow stops.

   Two archives of changes are at least `FOLLOW_MAX_WAIT_HOURS` apart. Once half of `FOLLOW_MAX_ARCHIVES` is used, the time that is left is divided by the archives that are left, and that is the shortest time between two, so the archives last until the follow ends. After one failed archive the shortest time is `FOLLOW_MAX_WAIT_HOURS` again; after two in a row it is not.
4. Any other source (a page, a video) has no change check, and neither has a repository whose host gave no answer (a timeout, a refusal, a sign-in) for `FOLLOW_UNCHECKED_HOURS` (24), so it gets a new archive when the last one is that old. One look without an answer changes nothing (`fingerprint_read_at` holds the last answer), except the first look after a restart or a change of `watch`, which has no answer before it.

   For a web page, that daily archive is a daily look (see "A page that did not change").
5. A failed last archive, or one of a repository with a fingerprint whose git capture failed while its page capture worked, is tried again at most once per `FOLLOW_UNCHECKED_HOURS`, and after 3 failures in a row once a week or when the source changes. A repository that is too large or that pwlbot cannot read does not take the capture workers at every look.
6. The next look is `FOLLOW_LOOK_MINUTES` (15) later, or one hour later when the source gave no fingerprint. The first look comes one interval after the start, not at once, because the patch app archived the URL when it took it. That first look archives the source once, because the follow has no archive of its own to compare with.

`FollowsJob` reads the fingerprint before it locks the follow, so a slow host never holds the row while the owner stops or renews it. One run starts no new look after 2 minutes. The follows that are left stay due, and the next run takes them first.

**The GitHub API budget.** One look at a GitHub repository is one request: the newest commit of the default branch (`GET /repos/{owner}/{repo}/commits?per_page=1`). At 15 minutes that is 4 of the token's 5000 requests an hour for each follow. With `watch` `all` a look is a `git ls-remote`, which uses no API request. A repository that pwlbot cannot read costs one to three more, to look for an invitation, and is looked at once an hour. The captures and `GET /api/v1/access` use the same token and come first: when less than a fifth of the hour's requests is left, or GitHub refuses a request because of a rate limit, `Github::Budget` holds the looks at GitHub repositories until the time that GitHub names, one hour at most. A look that waits is not a failure and not a host without an answer: only `next_check_at` moves.

An archive that a follow makes drops `reference.submission`, so the idempotency key of the submission's own archive does not match it.

**What a follow watches.** `watch` says what counts as a change of a git repository. `default` is the head commit of the default branch, as above. It misses a team that works on a feature branch for weeks, or that publishes a tag without a commit on the default branch. `all` counts every branch and tag: the fingerprint is `refs:<digest>`, a SHA-256 of the sorted `refs/heads/*` and `refs/tags/*` with their commits, and of the commit at HEAD. The bundle holds all of them already, so nothing changes in the capture.

- One `git ls-remote` reads them, for GitHub too. For a github.com URL that call carries pwlbot's token (`Capturers::GithubToken`), in the environment of git only.
- Pull requests (`refs/pull/*`) and the branches `gh-pages`, `dependabot/*` and `renovate/*` stay out (`Capturers::Refs`). A default branch with one of these names still counts, through HEAD.
- The refs are read line by line as git writes them (`Capturers::Refs::Collector`), not from the 64 KB that Stash keeps of a command's output, so a repository with thousands of branches and tags gets a fingerprint. Past 100,000 refs (`Capturers::Refs::MAX_REFS`) or 8 MB of their names and commit ids (`MAX_REF_BYTES`, because git puts no limit on the length of a name) there is no fingerprint, never one of a part of the refs, so such a repository gets one archive a day.
- When no look read the refs for `FOLLOW_UNCHECKED_HOURS`, the timeline says that the follow cannot watch every branch and tag (`Follow#refs_unreadable?`). A follow whose looks never read them says so after its first look. Stash does not store the reason: the host gives no answer, or the repository has no commits or is past the limits. A restart and a change of `watch` forget the looks before it.
- The fingerprint is compared with the one of the follow's last archive, because `archives.revision` has the commit of one branch only. A push between the look and the clone makes one archive more at the next look. A change of `watch` makes one new archive at the next look when it turns to `all`.

A new follow gets `default`, and Krater chooses for each program. An archivist chooses on the timeline page and the archive page; a follow from the "Archive a URL" form gets `default`, or keeps what it has.

**A page that did not change.** Most daily copies of a page are the same, and they use up the 100 archives of the follow. So when the last archive is a done page capture with a `page.txt`, `Follows::Check` enqueues `FollowPageJob` and makes no archive. The job captures the page in full, as an archive does, and compares the text with the one of the last archive:

- The same text: the follow gets `last_unchanged_at`, and no file is kept. The timeline and the API show the time.
- The same text, and the last archive is `FOLLOW_COPY_DAYS` (7) old: the files become the new archive, the weekly copy, unless the follow has 90% of its archives.
- Another text: the files that the job has become the new archive, so what Stash compared is what it keeps. No row exists before that.
- A capture that fails (a page that answers with an HTTP error too), or a URL that serves something else now (a PDF): the follow makes a normal archive, which records the reason.
- A worker that dies during the look: the look is not made again, because the page can be what kills the worker. The follow makes a normal archive, which `StuckArchivesJob` can end. When the look had already found a change, a new attempt captures the page again for that archive.
- A last archive with no text to compare (a canvas, a text that was cut, an archive from before `page.txt`): the page gets a new archive each day.

`PageText.fingerprint` compares the texts without blank lines and runs of spaces, and without the parts that change on each load: "3 hours ago", a line that starts with "Updated 2026-12-22 10:11:12", "rendered in 12 ms", and a line that is only a counter ("1,204 views"). The list is short on purpose. A change that it hides is lost, and a change that it misses costs one copy. A date, a deadline or a price counts as a change.

`archives.follow_reason` says why the job kept a copy: `text_changed` or `weekly_copy`. The timeline shows it. It is empty for the first archive of a follow, for a normal archive, and when there was no text to compare.

**The limit of this check:** a change that is not in the visible text makes no archive of its own. That is a change of the pictures only, of a frame or a canvas, or of the target of a link. The weekly copy holds such a change at most about 8 days later. A change is lost when it is taken back before that copy, when the follow ends or stops first, or when the follow has 90% of its archives. The weekly copies count towards `FOLLOW_MAX_ARCHIVES` (a year of them is 52 of the 100), and stop at 90% so that the last archives are left for changes of the text. A hash of the screenshot or of the picture URLs is no check, because an advertisement, an animation or a signed picture URL changes on each load.

`page_looked_at` is when the last look started, so a look that is lost is made again a day later. A new plain fetch without a browser would be cheaper, but a page that draws itself with JavaScript gives nothing to it.

**The timeline.** A git capture keeps the commit at HEAD in `archives.revision`. For a repository on GitHub, gitlab.com, Codeberg or gitea.com the timeline links each archive to the host's compare view against the previous archive's commit, so a reviewer sees the commits added between two copies. For a page, the timeline links each archive to a comparison with the archive before it (see "Comparing two archives of a page").

**A rewritten history.** A team can force-push its default branch between two archives, and then the earlier work was replaced, not built on. After the clone, the git capture takes the commit of the newest earlier archive of the same normalized URL whose git capture was `done` before this one started (`previous_revision`), and runs `git merge-base --is-ancestor` with it and the new commit. `history` is `continues` when the earlier commit is an ancestor. It is `rewritten` when it is not, when the clone does not have it, or when the repository has no commits any more. It is empty when there is no earlier commit, or when git gave no answer (a timeout, a crash, a HEAD that names a missing branch, a shallow repository): Stash does not report a rewrite that git did not confirm. The check ignores `refs/replace/*`, because the clone brings them and an owner could use one to hide a rewrite. It uses the clone, so it works for every git host.

The timeline marks a rewritten row and links the archive that still holds the earlier commit. It also marks a row whose default branch (`default_branch`) has another name than in the archive before it. A changed name alone is not a rewrite, but a new default branch without the earlier commit is `rewritten` too, also when the old branch still holds that commit: the work that a reviewer sees now does not build on it. Both badges then show.

When the `refs.txt` of an archive differs from the one before it, the row also shows the branches and tags that were added, moved or removed, with the same refs left out as in the fingerprint. It loads in a frame when the row comes into view (`/archives/:id/refs`), because it reads two files from the storage.

**Stopping.** The owner stops a follow through the API. Nothing is archived after that, so a change that was not archived yet is not kept. On the timeline page an archivist stops a follow that Stash owns; an admin can stop a patch app's follow with a reason, which writes an `AuditEvent` (`follow.stopped`). The archives stay.

Later: store each archive of a follow as the changes since the last one (git bundles can be incremental), and a retention rule that keeps fewer old copies.

## Is the original still there

An archive matters most when its original is gone, and then an admin must be most careful with a delete. `SourcesJob` (cron, every 15 minutes) looks at the source of each distinct normalized URL, and `Sources::Check` stores the answer on every archive of the URL.

`Sources::Look` asks the source, always through `NetworkGuard`:

| Source | How | Answers |
|---|---|---|
| a GitHub repository | the API call of `Github::AccessCheck`, which also accepts a pending invitation | `live`, or `not_public` for a 404: GitHub answers the same for a private and a deleted repository. `gone` when GitHub blocked it (451) |
| a repository on another git host | `git ls-remote` (`Capturers::GitRemote`) through an egress proxy | `live`, or `not_public` when the host shows no repository without a sign-in |
| anything else | a `HEAD`, and a `GET` for the headers when `HEAD` answers an error | `live` for a 2xx; `gone` for 404, 410, 451 or a host name that does not exist; `not_public` for 401, a redirect to Google's sign-in, or a 404 from a host that hides private pages (GitHub, other git hosts, Google Docs) |

- When a git host has no repository at the URL, the URL gets the `HEAD` too, because it can be another page of the host (a snippet, an advisory).
- A capture that reads the source itself (every method but `page`) and is done makes the source `live` at once. A `page` capture proves nothing: a site can answer 200 with an error page.
- A 2xx from a video host or for a post on a gallery host is `unknown`: YouTube and others answer 200 for a deleted item.
- A timeout, a 5xx, a 403, a 429 or a private address is no answer. It changes no state.
- `gone` and `not_public` need two looks in a row with that answer. The first one goes to `source_pending_state`, and a look with no answer or another answer clears it. `live` and `unknown` count at once.
- A look comes at most once a week, and once in 30 days when the state is older than 90 days. A new archive takes the state of the archive before it, and its first look comes a week later.
- One run looks at 4 sources of one host at most, so one site gets at most 16 looks an hour. It starts no new look after 2 minutes, and only one run is active at a time. The sources that are left stay due.

A site that answers 200 for a page it no longer has, or for its sign-in page, reads as `live`.

The archive page, the list and the timeline show a badge, "original is gone" or "original is gone or private". The delete form then warns that Stash cannot get the content back, and says if the archive is the only one of its URL with files. The warning stays when there are others, because an archive made after the loss keeps the error page. The API returns `source_state` and `source_checked_at` (`api.md`).

## Projects

A project is more than one URL: a repository, a demo video, a slide deck, a site. The project page (`/projects?app=<client_id>&project=<id>`) shows every archive and follow whose `reference.project` has the value, for one app, because a project id is unique for one app only. The top lists the URLs, each with its kind, its newest status, its follow and its timeline. Below is one list of all the archives, newest first, with the commit and the changes for a repository, and the screenshot or poster for the rest. The archive page and the timeline page link to it.

A project is not a record in Stash (`Project` is a value: the app and the id), so the route holds the app's own id. An index on `(client_id, reference ->> 'project')` finds the archives. A project id longer than 200 characters has no page, because the index leaves it out.

An archivist can give a project and its app on the "Archive a URL" form. The archive then has the app's `client_id`, the same as the archives the app makes, and `requested_by_sub` shows that a person made it. A project without an app belongs to `stash`.

### Results for staff only

Krater keeps the results of a completed project in a staff-only archive. Staff want to find them next to the archives of the project, so Krater sends Stash a `ResultRecord`: the project, the list of files with sizes and SHA-256, and the link to Krater's page. The files stay in Krater, so nothing is stored twice.

- **Its own table.** Every reader opens every archive, and the archive API answers any patch app. A flag on `archives` would need a check in each of those queries, and one that is missed shows the record. `ResultRecordPolicy` shows records to admins only, and no API call reads one.
- **No hint for the others.** `/results` answers 403 to a person who is not an admin before it looks for the record. A project with a record and nothing else is a 404 for them, the same as a project that does not exist.
- **The link gives no access.** It is a page of the app, and the app checks who opens it. The model refuses a link with a query. In a file name and in the reference it cuts the query of a URL, and the signature parameters of S3, Google and Azure without a URL, so a signed storage URL cannot get in, and one odd file name does not cost the project its record.
- **The app owns the record.** The API keys it on the token's `client_id` and the app's project id, so an app changes and removes its own records only. The pages in Stash are read-only.

## Many URLs at once

The "Archive a URL" form takes a list: one URL on each line, at most 50 (`ArchiveBatch`). The note, the project and the app go on all of them. One URL opens its archive. A longer list gets a page with the result of each line:

- **New archives.** They share a `reference.batch` value (`batch-<date>-<random>`), so the search finds the whole list.
- **Archived in the last 24 hours.** Stash makes nothing new for a URL that has an archive this recent. The page links to that archive, and the person can archive the URL again from there. This applies to one URL too.
- **Refused.** Each line is checked alone: not http, a private address, too long, or in the list twice. The other lines still go on. The page is the only record of these lines.

The jobs of a list have a lower priority (`ArchiveJob::BATCH_PRIORITY`), and each `CaptureJob` takes the priority of its `ArchiveJob`. GoodJob starts the submission of a patch app before the rest of the list. It does not stop a capture that already runs, so a submission can wait for one capture of the list to end.

The API takes one URL for each call.

## Who can do what

Sign-in is Weave OIDC, as in Quilt. The roles come from the `roles` claim:

| Role | Can |
|---|---|
| `viewer` | open archives, download artifacts |
| `archivist` | also archive a URL by hand, run an archive again (the earlier files stay), and start a follow |
| `admin` | also delete an archive (with a reason, written to `audit_events`), and open the admin pages (see "Admin pages") and the results that patch apps keep for staff (see "Results for staff only") |

Patch apps use the API with a Weave `client_credentials` token with scope `stash`. `Weave::Introspection` checks it, as Quilt's patch API does. The token's `client_id` is stored on the archive.

Stash stores the requester's Weave `sub` only, never a name or email (the member data rule in internal-docs). Pages show the `sub`. A later version can fetch display names from Weave's directory on demand.

Nothing in Stash is public. An archived page may hold a member's personal data, and an archive exists for review. A share link for one archive, with an expiry, is a later feature.

## Admin pages

`/admin` answers what Stash holds, what fails and why, and what waits. `/admin/audit` shows the `AuditEvent` rows, newest first, with a filter for the action and the actor. Both are read-only, for admins only, and have tabs to the results for staff (`/results`), the event log (`/admin/events`) and the GoodJob dashboard (`/admin/jobs`).

`StatusReportsJob` (cron, every hour) makes the numbers in the worker and keeps the last answer of each check in `status_reports`, one row for each name. The page reads those rows, so a page load never counts the whole archive, and it says when a report is old or missing. A check that fails keeps its last answer. The job runs in the worker because the cache of each process is its own, and because the web process never runs the capture tools.

| Report | What it has |
|---|---|
| `storage` | bytes, files and archives in total, for each kind, for each app and for the ten largest follows, and what was added in 30 days and is still there. The files of every attempt count |
| `failures` | of the archives made in the last 7 and 30 days: the rate of `failed` and `partial`, of each capture method that failed, and of each `error_code`. Each number links to the archive list with the same filters |
| `follows` | the active follows, the ones with 90% of `FOLLOW_MAX_ARCHIVES`, and the ones whose last 3 finished archives failed |
| `github` | whether GitHub takes `GITHUB_TOKEN`, when it expires, and what is left of the API rate limit. One call to `/rate_limit` a day, which GitHub does not count. After any answer other than "works", the next run asks again. Neither the report nor the log has the token |
| `tools` | the versions of Chromium, yt-dlp and gallery-dl in the worker. A yt-dlp release older than 60 days gets the badge "old": the image is what updates it |

The depth of the capture queue, the oldest job of any queue that waits and the archives with no change for `Archive.stuck_after` are read live. They are the rows that have not finished, which have an index. A job whose worker died counts as waiting: nothing holds its lock.

## API

```
POST /api/v1/archives
  { "url": "https://...", "reference": { "patch": "ganymede", "submission": "sub_..." }, "note": "...", "follow": { "ends_at": "..." } }
  201 { "id": "arc_...", "status": "queued", "url": "...", "captures": [ { "id": "cap_...", "method": "snapshot", "status": "queued" } ] }

GET  /api/v1/archives/arc_...
  200 { "id", "status", "url", "normalized_url", "kind", "reference", "created_at", "completed_at",
        "captures": [ { "id", "method", "status", "error", "artifacts": [ { "id", "role", "filename", "content_type", "byte_size", "sha256", "download_url" } ] } ] }

GET  /api/v1/archives?url=https://...
  200 { "archives": [ ... ], "total": 1 }   the archives of that normalized URL, newest first

GET  /api/v1/archives?status=failed&from=2026-12-14
  the same shape for the filters of the archive list (ArchiveFilter), with or without a URL
```

`download_url` is a signed Active Storage URL that expires. A patch app polls `GET`, takes events (see "Events to patch apps") or shows the Stash link.

Every write to the API is idempotent on `(client_id, reference.submission, normalized_url)` when `reference.submission` is given: a second `POST` with the same three values returns the first archive with `200`. A record of a project's results is idempotent on `(client_id, project)` (`PUT /api/v1/results/<project>`). The full contract is in [api.md](api.md).

## Events to patch apps

Without events, a patch app polls each archive, and it does not learn about a new archive of a follow. `Events` sends `archive.finished`, `follow.archived`, `follow.history_rewritten` and `follow.stopped` to the patch app that owns the archive or the follow (`api.md`, "Events").

```mermaid
sequenceDiagram
  participant C as The change (a capture ends, a follow stops)
  participant D as event_deliveries
  participant J as EventDeliveryJob
  participant P as Patch app
  C->>D: one row and one job, in the transaction of the change
  J->>J: the endpoint and secret of the client_id, from the environment
  J->>P: signed POST, 10 seconds at most
  alt 2xx
    P-->>J: delivered
  else anything else
    J->>J: try again, for about a day
  end
```

- **The endpoint is a setting, never a parameter.** A callback URL in the API would let a caller make Stash send requests to an address of its choice, on a network that `NetworkGuard` keeps closed. So each `client_id` has its URL and secret in the env file (`deploy.md`). A `client_id` without them gets nothing: no row, no job.
- **Once for each change.** The archive and the follow change on a locked row, and the delivery row and its job commit with the change. Two captures that end together give one event, and a change that rolls back gives none. The delivery itself is at least once: when a worker stops between the answer and the update, the event goes out again with the same id.
- **The body holds ids and states.** No URL, note, reference or member data leaves Stash in an event.
- **A patch app that is down delays no archive.** `EventDeliveryJob` has its own queue with one thread in the worker, apart from the captures (`config/initializers/good_job.rb`). The patch apps share that thread, so an app that does not answer can delay the events of another app by 10 seconds for each try. That is enough for one or two apps.
- **The log.** `EventDelivery` keeps the state, the number of tries, and the last status code or error. Admins see it at `/admin/events`, with the settings that are wrong (the names of the variables, never a value).

## Storage

Artifacts live in Active Storage. Development and test use the disk service. Production and staging use an S3-compatible service (`STASH_STORAGE_SERVICE=s3`, with the `S3_*` variables). Direct uploads are off: only the worker writes.

Stash keeps everything. There is no automatic expiry. An admin can delete an archive, and the audit event keeps the URL, the reason, and the sha256 of each artifact.

## Database

Stash uses `patchwork-central` (not the restricted database), schema `stash`. Archives are not confidential in the way that money or identity documents are, but they are internal. Models inherit `CentralRecord`. GoodJob's tables live in the same schema.

## Jobs

While an archive runs, its page refreshes itself every five seconds (the `poll` Stimulus controller, rendered only on an unfinished archive) through Turbo's page refresh with morphing, so the captures fill in without a flash and scroll stays put. The first finished page carries no controller, and the polling ends with it. The refresh never cancels a visit or a form the person started, keeps what they typed and the `<details>` they opened, leaves the page alone when the server answers an error, and pauses in a hidden tab.

`ArchiveJob` makes the capture rows of one attempt from the router and enqueues one `CaptureJob` per capture. `CaptureJob` runs one capturer, stores its artifacts, and updates the archive's status. `FollowsJob` (cron, the `default` queue) starts the archives of follows (see "Follows"). `SourcesJob` (cron, the `default` queue) looks at the originals (see "Is the original still there"). `StatusReportsJob` (cron, the same queue) counts for the status page (see "Admin pages"). The capture jobs queue is `captures`, with a small concurrency (`GOOD_JOB_MAX_THREADS`, default 2), because Chromium and yt-dlp are heavy. The `huggingface` queue (see "Hugging Face") and the `events` queue have one more thread each (see "Events to patch apps").

Every archive reaches a finished status, and `completed_at` is set then:

- **Every capture skipped.** A URL that ends in `.pdf` and serves HTML gets a `document` capture only, and that capture skips. A `page` capture then runs in its place, because a copy of what the URL serves is still evidence.
- **`ArchiveJob` fails.** It is tried five times in about six minutes. After the last attempt the archive is `failed`, with a failed `page` capture that carries the reason. A rerun that never starts gives the archive back the status of the captures it has, because the stored copy is still good. The capture rows and their jobs are saved in one transaction, so there is never one without the other.
- **A worker dies during a capture.** The lock on the job goes away with the worker's database connection, so the next worker that polls runs the job again and the capture starts over. GoodJob does this without a limit; the next rule ends a capture that kills its worker each time.
- **A job is lost.** `StuckArchivesJob` (cron, every ten minutes, the `default` queue) takes the archives with no change for `Archive.stuck_after` (three times `CAPTURE_TIMEOUT` or once `HUGGINGFACE_TIMEOUT`, whichever is longer, and an hour) and sets their unfinished captures to `failed` (`unexpected`, "the job was lost"). A change is the end of a capture. The job rows of GoodJob tell a lost job from a late one: an archive is left alone while one of its jobs waits for a worker (a long queue, or a worker that was down) or has run for less than `Archive.stuck_after`. A job that has started more than five times and never finished kills its worker, and counts as lost. A good capture that shared the worker with it each time can end the same way; run that archive again.

## Environments

- `development`, `test`: local. Dev sign-in (`STASH_AUTH_MODE=dev`) and the disk service.
- `staging`: deployed at `stash-staging.patchworklabs.org`. Weave staging as IdP, the staging central database on `hem`, its own bucket. The construction border and the STAGING label on every page.
- `production`: deployed at `stash.patchworklabs.org`.

## Viewing a page

A browser does not render an MHTML served over HTTP, so the `page` capturer also writes a `view` artifact: the MHTML turned into one HTML file by `Capturers::Mhtml`. The document is parsed with Nokogiri's HTML5 parser and rewritten node by node: every resource the MHTML carries (styles, images) is inlined as a data URL, once however often the page uses it; the web fonts and images Chromium's MHTML leaves out come from the network traffic of the load (fonts and images only, 5 MB each, 60 MB in all); each `<canvas>` becomes a PNG of what it drew; every link is made absolute, opens in a new tab with `rel="noopener noreferrer nofollow"`, and is never a `javascript:` or `data:` URL. Scripts, `<meta http-equiv="refresh">`, the referrer meta, `preconnect` and the other link hints, `ping` and `on*` attributes are removed, so the copy makes no request of its own. The page's own `<base>` is used for resolution, then dropped.

The archive page offers "View the archived page", which shows that file in an iframe served from Stash (`ArtifactsController#frame`) with a policy that runs nothing (`SandboxedContent`): `default-src 'none'`, inline styles and data URLs allowed, no network at all, `sandbox` without `allow-same-origin`, so the archived page never touches Stash's origin or cookies, and the site under review never learns that someone opened the copy. Every Stash page carries `frame-src 'self'` (not only the page around the frame, because Turbo keeps the policy of the first page), so the frame cannot navigate away from Stash whatever the rewrite missed. A font or an image the capture did not keep falls back; the screenshot shows the page as it looked. A page that draws itself with JavaScript shows the DOM as captured. There is no view for an MHTML over 50 MB; the MHTML, PNG and PDF stand on their own, and a view that cannot be made is logged and skipped. The MHTML, PNG and PDF stay as the simple copies that need no software.

The next step is replay the way the Internet Archive does it: capture into WACZ with Browsertrix Crawler (in the image, or a sidecar container on hank), store the WACZ as an artifact served with range requests, and embed ReplayWeb.page with its service worker on the Stash origin, so the captured page runs its own JavaScript against the recorded responses and links stay inside the archive. Decided 2026-11-08; it follows the Krater error loop.

## Comparing two archives of a page

After the MHTML, the PNG and the PDF, the `page` capturer stores the visible text as `page.txt` (role `metadata`, at most 2,000,000 characters; the last line of a longer one says that it was cut): `innerText` of the body, then the text of the open shadow trees, which `innerText` leaves out. Text in frames is not in it. A page that shows no text gets no `page.txt`.

`/archives/<id>/compare?with=<id>` shows two archives of one URL: the two screenshots in one scroll box, and a diff of the two texts (`PageComparison`). It reads the newest `page` capture of each archive that is done, so a rerun that fails hides nothing. The older copy is on the left, by the time of the capture and not of the archive, because a rerun gives an old archive a new copy. Two archives of different URLs are a 404.

`TextDiff` ignores blank lines and runs of spaces, and cuts a paragraph into its sentences, so a small edit does not mark the whole paragraph. The texts come from a page that someone else controls, and a diff in Ruby has a bad worst case that such a page can cause. So the web process runs `diff` through `Capturers::Subprocess`, for 3 seconds at most (and 2 more to stop it), on the first 50,000 lines of each text. The page shows the first 1,000 lines of the difference, and says when it left something out. The text is always escaped. An archive from before `page.txt` shows the screenshots only.

An image diff of the screenshots is not made.

## Later

- Wayback-style replay: WACZ through Browsertrix Crawler and ReplayWeb.page (see "Viewing a page").
- Share links with an expiry, for one archive.
- Figma files, itch.io games, Notion pages.
- A WARC export for a whole archive.
- Full text search over snapshots and documents. The archive list search already covers the URL, host, note and the values of `reference`.
