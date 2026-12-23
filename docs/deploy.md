# Deploy

Stash runs on a lab host as Docker containers, like Quilt on batting. A NixOS module in the infra repo starts them. This page is the contract between this repo and that module. The module itself is not in this repo.

```mermaid
flowchart LR
  GH["GitHub Actions (image.yml)"] -- "push on main" --> GHCR[("ghcr.io/patchworklabsorg/stash")]
  GHCR --> WEB["stash-web: rails server, migrates on start"]
  GHCR --> WORKER["stash-worker: good_job start, runs the capture tools"]
  T[Traefik on alastor] -- "https://stash.patchworklabs.org" --> WEB
  WEB --> DB[("patchwork-central, schema stash")]
  WORKER --> DB
  WEB --> S3[("S3-compatible bucket")]
  WORKER --> S3
  WEB --> W[Weave]
  WORKER -- "fetches" --> NET[the archived URLs]
```

## The image

- `Dockerfile` builds a multi-stage image on `ruby:4.0.10-slim`. The final image carries the capture tools: Chromium, git, ffmpeg, yt-dlp, gallery-dl and LibreOffice. It runs as the non-root user `rails` (uid 1000).
- The build runs `bootsnap precompile` and `assets:precompile` with `SECRET_KEY_BASE_DUMMY=1`, so the build needs no secrets.
- `.github/workflows/image.yml` builds `linux/amd64`. A pull request only builds. A push to `main` pushes `ghcr.io/patchworklabsorg/stash:<sha>` and `:main`.

## Commands

| Process | Command | Notes |
|---|---|---|
| web | `./bin/rails server -b 0.0.0.0 -p 3000` (the default `CMD`) | Listens on port 3000. Health check: `GET /up` answers 200 |
| worker | `bundle exec good_job start` | Runs the captures. Two at a time (`GOOD_JOB_MAX_THREADS=2`). In production, the web process runs no jobs |

`bin/docker-entrypoint` runs `./bin/rails db:migrate` before the web server starts. It does not migrate for any other command, so the worker never migrates. Start the worker after the web container, or let systemd restart it until the schema is there.

## Environment

