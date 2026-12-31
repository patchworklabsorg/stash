#!/usr/bin/env bash
# Audits the gems and opens one issue for the advisories that no open issue of this script lists.
# Exits 0 when it found advisories and reported them. Fails when the audit or GitHub fails.
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# bundler-audit exits 1 for an advisory and also for an error. After an error there is no report,
# and jq fails below.
bin/bundler-audit check --update --format json --output "$tmp/report.json" || true

# Only issues that this workflow opened count: anybody can open an issue in a public repo.
# --app github-actions finds nothing on GitHub, so this is a search.
gh issue list --search 'author:app/github-actions' --state open --limit 200 --json body > "$tmp/issues.json"

# "key" is the text that marks an advisory as reported.
jq -e --slurpfile issues "$tmp/issues.json" '
  ([$issues[0][].body] | join("\n")) as $reported
  | [.results[]
      | if .type == "unpatched_gem" then
          { name: .gem.name,
            key: "`\(.gem.name)` \(.advisory.id):",
            text: "[\(.advisory.title)](\(.advisory.url)). Installed: \(.gem.version). Fixed in: \(.advisory.patched_versions | join(" or ") | if . == "" then "no version yet" else . end)." }
        else
          { name: "insecure source", key: "`\(.source)`:", text: "the gem source is not secure." }
        end]
  | unique_by(.key)
  | map(select(.key as $key | $reported | contains($key) | not))
' "$tmp/report.json" > "$tmp/new.json"

count=$(jq length "$tmp/new.json")
echo "New advisories: $count"
[ "$count" -gt 0 ] || exit 0

{
  echo "The daily gem audit found advisories that no open issue lists."
  echo
  jq -r '.[] | "- \(.key) \(.text)"' "$tmp/new.json"
  echo
  echo "Update the gems. If an advisory does not apply to Stash, add it to \`config/bundler-audit.yml\` with the reason. The audit does not report these advisories again while this issue is open."
} > "$tmp/body.md"

gh issue create --label dependencies --body-file "$tmp/body.md" \
  --title "fix(deps): gem advisories for $(jq -r 'map(.name) | unique | join(", ") | .[:200]' "$tmp/new.json")"
