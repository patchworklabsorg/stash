# API for patch apps

A patch app such as Krater sends URLs with a Weave token, reads the archives and follows URLs. The contract is `docs/api.md`.

## Sub-features

- `api-auth` refuses a call without a good token.
- `api-archive` creates an archive once and reads it back.
- `api-follow` starts, reads and stops a follow.

## How to get to it (user POV)

- Call `/api/v1/archives`, `/api/v1/follows` or `/api/v1/access` with `Authorization: Bearer <token>`.
- What an app made shows on the pages too, with `by app <client_id>`.

## Driving it with stash-verify

Preconditions: the run is launched. Its stand-in for Weave knows two tokens: `verify-app` has the scope `stash`, `verify-no-scope` does not. `api` uses `verify-app` unless `VERIFY_TOKEN` is set.

- **Refuse bad tokens.** The answers are `401 invalid_token` for no token and an unknown one, and `403 insufficient_scope`.

  ```sh
  VERIFY_TOKEN= "$SV" api api-auth GET "/api/v1/archives?url=https://example.com/"
  VERIFY_TOKEN=unknown "$SV" api api-auth GET "/api/v1/archives?url=https://example.com/"
  VERIFY_TOKEN=verify-no-scope "$SV" api api-auth GET "/api/v1/archives?url=https://example.com/"
  ```

- **Create and read an archive.** The first call answers `201`, and the same call again answers `200` with the same `id`. A private address answers `422`. The list then has one archive.

  ```sh
  "$SV" api api-archive POST /api/v1/archives '{"url":"https://example.edu/","note":"api verify","reference":{"project":"p1","submission":"s1"}}'
  "$SV" api api-archive POST /api/v1/archives '{"url":"https://example.edu/","note":"api verify","reference":{"project":"p1","submission":"s1"}}'
  "$SV" api api-archive POST /api/v1/archives '{"url":"http://127.0.0.1/"}'
  "$SV" api api-archive GET "/api/v1/archives?url=https://example.edu/"
  ```

- **See it as a person.** The page says `by app verify-app` and reaches `done`.

  ```sh
  "$SV" drive api-archive <<'RUBY'
  sign_in "Vic Viewer"
  visit "/archives"
  click "https://example.edu/"
  gone "Captures are running", within: 120
  see "by app verify-app"
  see "page.mhtml"
  shot "page"
  RUBY
  ```

- **Follow a URL.** The first call answers `201` with `state` `active`. Take the `id` of it for the next two: `DELETE` answers with `state` `stopped`, and `GET` says the same.

  ```sh
  "$SV" api api-follow POST /api/v1/follows "{\"url\":\"https://example.edu/\",\"ends_at\":\"$(date -u -v+30d +%Y-%m-%dT00:00:00Z 2>/dev/null || date -u -d '+30 days' +%Y-%m-%dT00:00:00Z)\"}"
  id=$(sed -n 's/^ *"id": "\(fol_[^"]*\)".*/\1/p' "$EV"/api-follow/*-api.txt | head -1)
  "$SV" api api-follow DELETE "/api/v1/follows/$id"
  "$SV" api api-follow GET "/api/v1/follows/$id"
  ```

## Gotchas

- The stand-in proves Stash's side of the token check only. It does not prove that the real Weave answers the same way.
- The `submission` in `reference` makes the second `POST` the same archive. Without it, the second call makes a new one.
- Events to patch apps are off in a run, so nothing here proves their delivery.