| Variable | Production | Staging |
|---|---|---|
| `RAILS_ENV` | `production` | `staging` (the construction border on every page) |
| `SECRET_KEY_BASE` | a long random string | the same, its own |
| `CENTRAL_DATABASE_URL` | `postgres://stash:<password>@skein.wildebeest-stargazer.ts.net:5432/patchwork_central` | the staging cluster on hem:5432 |
| `STASH_HOSTS` (the names that Stash answers to; the first one is in the links that the API gives) | `stash.patchworklabs.org` | `stash-staging.patchworklabs.org` |
| `WEAVE_ISSUER`, `WEAVE_CLIENT_ID`, `WEAVE_CLIENT_SECRET` | the Stash app in Weave, redirect URI `https://stash.patchworklabs.org/auth/callback` | the Stash app in Weave staging |
| `STASH_STORAGE_SERVICE` | `disk` (the infra module sets it) or `s3` | the same |
| `STASH_STORAGE_PATH` | with `disk`: the host directory bind-mounted into both containers, `/data/stash` | `/data/stash-staging` |
| `S3_ENDPOINT`, `S3_BUCKET`, `S3_REGION`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY` | with `s3`: the bucket | its own bucket |
| `GITHUB_TOKEN` | a classic token of the `pwlbot` GitHub account with the `repo` scope (it reads repositories and accepts pwlbot's repository invitations). A fine-grained token reaches the repositories of one owner only, not the repositories of other accounts that invite pwlbot. The scope can write; the Read role that each owner gives pwlbot keeps it read-only. Keep pwlbot out of every organization: every Stash member can read what it archives. Optional: without it, only public repositories can be archived | the same token, or none |
| `CAPTURE_TIMEOUT`, `CAPTURE_MAX_BYTES` | defaults 600 seconds, 2 GB | the same |
| `HUGGINGFACE_TIMEOUT`, `HUGGINGFACE_MAX_BYTES` | defaults 3600 seconds, 10 GB, for all the large files of one repository together. During the capture the files are in `/tmp` and then in storage too, so the host needs twice the limit free | the same |
| `FOLLOW_LOOK_MINUTES`, `FOLLOW_QUIET_MINUTES`, `FOLLOW_MAX_WAIT_HOURS`, `FOLLOW_UNCHECKED_HOURS`, `FOLLOW_COPY_DAYS`, `FOLLOW_DEFAULT_DAYS`, `FOLLOW_MAX_DAYS`, `FOLLOW_MAX_ARCHIVES` | defaults 15, 30, 6, 24, 7, 90, 365, 100 (`design.md`, "Follows"). `FOLLOW_COPY_DAYS` 0 keeps a copy of a page at each look, it does not turn the copies off | the same |
| `EVENTS_CLIENTS`, `EVENTS_<NAME>_CLIENT_ID`, `EVENTS_<NAME>_URL`, `EVENTS_<NAME>_SECRET` | the patch apps that get events (see "Events to patch apps"). Optional: without them, Stash sends none | its own endpoints and secrets, of staging apps only |
| `GOOD_JOB_MAX_THREADS` | `2`. The `events` and `huggingface` queues have one more thread each | `1`, and the same |

The worker needs `/tmp` with room for a capture (a video or a repository), and `/dev/shm` of at least 1 GB or Chromium with `--disable-dev-shm-usage` (already set). Give the worker container 2 GB of memory. Chromium draws WebGL in software (`--use-angle=swiftshader --enable-unsafe-swiftshader`, see `design.md`, "Dynamic pages"): a canvas-heavy page can hold one CPU for the half minute before the capturer freezes it, and the second flag trades shader-compiler hardening for working WebGL, with the container as the boundary. Debian's `chromium` package ships the SwiftShader libraries the flags need.

The worker reaches the internet for captures only through `NetworkGuard` and its egress proxy on 127.0.0.1 (`design.md`, "Private addresses"), so a capture cannot read a host on the tailnet or the host's network. As a second layer, give the worker container an egress rule that drops new connections to private ranges (10/8, 172.16/12, 192.168/16, 100.64/10, 169.254/16, fc00::/7, fe80::/10) except the central database, Weave and the event endpoints below.

### Events to patch apps

Stash sends signed events to the patch apps that these variables name (`api.md`, "Events"). `EVENTS_CLIENTS` is a list of short names with commas between them (letters, digits and `_`). Each name has three variables, with the name in capitals:

```sh
EVENTS_CLIENTS=krater
EVENTS_KRATER_CLIENT_ID=YOUR_KRATER_CLIENT_ID_HERE
EVENTS_KRATER_URL=https://krater.example.org/YOUR_EVENTS_PATH_HERE
EVENTS_KRATER_SECRET=YOUR_SIGNING_SECRET_HERE
```

- `CLIENT_ID` is the Weave `client_id` of the app's token for the `stash` scope.
- `URL` is the app's endpoint. It can be on the tailnet or another private network (10/8, 172.16/12, 192.168/16, 100.64/10, fc00::/7), with `http` or `https`. A public address needs `https`. Loopback and link-local addresses are refused, also in development: use the LAN address of the machine there.
- `SECRET` is a random string of at least 32 characters, one for each app (`openssl rand -hex 32`). The app has the same value. To change it, change both: Stash signs each try with the present value.
- **Staging has its own endpoints and secrets.** Never put a production app in the staging file, or the reverse. With different secrets, an event that goes to the wrong environment fails its signature check.
- The web container and the worker both need the variables: a follow that stops through the API makes its event in the web process.
- An entry that is wrong is left out, and changes make no events for that app. The boot log and `/admin/events` name the variable to fix. Events that already wait are tried again for about a day, so a quick correction loses none of them.

## What the infra module must provide

1. **The database role and schema.** A login role `stash` in `patchwork-central`, and a schema `stash` that the role owns (hosts/central-db-schema.nix).
2. **The pg_trgm extension**, in the `stash` schema of `patchwork-central`: `CREATE EXTENSION IF NOT EXISTS pg_trgm SCHEMA stash;`. `stash.extensions` in the infra repo's `hosts/central-db-schema.nix` declares it, and `central-db-setup` creates it on skein and hem. The role `stash` has `CONNECT` on the database and nothing else, so it cannot add an extension itself. The schema matters: an extension lives in one schema, and `gin_trgm_ops` has to be on the role's `search_path`, which holds `stash` alone. When pg_trgm is already in `public`, move it with `ALTER EXTENSION pg_trgm SET SCHEMA stash` after checking that no other app uses it there. The archive search indexes need it, and the migration that adds them stops with a message when it is not usable. Deploy the database host before the app.
3. **The files.** Either a host directory for the `disk` service, bind-mounted into both containers at the same path and owned by uid 1000 (the `rails` user in the image), with a backup; or an S3-compatible bucket and a key pair with read and write on it. The first deploy (hank, `modules/stash` in infra) uses the directory.
4. **The Weave app.** An OAuth application in Weave with the redirect URI, the scopes `openid profile email roles` for sign-in, and `introspect` so that Stash can check patch apps' tokens. App roles `viewer`, `archivist`, `admin`.
5. **A Traefik router on alastor** for the hostname, to the host's nginx on the tailnet, as for Quilt and Krater.
6. **The env file** as an agenix secret, with the variables above.

## Patch apps

A patch app that calls the API needs a Weave `client_credentials` token with the scope `stash`. Allow that scope on the patch app in Weave. See [api.md](api.md).
