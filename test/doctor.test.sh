#!/usr/bin/env bash
#
# test/doctor.test.sh — the four network- and render-facing checks
# scripts/doctor.sh added on top of test/config-schema.test.sh's coverage of
# its configuration half (docs/spec/implementation/README.md component 14):
# write access to every target repository, Claude credentials, the rendered
# crontab, and the `nice` reordering report.
#
# scripts/doctor.sh has no override variable for `gh` or `claude` (unlike
# lib/labels.sh's LABELS_GH) — it calls both by their bare name — so both are
# stubbed by prepending a directory to PATH. These assertions therefore run
# *without* --offline: --offline is what test/config-schema.test.sh already
# covers, and skipping every network-gated check here would leave the checks
# themselves untested. No real network call is possible through `gh` or
# `claude`, because neither ever resolves to anything but the stubs below.
#
# lib/approver-token.sh's live installation-permissions read (D18 Stage 3,
# agent-ops#575) is the one exception: it calls `curl` directly, stubbed the
# same way test/approver-token.test.sh stubs it, through APPROVER_TOKEN_CURL
# — never left to resolve to a real `curl`. Every invocation below also
# explicitly clears PULLWRIGHT_APPROVER_APP_ID/_INSTALLATION_ID/
# _PRIVATE_KEY_PATH and, since D25/agent-ops#607 added a second identity,
# PULLWRIGHT_AUTHOR_APP_ID/_INSTALLATION_ID/_PRIVATE_KEY_PATH too (`env -u`)
# before setting any of its own: a node this suite runs on may carry the
# fleet's own real Approver or forge authoring App credentials in its
# environment, and without the clear this check would sign a real JWT and
# call the real GitHub API using them.
#
# The renderer-failure and missing-template cases use the real
# deploy/docker/render-crontab.sh rather than a stub: a config whose
# schedule.excluded_minutes rules out every minute is a genuine failure the
# real renderer already produces, and a missing template is reproduced by
# running a trimmed copy of the repository that omits it — so what is under
# test is doctor.sh's own reaction, not a fabricated substitute for the
# renderer's behaviour.
#
# No test framework is used (none exists elsewhere in this repo); this is a
# plain bash script with hand-rolled assertions. Run it directly:
#
#   ./test/doctor.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCTOR="$SCRIPT_DIR/scripts/doctor.sh"
# shellcheck source=lib/version.sh
source "$SCRIPT_DIR/lib/version.sh"
# The same slug doctor.sh's own ruleset check resolves for itself — derived
# rather than hardcoded, so this suite is not the thing that breaks when this
# checkout's remote (or a built image's stamp) differs from the usual one.
self_repo="$(jq -r '.repo // empty' <<<"$(agent_ops_version "$SCRIPT_DIR")" 2>/dev/null)"
CONFIG="$SCRIPT_DIR/config.json"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$desc"
  else
    printf 'FAIL - %s\n     expected: %s\n     actual:   %s\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}
assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$desc"
  else
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}
assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

# --- The stubbed gh -------------------------------------------------------
# Four endpoints doctor.sh's new checks reach: `repos/<slug>` (write access +
# archived, this suite's STUB_REPO_JSON piped through the *real* jq — the
# same filter doctor.sh passes to --jq — so what is under test is doctor.sh's
# reaction to gh's shape, not a hand-rolled restatement of it), `repos/<slug>/
# labels`, answered from STUB_REPO_LABELS — newline-separated names, exactly
# the shape `--jq '.[].name'` would print — defaulting to empty so the
# pre-existing label check neither fails nor adds noise this suite has to
# filter around, and `repos/<slug>/rulesets` + `repos/<slug>/rulesets/<id>`
# (STUB_RULESETS_JSON, STUB_RULESET_DETAIL_JSON — the closing-keyword
# ruleset-drift check, TD-PPagop-26080802). `auth status`, `api user` and
# `--version` are what the rest of doctor.sh's GitHub/Toolchain sections call
# regardless of what this suite is testing.
stub_bin="$tmp/bin"
mkdir -p "$stub_bin"
cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
set -u
case "$1" in
  --version) printf 'gh version 0.0.0 (stub)\n'; exit 0 ;;
  auth)
    [[ "$2" == "status" ]] && exit 0
    exit 1 ;;
  api)
    endpoint="$2"; shift 2
    jq_filter="."
    while (( $# > 0 )); do
      case "$1" in
        --jq) jq_filter="$2"; shift 2 ;;
        --paginate) shift ;;
        *) shift ;;
      esac
    done
    case "$endpoint" in
      rate_limit)
        # The PAT-expiry read (agent-ops#694,
        # token_expiry_header, lib/token-expiry.sh): `--include` dumps raw
        # HTTP headers ahead of the JSON body, exactly as the real `gh`
        # does. STUB_TOKEN_EXPIRY_HEADER unset reproduces an installation
        # token, or any personal access token minted with no expiry (no
        # such header at all); STUB_RATE_LIMIT_FAIL=1 reproduces a call that
        # cannot be read.
        [[ "${STUB_RATE_LIMIT_FAIL:-0}" != "1" ]] || exit 1
        printf 'HTTP/2.0 200 OK\r\n'
        printf 'Content-Type: application/json; charset=utf-8\r\n'
        if [[ -n "${STUB_TOKEN_EXPIRY_HEADER:-}" ]]; then
          printf 'Github-Authentication-Token-Expiration: %s\r\n' "$STUB_TOKEN_EXPIRY_HEADER"
        fi
        printf '\r\n'
        printf '{"resources":{"core":{"remaining":4999},"graphql":{"remaining":999}}}' \
          | jq -c "$jq_filter" ;;
      graphql)
        # lib/merge-queue.sh's `merge_queue_for_branch` (the allow_auto_merge
        # pairing check, agent-ops#532) is the only GraphQL read this suite
        # ever triggers, so the query text itself is never inspected —
        # STUB_MERGE_QUEUE_JSON is the raw `mergeQueue` value (`null`, or an
        # object literal). `merge_queue_for_branch` passes no `--jq` — it
        # reads this envelope whole and extracts the field itself, so that a
        # JSON `null` stays a `null` instead of arriving as the empty line
        # `gh --jq` raw-prints for one — so jq_filter is the `.` default
        # here and the body is served verbatim. STUB_MERGE_QUEUE_FAIL=1 is a
        # transport-level failure.
        [[ "${STUB_MERGE_QUEUE_FAIL:-0}" != "1" ]] || exit 1
        printf '{"data":{"repository":{"mergeQueue":%s}}}' "${STUB_MERGE_QUEUE_JSON:-null}" \
          | jq -c "$jq_filter" ;;
      user) printf '"stub-user"\n' ;;
      repos/*/labels) printf '%s' "${STUB_REPO_LABELS:-}" ;;
      repos/*/contents/*)
        # The fleet-flag read (merge_autonomy_kill_state's kill-switch fetch,
        # requirement 2.3b). STUB_FLEET_FLAG_JSON is the record the flag file
        # holds, served the way the contents API does (base64 under .content);
        # unset, the flag file does not exist (a 404 whose repo probe then
        # lands on `repos/*` below); STUB_FLEET_FLAG_FAIL=1 is a
        # transport-level failure — exit 1 with no HTTP status at all.
        [[ "${STUB_FLEET_FLAG_FAIL:-0}" != "1" ]] || exit 1
        flag_json="${STUB_FLEET_FLAG_JSON:-}"
        if [[ -z "$flag_json" ]]; then
          echo "gh: Not Found (HTTP 404)" >&2
          exit 1
        fi
        printf '{"content":"%s"}' "$(printf '%s' "$flag_json" | base64 -w0)" | jq -c "$jq_filter" ;;
      repos/*/rulesets/*)
        [[ "${STUB_RULESET_DETAIL_FAIL:-0}" != "1" ]] || exit 1
        # Per-id detail first (`STUB_RULESET_DETAIL_JSON_<id>`), so a case can
        # give two rulesets *different* rules — what the strictest-wins check
        # needs and one shared fixture cannot express — falling back to the
        # single shared fixture every other case still uses.
        detail_var="STUB_RULESET_DETAIL_JSON_${endpoint##*/}"
        detail_json="${!detail_var:-${STUB_RULESET_DETAIL_JSON:-}}"
        [[ -n "$detail_json" ]] || detail_json='{}'
        printf '%s' "$detail_json" | jq -c "$jq_filter" ;;
      repos/*/rulesets)
        [[ "${STUB_RULESETS_FAIL:-0}" != "1" ]] || exit 1
        rulesets_json="${STUB_RULESETS_JSON:-}"
        [[ -n "$rulesets_json" ]] || rulesets_json='[]'
        printf '%s' "$rulesets_json" | jq -c "$jq_filter" ;;
      repos/*)
        [[ "${STUB_REPO_FAIL:-0}" != "1" ]] || exit 1
        # Not a brace-default here (docs/spec/implementation/README.md's
        # Gotchas table, agent-ops#933) — bash's `${VAR:-…}` parsing gets
        # confused when the default text itself contains an unescaped brace,
        # and silently appends a stray one to the *set* value too.
        repo_json="${STUB_REPO_JSON:-}"
        [[ -n "$repo_json" ]] || repo_json='{}'
        printf '%s' "$repo_json" | jq -c "$jq_filter" ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$stub_bin/gh"

# --- The stubbed claude ----------------------------------------------------
cat > "$stub_bin/claude" <<'STUB'
#!/usr/bin/env bash
set -u
if [[ "$1" == "--version" ]]; then
  printf 'stub-claude 0.0.0 (Claude Code)\n'
  exit 0
fi
if [[ "$1" == "auth" && "$2" == "status" ]]; then
  if [[ "${STUB_CLAUDE_NO_AUTH_SUBCOMMAND:-0}" == "1" ]]; then
    printf 'error: unknown command "auth" for "claude"\n' >&2
    exit 1
  fi
  # Not `${STUB_CLAUDE_AUTH_JSON:-{…}}` — see the gh stub's comment on why a
  # brace-shaped default breaks the substitution even when the var is set.
  auth_json="${STUB_CLAUDE_AUTH_JSON:-}"
  [[ -n "$auth_json" ]] || auth_json='{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'
  printf '%s\n' "$auth_json"
  exit 0
fi
exit 1
STUB
chmod +x "$stub_bin/claude"

# --- The stubbed curl -------------------------------------------------------
# scripts/doctor.sh's xAI api lane live probe (GET
# https://api.x.ai/v1/api-key) is the only bare `curl` call this suite's
# fixtures ever reach: the egress section's own curl calls are skipped
# outright (AGENT_OPS_ROLE is unset in this suite, so that section's own
# `skip` branch runs before any curl call), and every GitHub App token read
# goes through its own *_CURL override (APPROVER_TOKEN_CURL,
# AUTHOR_TOKEN_CURL), never PATH. STUB_XAI_API_KEY_FAIL=1 reproduces a
# request that cannot be made at all, or that xAI answers with a non-2xx —
# `curl -f` treats both the same way: a non-zero exit, no body.
cat > "$stub_bin/curl" <<'STUB'
#!/usr/bin/env bash
set -u
url=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
case "$url" in
  https://api.x.ai/v1/api-key)
    [[ "${STUB_XAI_API_KEY_FAIL:-0}" != "1" ]] || exit 1
    # Not a brace-shaped default — see the gh stub's comment on why that
    # breaks the substitution even when the variable is set.
    body="${STUB_XAI_API_KEY_JSON:-}"
    [[ -n "$body" ]] || body='{"api_key_blocked":false,"api_key_disabled":false,"team_blocked":false}'
    printf '%s' "$body"
    exit 0 ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$stub_bin/curl"

# --- The stubbed grok --------------------------------------------------------
# `--version` (the "grok is installed" check) is the only call this suite
# needs a real answer from. The stream-flushing probe further down is
# exercised the same way the Claude section's own probe already is above:
# a stub that falls through to `exit 1` on every other invocation makes the
# backgrounded process finish before the liveness loop's first `kill -0`, so
# the check reports its "produced nothing at all" skip rather than waiting
# out the full 120s.
cat > "$stub_bin/grok" <<'STUB'
#!/usr/bin/env bash
set -u
if [[ "$1" == "--version" ]]; then
  printf 'stub-grok 0.0.0\n'
  exit 0
fi
exit 1
STUB
chmod +x "$stub_bin/grok"

# --- A single-target-repo fixture, so the stub above only ever has to
#     answer one `repos/<slug>` call per run. Review repos, state_repo and the
#     Enabler are all switched off for the same reason — none of them is
#     what this suite tests, and every one left on is another call the stub
#     would need to arbitrate.
#
#     The D18 autonomy keys are deleted for a different reason: the merge
#     autonomy assertions below are *cross-key* rules, and each one wants a
#     specific combination of set and unset. They were written when the
#     shipped config carried none of these keys, so "unset" came for free and
#     each test only ever set what it needed. Stage 1 entry then set
#     merge_autonomy, approver_app_id and the model tiers for real, and six
#     assertions inverted — every one that depended on a key being absent
#     (#546). Deleting them here restores the known-empty baseline those
#     assertions are written against, so each test states its own combination
#     explicitly and none of them depends on what the fleet's current stage
#     happens to be.
#
#     `schedule` is pinned for a third reason, and the plainest one: the
#     crontab report below asserts the exact minutes it renders, and every one
#     of those minutes came from whatever the shipped `schedule` happened to
#     say. Changing a cadence in config.json is a configuration change, and it
#     must not oblige anyone to re-derive an assertion here — so the block
#     states its own, deliberately unlike the shipped values, and the
#     assertions read from it.
#
#     `providers` is stated for the same reason: the lane assertions below
#     (#2240) are about the default lanes — api weight 1, subscription weight
#     0, neither with an explicit `enabled` — so the fixture names Anthropic
#     with no `lanes` block at all, whatever the shipped one says. The shipped
#     block has its own assertion, which reads it back. ---
slug="acme-org/target-repo"
base_config="$tmp/base-config.json"
jq --arg slug "$slug" '
  .repos = [{slug: $slug, sources: ["security", "abandoned-drafts"]}]
  | .repository_review.repos = []
  | .state_repo = ""
  | .enabler_model = ""
  | .enabler_assignee = ""
  | .schedule = {cycle_hours: "*", cycle_interval_minutes: 20, excluded_minutes: [],
                 review_hour: 4, review_offset_minutes: 25, heartbeat_minutes: 6,
                 state_sync_push_minutes: 8, state_sync_fetch_minutes: 9,
                 log_rotation_minute: 23}
  | del(.merge_autonomy, .approver_app_id, .approver_model_default,
        .approver_model_complex, .approver_model_critical, .escalation_autonomy)
  | .providers = {anthropic: {substrate: "claude-code"}}
' "$CONFIG" > "$base_config"

# xAI fixtures (issue #2369): a provider named "grok_main" — deliberately not
# "xai" — with substrate grok-build, so the PROVIDER_LANES lookup keyed by
# the configured provider's own name is actually exercised rather than
# merely matching the literal most tests would reach for.
# xai_config carries no explicit `lanes`, so its assertions are about the
# default lanes, the same convention base_config's own anthropic entry
# follows above. xai_lanes_config layers explicit, distinct weight/enabled
# values on top, to prove that lookup reads grok_main's own lanes rather
# than falling back to those defaults.
xai_config="$tmp/xai-config.json"
jq '.providers.grok_main = {substrate: "grok-build"}' "$base_config" > "$xai_config"

xai_lanes_config="$tmp/xai-lanes-config.json"
jq '.providers.grok_main = {substrate: "grok-build",
      lanes: {api: {weight: 7, enabled: true}, subscription: {weight: 2, enabled: false}}}' \
  "$base_config" > "$xai_lanes_config"

# run_doctor [VAR=value…] [-- extra doctor.sh args]
# Never passes --offline: that path is test/config-schema.test.sh's, and
# skipping the network-gated checks here would leave them untested. PATH is
# replaced, not prepended, for the two stubs' own invocations (gh, claude) —
# everything else doctor.sh calls (jq, bash) still resolves normally because
# the stub scripts run through /usr/bin/env bash on the real PATH.
rc=0
out=""
run_doctor() {
  local env_pairs=() extra_args=()
  while (( $# > 0 )); do
    if [[ "$1" == "--" ]]; then shift; extra_args=( "$@" ); break; fi
    env_pairs+=( "$1" ); shift
  done
  out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u ANTHROPIC_WORKSPACE_ID -u ANTHROPIC_CUSTOM_HEADERS -u NOTIFY_WEBHOOK_URL -u XAI_API_KEY -u GROK_HOME PATH="$stub_bin:$PATH" "${env_pairs[@]}" \
    bash "$DOCTOR" --config "${doctor_config:-$base_config}" "${extra_args[@]}" 2>&1)"
  rc=$?
}

# --- Write access: permissions.push true / false / absent, and archived ---

run_doctor STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}'
assert_contains "permissions.push true is reported writable" \
  "[ ok ] $slug is writable — the token can push claim branches" "$out"

run_doctor STUB_REPO_JSON='{"permissions":{"push":false},"archived":false}'
assert_contains "permissions.push false is a failure — a cycle would lose work at push" \
  "[fail] $slug is readable but not writable with this token" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

run_doctor STUB_REPO_JSON='{"archived":false}'
assert_contains "an absent .permissions is a skip, never a fail — it is unauthenticated, not unwritable" \
  "[skip] $slug's write permission is not visible to this token" "$out"

run_doctor STUB_REPO_JSON='{"permissions":{"push":true},"archived":true}'
assert_contains "an archived repo fails even though the token could otherwise push" \
  "[fail] $slug is archived" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# repository_review.repos gets the same write-access check as repos[] — the
# Reviewer stage pushes a branch and opens a PR against them exactly as an
# Implementer does against a target repo, so a review repo the token can read
# but not push to loses the review the same way a target repo loses an item.
review_config="$tmp/review-config.json"
jq --arg slug "$slug" '.repos = [] | .repository_review.repos = [{slug: $slug}]' "$base_config" > "$review_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" STUB_REPO_JSON='{"permissions":{"push":false},"archived":false}' \
  bash "$DOCTOR" --config "$review_config" 2>&1)"
rc=$?
assert_contains "repository_review.repos names a repo the token cannot push to" \
  "[fail] $slug is readable but not writable with this token" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# state_repo shares check_repo_access with repos[] and repository_review.repos — this is
# what catches the two verdicts drifting apart, the way a hand-rolled
# state_repo check once folded an absent `.permissions` into `fail` rather
# than `skip` (it cannot be asked, which is not evidence it cannot push).
state_repo_config="$tmp/state-repo-config.json"
jq --arg slug "$slug" '.repos = [] | .repository_review.repos = [] | .state_repo = $slug' "$base_config" > "$state_repo_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" STUB_REPO_JSON='{"archived":false}' \
  bash "$DOCTOR" --config "$state_repo_config" 2>&1)"
assert_contains "state_repo with no visible .permissions is a skip, not a fail" \
  "[skip] $slug's write permission is not visible to this token" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  bash "$DOCTOR" --config "$state_repo_config" 2>&1)"
assert_contains "state_repo writable is reported with its own wording" \
  "[ ok ] $slug is readable and writable — the fleet's shared state can replicate" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" STUB_REPO_JSON='{"permissions":{"push":false},"archived":false}' \
  bash "$DOCTOR" --config "$state_repo_config" 2>&1)"
assert_contains "state_repo unwritable is reported with its own wording" \
  "[fail] $slug is readable but not writable with this token" "$out"

# --- label_prefix collision: an existing, uncatalogued label under the
#     configured prefix would be silently deleted by target's own MODE full
#     the next time this repository is reconciled (TD-PPagop-26082809's
#     hazard (a); lib/labels.sh's labels_reconcile_role, requirement 6a) ---

run_doctor STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  STUB_REPO_LABELS=$'pw::not-catalogued\npw::type:tech-debt'
assert_contains "an existing pw::-prefixed label the catalogue does not name fails, naming the delete risk" \
  "[fail] $slug already has a \"pw::not-catalogued\" label matching label_prefix (\"pw::\") that no catalogued label names" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

run_doctor STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  STUB_REPO_LABELS=$'pw::type:tech-debt'
assert_not_contains "an existing pw::-prefixed label the catalogue does name is not a collision" \
  "already has a" "$out"

prefix_empty_config="$tmp/prefix-empty-config.json"
jq '.label_prefix = ""' "$base_config" > "$prefix_empty_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' STUB_REPO_LABELS='pw::not-catalogued' \
  bash "$DOCTOR" --config "$prefix_empty_config" 2>&1)"
assert_not_contains "label_prefix set empty disables the collision check entirely, same as it disables reconciliation" \
  "already has a" "$out"

# --- Write access under the forge authoring App (agent-ops#1397) ----------
# Since the Author App went live (#1396) the seam leaves GH_TOKEN empty in
# every cron child, so `gh` mints an installation token — and GitHub answers
# `GET /repos/<slug>` with `.permissions` *present and every member false*,
# whatever that installation was really granted. `pull: false` on a read that
# has just succeeded is the tell. Read literally, that is `push == false`,
# which is how this check produced seven fails a node on all four nodes at
# once (#1398) against a token that was authoring pull requests throughout.
# So the App path reads the installation's own record instead: `contents:
# write` for what it may do, and a repository selection covering this
# repository for where it may do it.
#
# Stubbed the same way the Approver's installation reads below are — a real
# throwaway RSA key, so the JWT is signed for real, and a stub curl through
# AUTHOR_TOKEN_CURL, never a real one. It dispatches on URL because four
# reads reach it: the mint, the permissions, the repository selection, and
# `GET /app` for the identity line.
author_key="$tmp/author-perm-key.pem"
openssl genrsa -out "$author_key" 2048 >/dev/null 2>&1
author_curl="$tmp/author-curl"
author_cache="$tmp/author-token-cache"
mkdir -p "$author_cache"
cat > "$author_curl" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
cat >/dev/null 2>&1
url=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
case "$url" in
  */access_tokens)
    printf '{"token":"ghs_author_stub","expires_at":"2099-01-01T00:00:00Z"}\n201'
    exit 0 ;;
  */app)
    printf '{"slug":"pullwright-author"}\n200'
    exit 0 ;;
  */installation/repositories*)
    [[ -f "$d/author_repos_fail" ]] && exit 1
    printf '%s\n%s' "$(cat "$d/author_repos_body" 2>/dev/null || echo '{}')" \
                    "$(cat "$d/author_repos_status" 2>/dev/null || echo 200)"
    exit 0 ;;
esac
[[ -f "$d/author_perm_fail" ]] && exit 1
printf '%s\n%s' "$(cat "$d/author_perm_body" 2>/dev/null || echo '{}')" \
                "$(cat "$d/author_perm_status" 2>/dev/null || echo 200)"
STUB
chmod +x "$author_curl"
stub_author_perm() {
  printf '%s' "${1:-200}" > "$tmp/author_perm_status"
  printf '%s' "$2" > "$tmp/author_perm_body"
  rm -f "$tmp/author_perm_fail"
}
stub_author_repos() {
  printf '%s' "${1:-200}" > "$tmp/author_repos_status"
  printf '%s' "$2" > "$tmp/author_repos_body"
  # The mint is cached per installation, and the selection read rides on it;
  # clearing the cache keeps each case's own stub the one that answers.
  rm -f "$tmp/author_repos_fail"
  rm -f "$author_cache"/* 2>/dev/null || true
}
# What GitHub really answers a repository read made with an installation
# token — verbatim, including the `pull: false` that gives the field away as
# no report on this token at all.
app_repo_json='{"permissions":{"admin":false,"maintain":false,"pull":false,"push":false,"triage":false},"archived":false}'
# run_doctor_app CONFIG [VAR=value…] — the App configured and GH_TOKEN
# exported empty, which is precisely the cron view (`docker compose exec`
# inherits the container's *config* environment instead, which is why an
# interactive doctor run disagreed with `.doctor-status.json` throughout
# #1398).
run_doctor_app() {
  local cfg="$1"; shift
  out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID \
      -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH \
      -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u ANTHROPIC_API_KEY \
      PATH="$stub_bin:$PATH" GH_TOKEN= \
      PULLWRIGHT_AUTHOR_APP_ID=4907434 PULLWRIGHT_AUTHOR_INSTALLATION_ID=160827220 \
      PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" \
      AUTHOR_TOKEN_CURL="$author_curl" AUTHOR_TOKEN_CACHE_DIR="$author_cache" \
      STUB_REPO_JSON="$app_repo_json" "$@" \
      bash "$DOCTOR" --config "$cfg" 2>&1)"
  rc=$?
}

stub_author_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
stub_author_repos 200 "$(printf '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"%s"}]}' "$slug")"
run_doctor_app "$base_config"
assert_contains "an App installation granted contents:write over this repo is writable, whatever .permissions says" \
  "[ ok ] $slug is writable — the token can push claim branches" "$out"
assert_not_contains "  ... and the all-false .permissions no longer produces the #1398 fail" \
  "$slug is readable but not writable" "$out"
assert_contains "  ... and the identity line reports the App's own login, not /user's 403" \
  "gh is authenticated as pullwright-author[bot]" "$out"

stub_author_repos 200 '{"total_count":0,"repository_selection":"all","repositories":[]}'
run_doctor_app "$base_config"
assert_contains "a whole-account installation covers this repo by construction" \
  "[ ok ] $slug is writable — the token can push claim branches" "$out"

# The two cases that are genuinely "claims work here and loses it at push"
# under an App, and that this path exists to keep failing.
stub_author_repos 200 "$(printf '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"%s"}]}' "$slug")"
stub_author_perm 200 '{"permissions":{"contents":"read","metadata":"read","pull_requests":"write"}}'
run_doctor_app "$base_config"
assert_contains "an installation granted only contents:read still fails, naming the grant" \
  "[fail] $slug is readable but not writable with this token" "$out"
assert_contains "  ... and says which grant is missing, and that regranting it is an owner act" \
  "is granted contents:read, and pushing a branch needs contents:write" "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"

stub_author_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
stub_author_repos 200 '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"acme-org/some-other-repo"}]}'
run_doctor_app "$base_config"
assert_contains "an installation whose selection leaves this repo out fails" \
  "[fail] $slug is readable but not writable with this token" "$out"
assert_contains "  ... naming the selection, not the permission, as what is missing" \
  "its repository selection does not cover this repository" "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"

# Unreadable is a skip on both halves, never a fail: a network failure must
# not be able to mint a verdict whose only remedy is an owner act.
stub_author_repos 200 "$(printf '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"%s"}]}' "$slug")"
touch "$tmp/author_perm_fail"
run_doctor_app "$base_config"
assert_contains "an unreadable installation grant is a skip, never a fail" \
  "[skip] $slug's write access with the forge authoring App" "$out"
assert_not_contains "  ... and never the writable verdict either" \
  "[ ok ] $slug is writable" "$out"
rm -f "$tmp/author_perm_fail"

stub_author_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
stub_author_repos 200 "$(printf '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"%s"}]}' "$slug")"
touch "$tmp/author_repos_fail"
run_doctor_app "$base_config"
assert_contains "an unreadable repository selection is a skip too" \
  "[skip] $slug's write access with the forge authoring App" "$out"
assert_contains "  ... saying the grant was fine and only the coverage is unconfirmed" \
  "carries contents:write, but GitHub did not answer /installation/repositories" "$out"
rm -f "$tmp/author_repos_fail"

# An archived repository is still a fail before either installation read: it
# is a fact about the repository, which the App token reads perfectly well,
# and no grant can push to it.
stub_author_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
run_doctor_app "$base_config" \
  STUB_REPO_JSON='{"permissions":{"admin":false,"maintain":false,"pull":false,"push":false,"triage":false},"archived":true}'
assert_contains "an archived repo fails under the App path too" \
  "[fail] $slug is archived" "$out"

# The PAT path is untouched, and an explicit GH_TOKEN is what selects it:
# lib/gh-shim.sh passes a caller's own token through without minting, so
# `.permissions.push` is once again a real report and must still be believed.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID \
    -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH \
    -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u ANTHROPIC_API_KEY \
    PATH="$stub_bin:$PATH" GH_TOKEN=ghp_a_real_pat \
    PULLWRIGHT_AUTHOR_APP_ID=4907434 PULLWRIGHT_AUTHOR_INSTALLATION_ID=160827220 \
    PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" \
    AUTHOR_TOKEN_CURL="$author_curl" AUTHOR_TOKEN_CACHE_DIR="$author_cache" \
    STUB_REPO_JSON='{"permissions":{"push":false},"archived":false}' \
    bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_contains "with an explicit GH_TOKEN the App is configured but not effective — push:false is believed" \
  "[fail] $slug is readable but not writable with this token" "$out"
assert_not_contains "  ... and the installation's grant is not consulted at all" \
  "the forge authoring App installation for acme-org" "$out"

# --- Publication freshness: outbound health, not self-report (agent-ops#602) --
# A node whose own clock says it is fine is exactly what read fresh for four
# days on 2026-08-08 while state-sync.sh push was silently failing. This
# check reads back `.state-sync-published.json` — state-sync.sh fetch's own
# read-back of what the shared state holds for this node's own branch —
# through the identical `fleet_publication_status` scripts/publish-dashboard.sh
# applies to every fleet-strip row, so the two can never disagree. A `.state_dir`
# override keeps this fixture off the real machine's own state directory.
pub_state_dir="$tmp/pub-state-dir"
mkdir -p "$pub_state_dir"
pub_config="$tmp/pub-config.json"
jq --arg slug "$slug" --arg sd "$pub_state_dir" \
  '.state_repo = $slug | .state_dir = $sd' \
  "$base_config" > "$pub_config"
run_pub_doctor() {
  out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
    bash "$DOCTOR" --config "$pub_config" 2>&1)"
  rc=$?
}

# No publication ever confirmed yet — a warn, not a fail: a fresh install, or
# the short window before this node's first successful fetch, is not a fault.
rm -f "$pub_state_dir/.state-sync-published.json"
run_pub_doctor
assert_contains "no publication cache at all is a warn, not a fail" \
  "[warn] this node has no confirmed publication into $slug yet" "$out"
assert_eq "…and does not fail the run on its own" "0" "$rc"

# A publication confirmed minutes ago is fresh — an idle node with a current
# publication is healthy, exactly the case acceptance criterion 3 asks for.
printf '{"ts":"%s"}' "$(date -u -d '-5 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
  > "$pub_state_dir/.state-sync-published.json"
run_pub_doctor
assert_contains "a fresh publication is reported ok, under the configured threshold" \
  "[ ok ] this node's last confirmed publication into $slug is" "$out"
assert_contains "  ... naming the threshold by its config key" \
  "node_stale_after_minutes threshold" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

# A publication confirmed well past node_stale_after_minutes (30 by default)
# is a fail — a push that has stopped working even while local cycles carry
# on, acceptance criterion 4.
printf '{"ts":"%s"}' "$(date -u -d '-40 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
  > "$pub_state_dir/.state-sync-published.json"
run_pub_doctor
assert_contains "a publication older than the threshold is reported as a fail" \
  "[fail] this node's last confirmed publication into $slug is" "$out"
assert_contains "  ... naming what is likely wrong" \
  "state-sync.sh push has likely stopped working" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# state_repo unset (single-node operation) leaves the check wholly inert — no
# finding at all, never a warn or a fail.
run_doctor
assert_not_contains "with no state_repo configured, publication freshness is not even asked about" \
  "node_stale_after_minutes" "$out"

# --- closing-keyword and changelog-section ruleset drift (requirements 25a
# and 25c, TD-PPagop-26080802, agent-ops#1804) ---
# doctor.sh resolves its own repository's slug via lib/version.sh, not from
# config.repos, so every case below fires regardless of what $base_config
# names — hence no per-case config file, just run_doctor with the ruleset
# stubs set. A non-branch or non-active ruleset in the list is included in
# every fixture to confirm it is filtered out rather than merely absent. The
# two contexts are read in one pass, so each fixture is asserted for both.
noise_ruleset='{"id":1,"target":"tag","enforcement":"active"},{"id":2,"target":"branch","enforcement":"disabled"}'
both_pinned='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"closing-keyword","integration_id":15368},{"context":"changelog-section","integration_id":15368}]}}]}'

if [[ -z "$self_repo" ]]; then
  printf 'skip - closing-keyword/changelog-section ruleset drift cases (could not resolve this checkout'"'"'s own repo slug)\n'
else
  run_doctor \
    STUB_RULESETS_JSON="[$noise_ruleset,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
    STUB_RULESET_DETAIL_JSON="$both_pinned"
  assert_contains "closing-keyword required and pinned to 15368 is ok" \
    "[ ok ] $self_repo's \"default\" branch ruleset requires \"closing-keyword\", pinned to integration_id 15368 (requirement 25a)" "$out"
  assert_contains "changelog-section required and pinned to 15368 is ok" \
    "[ ok ] $self_repo's \"default\" branch ruleset requires \"changelog-section\", pinned to integration_id 15368 (requirement 25c)" "$out"
  assert_eq "and a fully-enforced ruleset does not fail doctor.sh" "0" "$rc"

  run_doctor \
    STUB_RULESETS_JSON="[$noise_ruleset,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
    STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"shellcheck","integration_id":15368}]}}]}'
  assert_contains "closing-keyword absent from required_status_checks is a warn, naming requirement 25a's gap" \
    "[warn] $self_repo's \"default\" branch ruleset does not require \"closing-keyword\" — the check reports without blocking the merge, the exact gap requirement 25a exists to close (issue #240)" "$out"
  assert_contains "changelog-section absent from required_status_checks is a warn, naming requirement 25c's gap" \
    "[warn] $self_repo's \"default\" branch ruleset does not require \"changelog-section\" — the check reports without blocking the merge, the gap requirement 25c names (agent-ops#1804)" "$out"
  assert_eq "a report-only ruleset warns and does not fail doctor.sh" "0" "$rc"

  run_doctor \
    STUB_RULESETS_JSON="[$noise_ruleset,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
    STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"closing-keyword","integration_id":15368}]}}]}'
  assert_contains "one context required and the other not says which is which (ok)" \
    "[ ok ] $self_repo's \"default\" branch ruleset requires \"closing-keyword\", pinned to integration_id 15368" "$out"
  assert_contains "one context required and the other not says which is which (warn)" \
    "[warn] $self_repo's \"default\" branch ruleset does not require \"changelog-section\"" "$out"

  run_doctor \
    STUB_RULESETS_JSON="[$noise_ruleset,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
    STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"closing-keyword","integration_id":99999},{"context":"changelog-section","integration_id":99999}]}}]}'
  assert_contains "closing-keyword required but unpinned is a warn — any app of that name could satisfy it" \
    "[warn] $self_repo's \"default\" branch ruleset requires \"closing-keyword\" without pinning integration_id 15368" "$out"
  assert_contains "changelog-section required but unpinned is a warn too" \
    "[warn] $self_repo's \"default\" branch ruleset requires \"changelog-section\" without pinning integration_id 15368" "$out"

  run_doctor STUB_RULESETS_JSON="[$noise_ruleset]"
  assert_contains "no active branch ruleset targets the default branch — a warn, not a fail, naming both contexts" \
    "[warn] $self_repo has no active branch ruleset targeting the default branch — closing-keyword (requirement 25a) and changelog-section (requirement 25c) are not enforced by any ruleset" "$out"

  run_doctor STUB_RULESETS_FAIL=1
  assert_contains "the rulesets endpoint being unreachable is a skip, not a fail" \
    "[skip] closing-keyword and changelog-section ruleset enforcement — repos/$self_repo/rulesets is not reachable with this token" "$out"
fi

# --- Requirement 38's ruleset dependency (agent-ops#391) --------------------
# `reviewDecision` never becomes `APPROVED` on a repository whose branch
# ruleset requires zero approving reviews, however many humans approve — the
# gap that cost agent-ops#391 a cross-repo investigation to find. The nudge
# itself no longer depends on the field (`_handoff_pr_approved`, lib/
# handoff.sh), but doctor.sh still reports each target repository's own
# `required_approving_review_count` so the quirk is visible up front instead
# of rediscovered. Runs over `base_config`'s own `$slug`, unlike the
# closing-keyword block above, which resolves `self_repo` regardless of
# config.
noise_ruleset_38='{"id":1,"target":"tag","enforcement":"active"},{"id":2,"target":"branch","enforcement":"disabled"}'

run_doctor \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1}}]}'
assert_contains "a ruleset requiring 1 approving review reports it, ok" \
  "[ ok ] $slug's default-branch ruleset requires 1 approving review(s) — reviewDecision reaches APPROVED normally" "$out"

run_doctor \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":0}}]}'
assert_contains "a ruleset requiring 0 approving reviews is a warn naming agent-ops#391" \
  "[warn] $slug's default-branch ruleset requires 0 approving reviews — reviewDecision never becomes APPROVED here" "$out"
assert_contains "  ... explicitly not treated as a requirement 38 fault" \
  "so this is informational, not a requirement 38 fault" "$out"

run_doctor \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"closing-keyword"}]}}]}'
assert_contains "an active default-branch ruleset with no pull_request rule is a skip" \
  "[skip] $slug's default branch has no active ruleset requiring approving reviews" "$out"

run_doctor STUB_RULESETS_JSON="[$noise_ruleset_38]"
assert_contains "no active ruleset targets the default branch at all is the same skip" \
  "[skip] $slug's default branch has no active ruleset requiring approving reviews" "$out"

run_doctor STUB_RULESETS_FAIL=1
assert_contains "the rulesets endpoint being unreachable is its own skip" \
  "[skip] $slug's default-branch ruleset — repos/$slug/rulesets is not reachable with this token" "$out"

# Two active rulesets both targeting the default branch: GitHub enforces the
# strictest applicable rule, so the reported count must be the maximum across
# matches and not whichever the API happened to return last. Asserted in both
# list orders, since a last-wins implementation passes one of them by luck.
strict_1='{"name":"strict","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1}}]}'
lax_0='{"name":"lax","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":0}}]}'

run_doctor \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"},{\"id\":4,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON_3="$strict_1" \
  STUB_RULESET_DETAIL_JSON_4="$lax_0"
assert_contains "two default-branch rulesets report the strictest, not the last (1 then 0)" \
  "[ ok ] $slug's default-branch ruleset requires 1 approving review(s) — reviewDecision reaches APPROVED normally" "$out"

run_doctor \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"},{\"id\":4,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON_3="$lax_0" \
  STUB_RULESET_DETAIL_JSON_4="$strict_1"
assert_contains "  ... and in the other list order (0 then 1)" \
  "[ ok ] $slug's default-branch ruleset requires 1 approving review(s) — reviewDecision reaches APPROVED normally" "$out"

# A ruleset whose count is not a number is no count at all — passed over like
# an absent rule, never compared as the `0` that flips the verdict to warn.
run_doctor \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"},{\"id\":4,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON_3='{"name":"odd","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":"all"}}]}' \
  STUB_RULESET_DETAIL_JSON_4="$strict_1"
assert_contains "a non-numeric required count is passed over, not read as 0" \
  "[ ok ] $slug's default-branch ruleset requires 1 approving review(s) — reviewDecision reaches APPROVED normally" "$out"

run_doctor \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":0}}]}'
assert_eq "and requiring 0 approving reviews is a warn, not a failure" "0" "$rc"

# --- D18 §5.3 (requirement 2.3b): merge_autonomy at agent-merges-routine+
#     while the ruleset still requires code-owner review ---------------------
# Reuses the same ruleset pass as requirement 38's check above (one API read,
# two facts), so the fixture shape is identical; only merge_autonomy and
# require_code_owner_review vary. A per-repo config is needed here, unlike
# the requirement-38 block above, since the level under test lives on
# $base_config itself.
ma_config="$tmp/ma-config.json"

jq '.merge_autonomy = "agent-merges-routine" | .approver_app_id = "123456" | .approver_model_default = "claude-sonnet-5"' "$base_config" > "$ma_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":true}}]}' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "agent-merges-routine with code-owner review still required fails, naming the repo and level" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" but its default-branch ruleset still requires code-owner review" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":false}}]}' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
assert_not_contains "agent-merges-routine with code-owner review off does not fail" \
  "still requires code-owner review" "$out"
assert_contains "and positively confirms the pairing, naming the repo and level" \
  "[ ok ] $slug's merge_autonomy is \"agent-merges-routine\" and its default-branch ruleset requires no code-owner review" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":true}}]}' \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_not_contains "merge_autonomy at the default (human) is unaffected by code-owner review either way" \
  "still requires code-owner review" "$out"
assert_not_contains "and stays silent below the routine tier rather than narrate an inapplicable pairing" \
  "requires no code-owner review" "$out"

ma_approves_config="$tmp/ma-approves-config.json"
jq '.merge_autonomy = "agent-approves" | .approver_app_id = "123456" | .approver_model_default = "claude-sonnet-5"' "$base_config" > "$ma_approves_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":true}}]}' \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_not_contains "agent-approves (below the routine tier) is unaffected by code-owner review" \
  "still requires code-owner review" "$out"
assert_not_contains "and earns no code-owner ok line either" \
  "requires no code-owner review" "$out"

# --- D18 Stage 3 (agent-ops#575): stale-review dismissal and bypass-actor
#     checks, added alongside the code-owner one above — same ruleset pass,
#     same fixture shape, only dismiss_stale_reviews_on_push/bypass_actors
#     vary. ----------------------------------------------------------------
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":false,"dismiss_stale_reviews_on_push":false}}]}' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "agent-merges-routine with stale reviews not dismissed on push fails" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" but its default-branch ruleset does not dismiss stale reviews on push" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":false,"dismiss_stale_reviews_on_push":true}}]}' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
assert_not_contains "agent-merges-routine with stale reviews dismissed on push does not fail" \
  "does not dismiss stale reviews" "$out"
assert_contains "and positively confirms it, naming the repo and level" \
  "[ ok ] $slug's merge_autonomy is \"agent-merges-routine\" and its default-branch ruleset dismisses stale reviews on push" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":false,"dismiss_stale_reviews_on_push":true}}],"bypass_actors":[{"actor_id":1,"actor_type":"Team","bypass_mode":"always"}]}' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "agent-merges-routine with a bypass actor named fails, naming the count" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" but its default-branch ruleset names 1 bypass actor(s)" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_RULESETS_JSON="[$noise_ruleset_38,{\"id\":3,\"target\":\"branch\",\"enforcement\":\"active\"}]" \
  STUB_RULESET_DETAIL_JSON='{"name":"default","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":false,"dismiss_stale_reviews_on_push":true}}],"bypass_actors":[]}' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
assert_not_contains "no bypass actor at all does not fail" \
  "bypass actor(s)" "$out"
assert_contains "and positively confirms none, naming the repo and level" \
  "[ ok ] $slug's merge_autonomy is \"agent-merges-routine\" and its default-branch ruleset names no bypass actor" "$out"

# --- D18 Stage 3 (agent-ops#575): the Approver App installation's live
#     granted permissions (lib/approver-token.sh's
#     approver_token_installation_permissions), stubbed through
#     APPROVER_TOKEN_CURL exactly as test/approver-token.test.sh stubs the
#     same wrapper — a real throwaway RSA key so JWT signing is exercised for
#     real rather than faked, and a stub curl answering the one GET this
#     check makes. ----------------------------------------------------------
perm_key="$tmp/approver-perm-key.pem"
openssl genrsa -out "$perm_key" 2048 >/dev/null 2>&1
perm_curl="$tmp/perm-curl"
perm_cache="$tmp/approver-token-cache"
mkdir -p "$perm_cache"
# Dispatches on the URL, because two different reads reach it now: the JWT-
# signed permissions read (`/app/installations/<id>`) and, behind an
# installation token it must first mint (`…/access_tokens`), the repository
# selection (`/installation/repositories`, agent-ops#721). A stub answering
# one canned body to all three would fail the mint and report the selection
# unreadable in every existing case.
cat > "$perm_curl" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
cat >/dev/null 2>&1
url=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
case "$url" in
  */access_tokens)
    printf '{"token":"ghs_doctor_stub","expires_at":"2099-01-01T00:00:00Z"}\n201'
    exit 0 ;;
  */installation/repositories*)
    [[ -f "$d/repos_curl_fail" ]] && exit 1
    status="$(cat "$d/repos_curl_status" 2>/dev/null || echo 200)"
    body="$(cat "$d/repos_curl_body" 2>/dev/null || echo '{}')"
    printf '%s\n%s' "$body" "$status"
    exit 0 ;;
esac
[[ -f "$d/perm_curl_fail" ]] && exit 1
status="$(cat "$d/perm_curl_status" 2>/dev/null || echo 200)"
body="$(cat "$d/perm_curl_body" 2>/dev/null || echo '{}')"
printf '%s\n%s' "$body" "$status"
STUB
chmod +x "$perm_curl"
stub_perm() {
  local status="${1:-200}" body="$2"
  printf '%s' "$status" > "$tmp/perm_curl_status"
  printf '%s' "$body" > "$tmp/perm_curl_body"
  rm -f "$tmp/perm_curl_fail"
}
# The installation's repository selection: covering $slug by default, so every
# case written before agent-ops#721 keeps the verdict it was written for.
stub_repos() {
  local status="${1:-200}" body="$2"
  printf '%s' "$status" > "$tmp/repos_curl_status"
  printf '%s' "$body" > "$tmp/repos_curl_body"
  rm -f "$tmp/repos_curl_fail" "$perm_cache"/* 2>/dev/null || true
}
stub_repos 200 "$(printf '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"%s"}]}' "$slug")"

stub_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "the exact three permissions live is ok" \
  "[ ok ] the Approver App installation carries exactly contents:write, metadata:read and pull_requests:write" "$out"
assert_eq "and doctor.sh does not fail for it" "0" "$rc"

stub_perm 200 '{"permissions":{"contents":"read","metadata":"read","pull_requests":"write"}}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "a narrower live contents permission fails, naming the gap" \
  "[fail] the Approver App installation's live permissions do not match what this fleet needs: contents is read, needs write" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

stub_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write","issues":"write"}}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_contains "a permission granted beyond the three required fails too, naming it" \
  "issues granted but not required" "$out"

touch "$tmp/perm_curl_fail"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "an unreachable installation endpoint is a skip, never a fail — it degrades gracefully" \
  "[skip] the Approver App installation's live permissions" "$out"
assert_eq "and doctor.sh does not exit non-zero for it" "0" "$rc"
rm -f "$tmp/perm_curl_fail"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_not_contains "with no credential present in this environment, the fleet-wide permissions check stays silent (already warned about separately)" \
  "the Approver App installation carries exactly" "$out"
assert_not_contains "  ... and never prints its own skip line either" \
  "[skip] the Approver App installation's live permissions" "$out"
assert_contains "  ... but the consolidated verdict at agent-approves still names it unconfirmed — the App's own live permissions are exactly what agent-approves needs, credential or no" \
  "$slug's autonomy readiness at \"agent-approves\" could not be fully confirmed — unconfirmed: the Approver App installation's live permissions could not be confirmed" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_not_contains "at human (nothing above human configured), the permissions check stays silent too" \
  "the Approver App installation" "$out"

# --- D18 WI-5 (requirement 8b): merge_autonomy above human needs
#     approver_model_default too, the same pairing approver_app_id already
#     gets — the Approver stage reads it empty as "disabled", so a level
#     above human configured with it empty would silently gain no App review
#     at all, and doctor is where an operator can still see that. -----------
ma_no_model_config="$tmp/ma-no-model-config.json"
jq '.merge_autonomy = "agent-approves" | .approver_app_id = "123456"' "$base_config" > "$ma_no_model_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$ma_no_model_config" 2>&1)"
rc=$?
assert_contains "agent-approves with no approver_model_default fails, naming the level" \
  '[fail] merge_autonomy is "agent-approves" with no approver_model_default configured' "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_not_contains "agent-approves with approver_model_default set does not fail on this pairing" \
  "no approver_model_default configured" "$out"
assert_contains "  ... and positively confirms the level, same as it did before this pairing existed" \
  '[ ok ] merge_autonomy is "agent-approves"' "$out"

run_doctor
assert_not_contains "merge_autonomy at the default (human) needs no approver_model_default" \
  "no approver_model_default configured" "$out"

# --- agent-ops#1147: the Toolchain section's openssl check is gated on the
#     same ma_above_human the Approver credential check above already
#     computes, since openssl is lib/approver-token.sh's hard dependency
#     (agent-ops#407) for RS256-signing the Approver App's JWT — a plain
#     requirement only once some configured merge_autonomy source needs the
#     Approver identity at all. ------------------------------------------
run_doctor
assert_not_contains "merge_autonomy at the default (human) never mentions openssl" \
  "openssl" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_contains "merge_autonomy above human with openssl present reports it ok" \
  "[ ok ] openssl —" "$out"

# A PATH farm that symlinks every executable this suite's real $PATH already
# resolves, except openssl — so the rest of doctor.sh (and everything it
# sources) still finds a real bash/jq/git/etc., and only openssl is
# genuinely absent from PATH, not merely shadowed by an earlier stub.
no_openssl_bin="$tmp/no-openssl-bin"
mkdir -p "$no_openssl_bin"
IFS=: read -ra _openssl_path_dirs <<<"$PATH"
for _d in "${_openssl_path_dirs[@]}"; do
  [[ -d "$_d" ]] || continue
  for _f in "$_d"/*; do
    [[ -f "$_f" && -x "$_f" ]] || continue
    _name="$(basename "$_f")"
    [[ "$_name" == "openssl" ]] && continue
    [[ -e "$no_openssl_bin/$_name" ]] && continue
    ln -s "$_f" "$no_openssl_bin/$_name"
  done
done
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$no_openssl_bin" bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "merge_autonomy above human with openssl genuinely absent fails, naming why" \
  "[fail] openssl is not on PATH; merge_autonomy is above human" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# --- agent-ops#627: escalation_autonomy's adjudicate-first needs the
#     Enabler enabled to run its adjudication pass against ------------------
ea_no_enabler_config="$tmp/ea-no-enabler-config.json"
jq '.escalation_autonomy = "adjudicate-first"' "$base_config" > "$ea_no_enabler_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$ea_no_enabler_config" 2>&1)"
assert_contains "adjudicate-first with the Enabler disabled warns, naming the key" \
  '[warn] escalation_autonomy is "adjudicate-first" but enabler_model is empty' "$out"

ea_enabled_config="$tmp/ea-enabled-config.json"
jq '.escalation_autonomy = "adjudicate-first" | .enabler_model = "claude-opus-5"
    | .enabler_assignee = "octocat"' "$base_config" > "$ea_enabled_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$ea_enabled_config" 2>&1)"
assert_not_contains "adjudicate-first with the Enabler enabled does not warn on this pairing" \
  "enabler_model is empty" "$out"
assert_contains "  ... and positively confirms the level" \
  '[ ok ] escalation_autonomy is "adjudicate-first"' "$out"

run_doctor
assert_contains "always-escalate (the default) needs no enabler_model either" \
  '[ ok ] escalation_autonomy is "always-escalate"' "$out"

# PR #1389: the fourth rung runs the very same pass, so it needs the
# Enabler for exactly the same reason — a rung added without extending this
# pairing check is one whose misconfiguration reports nothing at all.
ea_veto_config="$tmp/ea-veto-config.json"
jq '.escalation_autonomy = "decide-with-veto"' "$base_config" > "$ea_veto_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$ea_veto_config" 2>&1)"
assert_contains "decide-with-veto with the Enabler disabled warns, naming the key" \
  '[warn] escalation_autonomy is "decide-with-veto" but enabler_model is empty' "$out"

# --- agent-ops#532 (D18 WI-7 follow-up): merge_autonomy at
#     agent-merges-routine+ with no merge queue must pair with *both*
#     allow_auto_merge and allow_squash_merge, since landing_arm's no-queue
#     fallback is `gh pr merge --auto --squash`, a call GitHub refuses
#     outright when either of the two is off ---------------------------------
# Reuses $ma_config (merge_autonomy already at agent-merges-routine, with
# approver_app_id/approver_model_default set so those pairings don't also
# fire and add noise to these assertions).
aam_queue_json='{"id":"MQ_kwDOTWpCsc4AA8Qo"}'
aam_ok_json='{"permissions":{"push":true},"archived":false,"allow_auto_merge":true,"allow_squash_merge":true,"default_branch":"main"}'
aam_auto_off_json='{"permissions":{"push":true},"archived":false,"allow_auto_merge":false,"allow_squash_merge":true,"default_branch":"main"}'
aam_squash_off_json='{"permissions":{"push":true},"archived":false,"allow_auto_merge":true,"allow_squash_merge":false,"default_branch":"main"}'
aam_both_off_json='{"permissions":{"push":true},"archived":false,"allow_auto_merge":false,"allow_squash_merge":false,"default_branch":"main"}'

# D18 Stage 3 (agent-ops#575): the consolidated autonomy-readiness verdict
# runs against this same $ma_config (agent-merges-routine) too, so any case
# below asserting doctor.sh exits 0 also needs a ruleset that satisfies that
# verdict's *other* preconditions — otherwise a repository this suite never
# gives any ruleset at all would report its own "no active default-branch
# ruleset requires approving reviews" as a missing precondition, which is not
# what these cases test.
aam_ready_rulesets_json='[{"id":9,"target":"branch","enforcement":"active"}]'
aam_ready_ruleset_detail_json='{"name":"ready","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"]}},"rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1,"require_code_owner_review":false,"dismiss_stale_reviews_on_push":true}}]}'

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_ok_json" STUB_MERGE_QUEUE_JSON='null' \
  STUB_RULESETS_JSON="$aam_ready_rulesets_json" STUB_RULESET_DETAIL_JSON="$aam_ready_ruleset_detail_json" \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "no merge queue but both merge settings enabled is ok" \
  "[ ok ] $slug's merge_autonomy is \"agent-merges-routine\" with no merge queue on main, but allow_auto_merge and allow_squash_merge are both enabled — no repository setting refuses landing_arm's no-queue fallback" \
  "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_auto_off_json" STUB_MERGE_QUEUE_JSON='null' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "no merge queue and allow_auto_merge disabled fails, naming it and both fixes" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" with no merge queue on main and allow_auto_merge disabled — landing_arm's no-queue fallback, gh pr merge --auto --squash, would be refused outright; enable allow_auto_merge on $slug or adopt a merge queue on main" \
  "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# The gap this pairing would otherwise leave open: `--auto --squash` needs
# `allow_squash_merge` just as much as `allow_auto_merge`, so a repository
# that merges by rebase or merge commit must not collect a green all-clear.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_squash_off_json" STUB_MERGE_QUEUE_JSON='null' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "allow_squash_merge disabled fails too, naming that one" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" with no merge queue on main and allow_squash_merge disabled — landing_arm's no-queue fallback, gh pr merge --auto --squash, would be refused outright; enable allow_squash_merge on $slug or adopt a merge queue on main" \
  "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"
assert_not_contains "  ... and never collects the pass line as well" \
  "no repository setting refuses" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_both_off_json" STUB_MERGE_QUEUE_JSON='null' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
assert_contains "both disabled names both in the one failure" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" with no merge queue on main and allow_auto_merge and allow_squash_merge disabled — landing_arm's no-queue fallback, gh pr merge --auto --squash, would be refused outright; enable allow_auto_merge and allow_squash_merge on $slug or adopt a merge queue on main" \
  "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_both_off_json" STUB_MERGE_QUEUE_JSON="$aam_queue_json" \
  STUB_RULESETS_JSON="$aam_ready_rulesets_json" STUB_RULESET_DETAIL_JSON="$aam_ready_ruleset_detail_json" \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "an active merge queue is ok regardless of either setting" \
  "[ ok ] $slug's merge_autonomy is \"agent-merges-routine\" and main carries an active merge queue — landing_arm enqueues regardless of allow_auto_merge and allow_squash_merge" \
  "$out"
assert_eq "  ... even with both off" "0" "$rc"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_both_off_json" STUB_MERGE_QUEUE_JSON='null' \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_not_contains "below the routine tier the pairing stays silent" \
  "merge-settings/merge-queue pairing" "$out"
assert_not_contains "  ... no positive line either" \
  "landing_arm enqueues" "$out"
assert_not_contains "  ... nor a failure" \
  "would be refused outright" "$out"
assert_contains "  ... and unrelated checks keep running for this repo" \
  "[ ok ] $slug is writable — the token can push claim branches" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_FAIL=1 \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
assert_contains "an unreachable repos/\$slug is a skip, never an ok or a fail" \
  "[skip] $slug's merge-settings/merge-queue pairing — repos/$slug is not reachable with this token" \
  "$out"
assert_not_contains "  ... never read as a pass" \
  "landing_arm enqueues" "$out"
assert_not_contains "  ... never read as a failure either" \
  "would be refused outright" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_ok_json" STUB_MERGE_QUEUE_FAIL=1 \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
# Alone among this loop's three bail-out paths, an unreadable merge-queue
# state fails rather than skips: `merge_queue_for_branch` is the identical
# call `landing_arm` makes as its gate 7, so a read that cannot be answered
# here is the landing path demonstrably down, not a visibility gap — and by
# this point the `repos/$slug` read above has already proved the token can
# see the repository. Both were skips until 2026-08-29, and since
# `write_unattended_status` records skips as a bare count with no messages,
# the hourly pass wrote `verdict: "ok"` through six days of the fleet
# refusing every landing (TD-PPagop-26082930).
assert_contains "an unreadable merge-queue state fails, naming landing as down" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" but main's merge-queue state could not be read" \
  "$out"
assert_contains "  ... and points at both candidate causes" \
  "check the GraphQL query in lib/merge-queue.sh against GitHub's current schema" \
  "$out"

# GitHub omits both keys from `repos/$slug` altogether unless the reading
# token has admin visibility of the repository's merge settings — verified
# live 2026-08-18: `gh api repos/cli/cli` from a token with no admin there
# returns neither key, while the same token reading `Poetic-Poems/agent-ops`
# (where it is an admin) returns `true` for both. An absent key is *unknown*,
# not `false`, and reading it as `false` would fail an installation for a
# setting it never got to see.
aam_absent_json='{"permissions":{"push":true},"archived":false,"default_branch":"main"}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_absent_json" STUB_MERGE_QUEUE_JSON='null' \
  STUB_RULESETS_JSON="$aam_ready_rulesets_json" STUB_RULESET_DETAIL_JSON="$aam_ready_ruleset_detail_json" \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "both absent is a skip naming both, never read as disabled" \
  "[skip] $slug's merge-settings/merge-queue pairing — main carries no merge queue and repos/$slug did not report allow_auto_merge and allow_squash_merge" \
  "$out"
assert_not_contains "  ... never read as a failure" \
  "would be refused outright" "$out"
assert_not_contains "  ... nor as a pass" \
  "no repository setting refuses" "$out"
assert_eq "  ... and doctor.sh does not exit non-zero for it" "0" "$rc"

# One absent sibling alone is still just a skip, and names only the key that
# was actually missing.
aam_squash_absent_json='{"permissions":{"push":true},"archived":false,"allow_auto_merge":true,"default_branch":"main"}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_squash_absent_json" STUB_MERGE_QUEUE_JSON='null' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
assert_contains "a readable allow_auto_merge with an unreadable sibling is a skip" \
  "[skip] $slug's merge-settings/merge-queue pairing — main carries no merge queue and repos/$slug did not report allow_squash_merge" \
  "$out"
assert_not_contains "  ... and does not claim the fallback is accepted" \
  "no repository setting refuses" "$out"

# Ordering: a setting read as a definite `false` decides the verdict before
# the absent case is considered, so an unreadable sibling can never mask a
# setting doctor did read as off.
aam_off_and_absent_json='{"permissions":{"push":true},"archived":false,"allow_auto_merge":false,"default_branch":"main"}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_off_and_absent_json" STUB_MERGE_QUEUE_JSON='null' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "a known-false setting outranks an unreadable sibling" \
  "[fail] $slug's merge_autonomy is \"agent-merges-routine\" with no merge queue on main and allow_auto_merge disabled — landing_arm's no-queue fallback, gh pr merge --auto --squash, would be refused outright; enable allow_auto_merge on $slug or adopt a merge queue on main" \
  "$out"
assert_eq "  ... and still exits 1 rather than skipping" "1" "$rc"
assert_not_contains "  ... never downgraded to the unreadable skip" \
  "did not report allow_squash_merge" "$out"

# An active queue makes both settings irrelevant, so absent ones are still a
# plain `ok` there rather than the skip above.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_absent_json" STUB_MERGE_QUEUE_JSON="$aam_queue_json" \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
assert_contains "absent merge settings with an active queue are still ok" \
  "[ ok ] $slug's merge_autonomy is \"agent-merges-routine\" and main carries an active merge queue — landing_arm enqueues regardless of allow_auto_merge and allow_squash_merge" \
  "$out"

# --- D18 Stage 3 (agent-ops#575): the one consolidated autonomy-readiness
#     verdict per repository, gathering every precondition above (merge path,
#     ruleset approval/code-owner/stale-dismissal/bypass-actor, App
#     installation permissions, approver_app_id/approver_model_default) into
#     the one question an operator actually has: is $slug's *configured*
#     merge_autonomy something its forge configuration can support right now.
# Every precondition satisfied — forge ruleset ready, merge settings both
# enabled, and the live App installation carrying exactly the three
# permissions this fleet needs — earns the one positive verdict line, never a
# `fail`, acceptance check 2's own contrapositive.
stub_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  STUB_REPO_JSON="$aam_ok_json" STUB_MERGE_QUEUE_JSON='null' \
  STUB_RULESETS_JSON="$aam_ready_rulesets_json" STUB_RULESET_DETAIL_JSON="$aam_ready_ruleset_detail_json" \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "every precondition satisfied earns one ok verdict" \
  "[ ok ] $slug's autonomy readiness: \"agent-merges-routine\" is fully supported by its forge configuration" "$out"
assert_eq "and doctor.sh does not exit non-zero for it" "0" "$rc"

# Nothing satisfied — no ruleset, no merge path, no App permissions readable
# — is a `fail`, never a `warn` (acceptance check 2), naming every missing
# precondition and its owner-act/configuration-error tag in the one line.
touch "$tmp/perm_curl_fail"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  STUB_REPO_JSON="$aam_both_off_json" STUB_MERGE_QUEUE_JSON='null' \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "nothing satisfied is a fail, never a warn, naming the repo and level" \
  "[fail] $slug is configured at \"agent-merges-routine\" but its forge configuration does not support it — missing:" "$out"
assert_contains "  ... naming the merge-path gap as an owner act" \
  "no merge queue and allow_auto_merge/allow_squash_merge are not both enabled (owner act)" "$out"
assert_contains "  ... naming the missing ruleset as an owner act" \
  "no active default-branch ruleset requires approving reviews (owner act)" "$out"
assert_not_contains "  ... and never reported as a warn instead" \
  "[warn] $slug is configured at \"agent-merges-routine\" but its forge configuration" "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"
rm -f "$tmp/perm_curl_fail"

# A missing configuration key (approver_model_default) is named too, tagged
# distinctly from the forge-side owner acts above.
ma_config_no_model="$tmp/ma-config-no-model.json"
jq 'del(.approver_model_default)' "$ma_config" > "$ma_config_no_model"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_ok_json" STUB_MERGE_QUEUE_JSON='null' \
  STUB_RULESETS_JSON="$aam_ready_rulesets_json" STUB_RULESET_DETAIL_JSON="$aam_ready_ruleset_detail_json" \
  bash "$DOCTOR" --config "$ma_config_no_model" 2>&1)"
assert_contains "a missing config key is named as a configuration error, not an owner act" \
  "approver_model_default is not set (configuration error)" "$out"

# A precondition this run could not check at all (the ruleset endpoint
# unreachable) is named as unconfirmed and never turns the verdict into a
# `fail` by itself — acceptance check 7's "degrade gracefully" applied to the
# one consolidated verdict, not just the individual checks that feed it.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_ok_json" STUB_MERGE_QUEUE_JSON='null' STUB_RULESETS_FAIL=1 \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "an unreachable ruleset endpoint is reported unconfirmed, not failed" \
  "$slug's autonomy readiness at \"agent-merges-routine\" could not be fully confirmed" "$out"
assert_not_contains "  ... never as a fail for something this run could not check" \
  "[fail] $slug is configured at \"agent-merges-routine\" but its forge configuration" "$out"
assert_eq "  ... and doctor.sh does not exit non-zero for it" "0" "$rc"

# The merge-path pass has three bail-and-continue paths of its own that leave
# no merge-path verdict behind at all (repos/<slug> unreachable, no
# default_branch reported, the merge-queue state unreadable — the live case
# on Poetic-Poems/agent-ops from 2026-08-23 until #953). The first two skip;
# the third fails, and still leaves this verdict unconfirmed rather than
# missing. The consolidated verdict must name
# those as could-not-be-read rather than as never-looked-at: at this rank the
# pass always runs, so an unset entry can only mean a failed read.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON="$aam_ok_json" STUB_MERGE_QUEUE_FAIL=1 \
  STUB_RULESETS_JSON="$aam_ready_rulesets_json" STUB_RULESET_DETAIL_JSON="$aam_ready_ruleset_detail_json" \
  bash "$DOCTOR" --config "$ma_config" 2>&1)"
rc=$?
assert_contains "an unreadable merge-queue state leaves the verdict unconfirmed, naming it as unread" \
  "$slug's autonomy readiness at \"agent-merges-routine\" could not be fully confirmed — unconfirmed: its merge-settings/merge-queue pairing could not be read" "$out"
assert_not_contains "  ... and the consolidated verdict itself is still not a fail" \
  "[fail] $slug is configured at \"agent-merges-routine\" but its forge configuration" "$out"
# Exit 1 here comes from the pairing check's own fail, not from this verdict:
# readiness stays *unconfirmed* (this run established nothing either way
# about the repository's settings), while the pairing check separately
# states the actionable fact that landing is down. Two different questions,
# two different verdicts, and only the second is a failure.
assert_eq "  ... though the pairing fail alone does make doctor.sh exit non-zero" "1" "$rc"

# Below agent-approves (human), the verdict is silent — there is nothing to
# verify at the level every repository starts at.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_not_contains "at human, the consolidated verdict prints nothing at all" \
  "autonomy readiness" "$out"

# At agent-approves (below the routine tier, over $ma_approves_config), the
# ruleset and merge-path facts play no part — landing_arm is unreachable at
# this level regardless of either — but the App installation's live
# permissions still do, since pull_requests:write is the whole of what
# agent-approves consists of: the App cannot post any review without it. A
# live installation narrowed off pull_requests:write must not earn the "is
# fully supported by its forge configuration" line.
stub_perm 200 '{"permissions":{"contents":"write","metadata":"read"}}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "agent-approves with a narrowed App installation fails, naming the gap as an owner act" \
  "[fail] $slug is configured at \"agent-approves\" but its forge configuration does not support it — missing: the Approver App installation's live permissions do not match exactly what this fleet needs (owner act)" "$out"
assert_not_contains "  ... and never the false all-clear that it is fully supported" \
  "[ ok ] $slug's autonomy readiness: \"agent-approves\" is fully supported by its forge configuration" "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"

# The exact three permissions live earns the positive verdict at agent-approves
# too, exactly as it does at agent-merges-routine above.
stub_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "agent-approves with the exact three permissions live earns the ok verdict" \
  "[ ok ] $slug's autonomy readiness: \"agent-approves\" is fully supported by its forge configuration" "$out"
assert_eq "  ... and doctor.sh does not exit non-zero for it" "0" "$rc"

# --- D18 Stage 3 (agent-ops#721): the installation's repository *selection*,
#     not just its permissions. Permissions say what the App may do; the
#     selection says where — and a repository left out of a `selected`
#     installation is one the App can neither review nor land in, however
#     right its permissions look.
stub_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
stub_repos 200 '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"acme-org/some-other-repo"}]}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "a repository outside the installation's selection fails, naming it an owner act" \
  "the Approver App installation does not cover $slug — add it to the installation's repository selection (owner act)" "$out"
assert_not_contains "  ... and never the false all-clear that it is fully supported" \
  "[ ok ] $slug's autonomy readiness: \"agent-approves\" is fully supported by its forge configuration" "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"

# An installation granted every repository in the account covers this one by
# construction — no listing to search.
stub_repos 200 '{"total_count":0,"repository_selection":"all","repositories":[]}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_contains "a whole-account installation covers every configured repository" \
  "[ ok ] $slug's autonomy readiness: \"agent-approves\" is fully supported by its forge configuration" "$out"

# A listing that could not be read whole — here a page shorter than its own
# total_count — is unconfirmed, never the "does not cover" that would be a
# fail and an owner act. A dropped page must not be able to mint one of those.
stub_repos 200 '{"total_count":9,"repository_selection":"selected","repositories":[{"full_name":"acme-org/other"}]}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "a truncated listing reports unconfirmed, never a missing repository" \
  "which repositories the Approver App installation covers could not be read" "$out"
assert_not_contains "  ... and never claims the App cannot see it" \
  "the Approver App installation does not cover" "$out"
assert_eq "  ... and doctor.sh does not fail for something it could not check" "0" "$rc"

# Restore the covering selection for every case below.
stub_repos 200 "$(printf '{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"%s"}]}' "$slug")"

# --- agent-ops#913: two repository owners, two Approver App installations --
# The scenario the issue's own acceptance criterion asks for directly: a
# fleet whose repos[] name two owners mints the right installation token for
# each, and scripts/doctor.sh reports each owner's own verdict — never one
# shared fleet-wide guess, and never silently reusing the other owner's
# read. The stub below dispatches the JWT-signed permissions read
# (`/app/installations/<id>`) on the id embedded in the URL, and the
# installation-token-signed repository-selection read
# (`/installation/repositories`, which carries no id in its own URL) on the
# id embedded in the bearer token this suite's own access_tokens stub mints
# (`ghs_stub_<id>`) — recovered from stdin, where the Authorization header
# travels (`--config -`).
two_owner_key="$tmp/two-owner-key.pem"
openssl genrsa -out "$two_owner_key" 2048 >/dev/null 2>&1
two_owner_cache="$tmp/two-owner-token-cache"
mkdir -p "$two_owner_cache"
two_owner_curl="$tmp/two-owner-curl"
cat > "$two_owner_curl" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
stdin_content="$(cat 2>/dev/null)"
url=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
case "$url" in
  */access_tokens)
    id="${url#*/app/installations/}"; id="${id%%/access_tokens}"
    printf '{"token":"ghs_stub_%s","expires_at":"2099-01-01T00:00:00Z"}\n201' "$id"
    exit 0 ;;
  */app/installations/*)
    id="${url##*/app/installations/}"
    perm_var="TWO_OWNER_PERM_JSON_${id}"
    perm_body="${!perm_var:-}"
    [[ -n "$perm_body" ]] || perm_body='{}'
    printf '%s\n200' "$perm_body"
    exit 0 ;;
  */installation/repositories*)
    token_id="$(printf '%s' "$stdin_content" | sed -n 's/.*Bearer ghs_stub_\([0-9]*\).*/\1/p')"
    repos_var="TWO_OWNER_REPOS_JSON_${token_id}"
    repos_body="${!repos_var:-}"
    [[ -n "$repos_body" ]] || repos_body='{}'
    printf '%s\n200' "$repos_body"
    exit 0 ;;
esac
exit 1
STUB
chmod +x "$two_owner_curl"

two_owner_config="$tmp/two-owner-config.json"
jq '.repos += [{slug: "other-org/other-repo", sources: ["security", "abandoned-drafts"]}]' \
  "$ma_approves_config" > "$two_owner_config"

# acme-org's installation (111111111) carries exactly the three permissions
# needed and covers its own repository; other-org's installation (222222222)
# is narrower on contents — a live gap this run must name against *that*
# owner alone, never against acme-org, and never as one shared verdict.
export TWO_OWNER_PERM_JSON_111111111='{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'
export TWO_OWNER_PERM_JSON_222222222='{"permissions":{"contents":"read","metadata":"read","pull_requests":"write"}}'
export TWO_OWNER_REPOS_JSON_111111111='{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"acme-org/target-repo"}]}'
export TWO_OWNER_REPOS_JSON_222222222='{"total_count":1,"repository_selection":"selected","repositories":[{"full_name":"other-org/other-repo"}]}'

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 \
  PULLWRIGHT_APPROVER_INSTALLATION_IDS='{"acme-org": 111111111, "other-org": 222222222}' \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$two_owner_key" APPROVER_TOKEN_CURL="$two_owner_curl" \
  APPROVER_TOKEN_CACHE_DIR="$two_owner_cache" \
  bash "$DOCTOR" --config "$two_owner_config" 2>&1)"
rc=$?
assert_contains "two owners: acme-org's own installation is reported ok, naming it" \
  "the Approver App installation carries exactly contents:write, metadata:read and pull_requests:write" "$out"
assert_contains "  ... naming acme-org and its own installation id" \
  "the installation for acme-org (id 111111111)" "$out"
assert_contains "  ... and other-org's narrower installation fails, naming the gap" \
  "the Approver App installation's live permissions do not match what this fleet needs: contents is read, needs write" "$out"
assert_contains "  ... naming other-org and its own installation id, not acme-org's" \
  "the installation for other-org (id 222222222)" "$out"
assert_contains "  ... acme-org's own autonomy readiness is unaffected by other-org's failure" \
  "acme-org/target-repo's autonomy readiness: \"agent-approves\" is fully supported" "$out"
assert_contains "  ... other-org's own consolidated verdict fails on exactly its own installation's permissions" \
  "other-org/other-repo is configured at \"agent-approves\" but its forge configuration does not support it" "$out"
assert_eq "  ... and doctor.sh exits 1 for other-org's own failure" "1" "$rc"

unset TWO_OWNER_PERM_JSON_111111111 TWO_OWNER_PERM_JSON_222222222 \
  TWO_OWNER_REPOS_JSON_111111111 TWO_OWNER_REPOS_JSON_222222222

# --- agent-ops#913: an owner named by neither the map nor the scalar default
#     is a doctor fail naming the owner and both variables, never a silent
#     skip — the same "unwritable/unreachable degrades to unconfirmed, a
#     genuine gap fails" posture the rest of this component already holds,
#     applied to the one new way a repository's Approver coverage can be
#     missing outright. No scalar PULLWRIGHT_APPROVER_INSTALLATION_ID is set
#     here at all — only the map, naming acme-org and not third-org — so
#     third-org's owner truly resolves nowhere, rather than falling through
#     to a default that happens to exist. --------------------------------
no_install_config="$tmp/no-install-config.json"
jq '.repos += [{slug: "third-org/third-repo", sources: ["security", "abandoned-drafts"]}]' \
  "$ma_approves_config" > "$no_install_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 \
  PULLWRIGHT_APPROVER_INSTALLATION_IDS='{"acme-org": 153689775}' \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$no_install_config" 2>&1)"
rc=$?
assert_contains "an owner the map names resolves normally — acme-org still passes" \
  "the installation for acme-org" "$out"
assert_contains "third-org is named by neither PULLWRIGHT_APPROVER_INSTALLATION_IDS nor the default: a fail naming both variables" \
  "no Approver App installation is configured for third-org — set PULLWRIGHT_APPROVER_INSTALLATION_IDS (a JSON map naming third-org) or PULLWRIGHT_APPROVER_INSTALLATION_ID as the fleet-wide default" "$out"
assert_contains "  ... and third-org's own consolidated verdict names the same gap" \
  "no Approver App installation is configured for third-org" "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"

# --- agent-ops#1060 (the owner's decision (a) on escalation #1064): the
#     per-owner installation loop runs from `agent-approves` upward, exactly
#     as the consolidated readiness verdict below it already does. A
#     repository at `merge_autonomy: human` never mints an Approver token —
#     `run_approver_stage` returns before any credential read — so demanding
#     an installation for it would fail a whole run over configuration that
#     is idle by choice, and would spend both live reads on an installation
#     nothing will ever use. The stub below logs every URL it is asked for,
#     which is how "no read was spent" is asserted rather than assumed. ----
rank_key="$tmp/rank-key.pem"
openssl genrsa -out "$rank_key" 2048 >/dev/null 2>&1
rank_cache="$tmp/rank-token-cache"
mkdir -p "$rank_cache"
rank_log="$tmp/rank-curl.log"
rank_curl="$tmp/rank-curl"
cat > "$rank_curl" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null 2>&1
url=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
printf '%s\n' "$url" >> "$RANK_CURL_LOG"
case "$url" in
  */access_tokens)
    id="${url#*/app/installations/}"; id="${id%%/access_tokens}"
    printf '{"token":"ghs_stub_%s","expires_at":"2099-01-01T00:00:00Z"}\n201' "$id"
    exit 0 ;;
  */app/installations/*)
    printf '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}\n200'
    exit 0 ;;
  */installation/repositories*)
    printf '{"total_count":0,"repository_selection":"all","repositories":[]}\n200'
    exit 0 ;;
esac
exit 1
STUB
chmod +x "$rank_curl"
# How many times the permissions read (`/app/installations/<id>`, which the
# `access_tokens` mint URL extends rather than matches) was asked for a given
# installation id.
rank_reads() { grep -c "app/installations/$1\$" "$rank_log" 2>/dev/null || true; }

# `idle-org` is named by the map and has one repository, at `human`;
# `unmapped-org` is at `human` and named by nothing at all. Neither may
# produce a fail, and neither may cost an installation read. `dup-org` is
# listed first at `human` and again at `agent-approves`: the order of the
# skip below is itself load-bearing — the loop de-duplicates by owner, so a
# rank-0 skip placed *after* the owner is marked seen would leave an owner
# whose first listed repository is at `human` and whose second is at
# `agent-approves` unresolved, and the readiness verdict would then fail that
# second repository for a variable that is set. All four owners are folded
# into the one config below and read in a single doctor.sh run — owner
# de-duplication is keyed on owner, not on position relative to other owners'
# entries, so interleaving idle-org/unmapped-org/dup-org's repositories among
# acme-org's changes nothing about what each one individually proves.
rank_config="$tmp/rank-config.json"
jq '.repos += [{slug: "idle-org/idle-repo", sources: ["security", "abandoned-drafts"], merge_autonomy: "human"},
               {slug: "unmapped-org/other-idle-repo", sources: ["security", "abandoned-drafts"], merge_autonomy: "human"},
               {slug: "dup-org/first-repo", sources: ["security", "abandoned-drafts"], merge_autonomy: "human"},
               {slug: "dup-org/second-repo", sources: ["security", "abandoned-drafts"]}]' \
  "$ma_approves_config" > "$rank_config"
: > "$rank_log"
rm -f "$rank_cache"/*
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 \
  PULLWRIGHT_APPROVER_INSTALLATION_IDS='{"acme-org": 111111111, "idle-org": 222222222, "dup-org": 333444555}' \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$rank_key" APPROVER_TOKEN_CURL="$rank_curl" \
  APPROVER_TOKEN_CACHE_DIR="$rank_cache" RANK_CURL_LOG="$rank_log" \
  bash "$DOCTOR" --config "$rank_config" 2>&1)"
rc=$?
assert_not_contains "a human-level repository whose owner is named by neither variable is no fail" \
  "no Approver App installation is configured for unmapped-org" "$out"
assert_not_contains "  ... and earns no consolidated readiness verdict either, as at every other check" \
  "unmapped-org/other-idle-repo's autonomy readiness" "$out"
assert_contains "  ... while the agent-approves repository beside it still resolves and reads normally" \
  "the installation for acme-org (id 111111111)" "$out"
assert_eq "  ... reading acme-org's own installation exactly once" "1" "$(rank_reads 111111111)"
assert_eq "  ... and spending no read at all on the installation only a human-level repository names" \
  "0" "$(rank_reads 222222222)"
assert_contains "an owner listed first at human and again at agent-approves still resolves" \
  "the installation for dup-org (id 333444555)" "$out"
assert_contains "  ... and its agent-approves repository is fully supported, not failed for an unset variable" \
  "dup-org/second-repo's autonomy readiness: \"agent-approves\" is fully supported" "$out"
assert_not_contains "  ... while its human-level repository still earns no verdict of its own" \
  "dup-org/first-repo's autonomy readiness" "$out"
assert_eq "  ... reading dup-org's installation exactly once for the two repositories" \
  "1" "$(rank_reads 333444555)"
assert_eq "  ... and doctor.sh does not exit non-zero over any repository in this fixture" "0" "$rc"

# --- agent-ops#575: a permissions payload this run could not *compare* is
#     unreadable, never an all-clear. `approver_token_installation_permissions`
#     rejects only an absent or empty `.permissions`, so a scalar `permissions`
#     reaches the gap computation and makes jq's `keys_unsorted` an error;
#     reading that error's empty output as "no gap" would print the exact
#     verdict this whole check exists to withhold. -------------------------
stub_perm 200 '{"permissions":"write"}'
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 PULLWRIGHT_APPROVER_INSTALLATION_ID=153689775 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$perm_key" APPROVER_TOKEN_CURL="$perm_curl" \
  APPROVER_TOKEN_CACHE_DIR="$perm_cache" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
rc=$?
assert_contains "an uncomparable permissions payload is reported as unreadable" \
  "its \`permissions\` came back in a shape this run could not compare against what the fleet needs" "$out"
assert_not_contains "  ... and never as the exact-three all-clear" \
  "the Approver App installation carries exactly contents:write, metadata:read and pull_requests:write" "$out"
assert_contains "  ... leaving readiness unconfirmed rather than fully supported" \
  "$slug's autonomy readiness at \"agent-approves\" could not be fully confirmed" "$out"
assert_eq "  ... and doctor.sh does not fail for something it could not check" "0" "$rc"

# Restore the comparable payload for every case below.
stub_perm 200 '{"permissions":{"contents":"write","metadata":"read","pull_requests":"write"}}'

# --- agent-ops#913: a single-owner fleet needs no new configuration and
#     sees no change in doctor output — the acceptance criterion the issue
#     states outright. Every assertion above this point in this file runs
#     with PULLWRIGHT_APPROVER_INSTALLATION_IDS unset (env -u'd by every
#     helper), and every one of them already passed unmodified — this is
#     simply the explicit statement of that fact. -------------------------
assert_eq "a single-owner fleet: PULLWRIGHT_APPROVER_INSTALLATION_IDS is unset throughout every check above" \
  "" "${PULLWRIGHT_APPROVER_INSTALLATION_IDS:-}"

# --- D18 WI-7 (requirement 8d): merge_autonomy_routine_sources naming a
#     source this repository's own sources list never gathers, plus
#     agent-ops#519's banded-token warning and agent-ops#558's bare-"issues"
#     normalisation -----------------------------------------------------
# All six scenarios below are pure config-vs-sources computations — nothing
# here reads gh, claude or any other live state — so they do not need one
# subprocess apiece: a single config naming six differently-configured
# repositories produces every one of these verdicts in the one doctor.sh run,
# each keyed to its own slug so rs_line() below can isolate it from the
# other five the same way a single-repo $out used to isolate it for free.
# $base_config's own repo (unmodified, at $slug) lists only ["security",
# "abandoned-drafts"], and neither is in the shipped default
# ["tech-debt"], so it alone already exercises the
# warning with no override needed.
rs_ok_slug="acme-org/rs-ok-repo"
rs_override_slug="acme-org/rs-override-repo"
rs_banded_slug="acme-org/rs-banded-repo"
rs_plain_slug="acme-org/rs-plain-repo"
rs_noissues_slug="acme-org/rs-noissues-repo"
rs_config="$tmp/rs-config.json"
jq --arg slug "$slug" --arg ok_slug "$rs_ok_slug" --arg override_slug "$rs_override_slug" \
   --arg banded_slug "$rs_banded_slug" --arg plain_slug "$rs_plain_slug" \
   --arg noissues_slug "$rs_noissues_slug" '
  .repos = [
    {slug: $slug, sources: ["security", "abandoned-drafts"]},
    {slug: $ok_slug, sources: ["security", "abandoned-drafts", "tech-debt"]},
    {slug: $override_slug, sources: ["security", "abandoned-drafts", "code-quality"],
     merge_autonomy_routine_sources: ["code-quality", "tech-debt"]},
    {slug: $banded_slug, sources: ["security", "abandoned-drafts", "issues:low", "tech-debt"],
     merge_autonomy_routine_sources: ["issues:low", "tech-debt"]},
    {slug: $plain_slug, sources: ["security", "abandoned-drafts", "issues:low", "tech-debt"],
     merge_autonomy_routine_sources: ["issues", "tech-debt"]},
    {slug: $noissues_slug, sources: ["security", "tech-debt"],
     merge_autonomy_routine_sources: ["issues", "tech-debt"]}
  ]' "$base_config" > "$rs_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$rs_config" 2>&1)"
# Every line this check ever prints for SLUG opens "SLUG's
# merge_autonomy_routine_sources" (doctor.sh's own rs_slug ok/warn/banded
# lines), so grepping that prefix isolates exactly — and only — this
# repository's own verdict(s) out of the combined six-repository output.
rs_line() { grep -F "$1's merge_autonomy_routine_sources" <<<"$out"; }

rs_default_line="$(rs_line "$slug")"
assert_contains "the shipped default merge_autonomy_routine_sources warns when this repo gathers neither" \
  "[warn] $slug's merge_autonomy_routine_sources names [tech-debt], which its own sources list never gathers" \
  "$rs_default_line"

rs_ok_line="$(rs_line "$rs_ok_slug")"
assert_not_contains "a repo whose sources cover the default routine list gets no warning" \
  "merge_autonomy_routine_sources names" "$rs_ok_line"
assert_contains "  ... and a positive ok instead" \
  "[ ok ] $rs_ok_slug's merge_autonomy_routine_sources are all sources it actually gathers" "$rs_ok_line"
assert_not_contains "an unbanded routine list never triggers the banded-token warning" \
  "banded issues:<band> token" "$rs_ok_line"

rs_override_line="$(rs_line "$rs_override_slug")"
assert_contains "a repo-level override is checked against that repo's own sources, naming only the missing entry" \
  "[warn] $rs_override_slug's merge_autonomy_routine_sources names [tech-debt], which its own sources list never gathers" \
  "$rs_override_line"
assert_not_contains "  ... code-quality is not named — the repo does gather it" \
  "names [tech-debt,code-quality]" "$rs_override_line"

# --- agent-ops#519: a banded issues:<band> token validates clean against the
#     "does the repo gather this" check above — it is typically present in
#     the repo's own sources list too — but can never match a work order:
#     every issues:<band> candidate's own source collapses to the plain word
#     "issues" before landing_eligible's comparison ever runs (lib/landing.sh's
#     own header). --------------------------------------------------------
rs_banded_line="$(rs_line "$rs_banded_slug")"
assert_contains "a banded issues:<band> token warns even though the repo's own sources list gathers it" \
  "[warn] $rs_banded_slug's merge_autonomy_routine_sources names [issues:low], a banded issues:<band> token — every issues:<band> work order's own source collapses to the plain word \"issues\" before landing_eligible's comparison ever runs (lib/landing.sh's own header), so this entry can never match a work order; list \"issues\" itself if this repository should land issues work routinely (D18 WI-7)" \
  "$rs_banded_line"
assert_not_contains "  ... the 'never gathers' warning does not also fire — the repo does gather issues:low" \
  "which its own sources list never gathers" "$rs_banded_line"

# --- agent-ops#558: the remedy #519's warning names — a bare `issues` in the
#     routine list — is now a writable token (the key takes landingSourceToken,
#     not sourceToken), and must not then be reported as ungathered by the
#     set-difference check above: `sources` spells the same source banded, so
#     the routine side is normalised before the difference is taken. Without
#     that, following doctor's own advice would trade one warning for another
#     and there would still be no clean way to land issues work. ------------
rs_plain_line="$(rs_line "$rs_plain_slug")"
assert_contains "a bare 'issues' routine entry is gathered, because the repo's sources carry issues:low" \
  "[ ok ] $rs_plain_slug's merge_autonomy_routine_sources are all sources it actually gathers" "$rs_plain_line"
assert_not_contains "  ... so the 'never gathers' warning does not fire on the normalised token" \
  "which its own sources list never gathers" "$rs_plain_line"
assert_not_contains "  ... and the banded-token warning does not fire either — nothing here is banded" \
  "banded issues:<band> token" "$rs_plain_line"

# A bare `issues` in a repository that gathers no issues at all is still a
# real fault, and the normalisation must not swallow it.
rs_noissues_line="$(rs_line "$rs_noissues_slug")"
assert_contains "a bare 'issues' entry still warns where the repository gathers no issues source at all" \
  "[warn] $rs_noissues_slug's merge_autonomy_routine_sources names [issues], which its own sources list never gathers" \
  "$rs_noissues_line"

# --- D18 WI-12 (Stage 4, agent-ops#415): landing_cool_off_hours reported
#     per configured source, and a warn when a repository trusted at
#     agent-merges-all resolves it to 0 — the cool-off control disabled
#     entirely, which §7 risk 1 accepts the residual risk of only with both
#     compensating controls in force. ---------------------------------------
# landing_cool_off_hours's fleet-wide figure is a single top-level value, so
# the "24h default" and "0h" scenarios still each need their own doctor.sh
# run; but each run's *other* scenario — a repo-level override, or a
# repository trusted below agent-merges-all — rides along as a second,
# distinctly-slugged repository in the same config and run instead of
# spending a subprocess of its own, isolated by slug-prefixed substrings the
# same way rs_line() isolated the block above.
lc_config="$tmp/lc-config.json"
lc_override_slug="acme-org/lc-override-repo"
jq --arg slug "$slug" --arg override_slug "$lc_override_slug" \
  '.merge_autonomy = "agent-merges-all" | .approver_app_id = "123456" | .approver_model_default = "claude-sonnet-5"
   | .repos = [{slug: $slug, sources: ["security", "abandoned-drafts"]},
               {slug: $override_slug, sources: ["security", "abandoned-drafts"], landing_cool_off_hours: 0}]' \
  "$base_config" > "$lc_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$lc_config" 2>&1)"
assert_contains "the shipped default landing_cool_off_hours is reported ok" \
  "[ ok ] landing_cool_off_hours is 24h" "$out"
assert_not_contains "  ... and agent-merges-all with the default cool-off in force draws no warning for the unmodified repo" \
  "$slug's merge_autonomy is \"agent-merges-all\" with landing_cool_off_hours 0" "$out"
assert_contains "a repo-level override is reported under its own label" \
  "[ ok ] $lc_override_slug's landing_cool_off_hours override is 0h (no wait)" "$out"
assert_contains "  ... and still warns, resolved through the repo's own override" \
  "[warn] $lc_override_slug's merge_autonomy is \"agent-merges-all\" with landing_cool_off_hours 0" "$out"

lc_zero_config="$tmp/lc-zero-config.json"
lc_routine_slug="acme-org/lc-routine-repo"
jq --arg routine_slug "$lc_routine_slug" \
  '.landing_cool_off_hours = 0
   | .repos += [{slug: $routine_slug, sources: ["security", "abandoned-drafts"], merge_autonomy: "agent-merges-routine"}]' \
  "$lc_config" > "$lc_zero_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$lc_zero_config" 2>&1)"
assert_contains "landing_cool_off_hours 0 is reported ok, as a value (the sanity check is separate)" \
  "[ ok ] landing_cool_off_hours is 0h (no wait)" "$out"
assert_contains "  ... but agent-merges-all with it at 0 draws a warning naming both facts" \
  "[warn] $slug's merge_autonomy is \"agent-merges-all\" with landing_cool_off_hours 0 — a protected-path pull request lands the moment its critical-tier Approver review stands, with no fleet-day observation window (D18 WI-12)" \
  "$out"
assert_not_contains "below agent-merges-all, landing_cool_off_hours 0 draws no warning — the control does not bind there" \
  "$lc_routine_slug's merge_autonomy is \"agent-merges-routine\" with landing_cool_off_hours 0" "$out"

# --- D18 Stage 3 (agent-ops#724, TD-PPagop-26082403): merge_autonomy_protected_paths
#     resolved to an empty list disables gate 4 (the protected-path refusal)
#     entirely for a repository trusted at agent-merges-routine or above —
#     the same shape of configured-off compensating control as
#     landing_cool_off_hours 0 above, and worth the same warning. -----------
# The same two-runs-not-four shape as landing_cool_off_hours above:
# merge_autonomy_protected_paths's default-vs-empty split is a single
# top-level value, so each of those two still needs its own run, but the
# repo-level-override and below-the-tier scenarios ride along as a second
# repository rather than a subprocess apiece.
pp_override_slug="acme-org/pp-override-repo"
pp_config="$tmp/pp-config.json"
jq --arg slug "$slug" --arg override_slug "$pp_override_slug" \
  '.merge_autonomy = "agent-merges-routine" | .approver_app_id = "123456" | .approver_model_default = "claude-sonnet-5"
   | .repos = [{slug: $slug, sources: ["security", "abandoned-drafts"]},
               {slug: $override_slug, sources: ["security", "abandoned-drafts"], merge_autonomy_protected_paths: []}]' \
  "$base_config" > "$pp_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$pp_config" 2>&1)"
assert_not_contains "the shipped nine-path default draws no warning at agent-merges-routine" \
  "$slug's merge_autonomy is \"agent-merges-routine\" with merge_autonomy_protected_paths empty" "$out"
assert_contains "a repos[]-level override to [] warns for that repository, resolved through its own override" \
  "[warn] $pp_override_slug's merge_autonomy is \"agent-merges-routine\" with merge_autonomy_protected_paths empty ([])" \
  "$out"

pp_below_slug="acme-org/pp-below-repo"
pp_empty_config="$tmp/pp-empty-config.json"
jq --arg below_slug "$pp_below_slug" \
  '.merge_autonomy_protected_paths = []
   | .repos += [{slug: $below_slug, sources: ["security", "abandoned-drafts"], merge_autonomy: "agent-approves"}]' \
  "$pp_config" > "$pp_empty_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$pp_empty_config" 2>&1)"
assert_contains "a top-level merge_autonomy_protected_paths: [] at agent-merges-routine draws the warning" \
  "[warn] $slug's merge_autonomy is \"agent-merges-routine\" with merge_autonomy_protected_paths empty ([]) — no path can refuse a routine landing there (D18 Stage 3)" \
  "$out"
assert_not_contains "below agent-merges-routine, merge_autonomy_protected_paths: [] draws no warning — the control does not bind there" \
  "$pp_below_slug's merge_autonomy is \"agent-approves\" with merge_autonomy_protected_paths empty" "$out"

# --- The kill switch's own live state (requirement 2.3b), reported once per
#     run alongside state_repo's own access check ---------------------------
run_doctor
assert_contains "with no state_repo configured, the kill switch is reported not-set" \
  "[ ok ] the merge-autonomy kill switch is not set" "$out"

# With a state_repo configured the report has three ways to go
# (TD-PPagop-26081602), and doctor.sh's own branching — not
# merge_autonomy_kill_state's, which test/merge-autonomy.test.sh covers — is
# what decides among them: a probed clear reads not-set; a record served
# live reads SET whether or not it carries a `kind` (a flag file an operator
# set by hand carries none and is a real kill, not the synthesis); an
# unreadable flag with no cached copy reads "could not be confirmed clear",
# keyed on the fail-closed synthesis naming itself `kind: "fail-closed"`.
kill_config="$tmp/kill-config.json"
mkdir -p "$tmp/kill-state-dir"
jq --arg slug "$slug" --arg sd "$tmp/kill-state-dir" \
  '.repos = [] | .review.repos = [] | .state_repo = $slug | .state_dir = $sd' \
  "$base_config" > "$kill_config"
run_kill_doctor() {
  # Each case owns its cache: a live fetch in one would otherwise hand the
  # next a cached copy and change which branch it exercises.
  rm -rf "$tmp/kill-state-dir/fleet-cache"
  out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
    STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
    "$@" bash "$DOCTOR" --config "$kill_config" 2>&1)"
  rc=$?
}

run_kill_doctor
assert_contains "a flag-file 404 whose repo probe succeeds is reported not-set" \
  "[ ok ] the merge-autonomy kill switch is not set" "$out"

run_kill_doctor STUB_FLEET_FLAG_JSON='{"disabled_at":"2026-08-16T00:00:00Z","expires_at":null,"by":"an operator","reason":"drill","kind":"manual"}'
assert_contains "a real kill is reported SET, naming the command that clears it" \
  "[warn] the merge-autonomy kill switch is SET" "$out"

run_kill_doctor STUB_FLEET_FLAG_JSON='{"reason":"stop everything now","by":"an operator in a hurry","expires_at":null}'
assert_contains "a hand-set record with no kind at all is still reported SET" \
  "[warn] the merge-autonomy kill switch is SET" "$out"
assert_not_contains "and never as the fail-closed synthesis" \
  "could not be confirmed clear" "$out"

run_kill_doctor STUB_FLEET_FLAG_FAIL=1
assert_contains "an unreadable flag with no cache is reported unconfirmed, with the synthesis's own reason" \
  "[warn] the merge-autonomy kill switch could not be confirmed clear — state repo unreachable and no cached copy" "$out"
assert_not_contains "and not as a kill somebody set" \
  "the merge-autonomy kill switch is SET" "$out"

# --- The Approver identity's two sources of truth are reconciled ------------
# The token wrapper (component 14b) reads PULLWRIGHT_APPROVER_APP_ID from
# the environment; approver_app_id is the config declaration doctor already
# validates. Nothing else compares them, so doctor must: a set pair that
# differs means the node would mint as an App the configuration never named,
# with every consumer of the mismatch silent.
run_doctor PULLWRIGHT_APPROVER_APP_ID=999999
assert_contains "an env App id with no configured approver_app_id is a warn — wired but undeclared" \
  "[warn] PULLWRIGHT_APPROVER_APP_ID is set but approver_app_id is empty" "$out"
assert_eq "and doctor.sh still exits 0" "0" "$rc"

approver_env_config="$tmp/approver-env-config.json"
jq '.approver_app_id = "123456"' "$base_config" > "$approver_env_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" PULLWRIGHT_APPROVER_APP_ID=999999 \
  bash "$DOCTOR" --config "$approver_env_config" 2>&1)"
rc=$?
assert_contains "an env App id differing from the configured one fails, naming both ids" \
  '[fail] PULLWRIGHT_APPROVER_APP_ID is "999999" but approver_app_id is "123456"' "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" PULLWRIGHT_APPROVER_APP_ID=123456 \
  bash "$DOCTOR" --config "$approver_env_config" 2>&1)"
assert_contains "matching env and config App ids earn a positive ok" \
  "[ ok ] PULLWRIGHT_APPROVER_APP_ID matches approver_app_id" "$out"

run_doctor
assert_not_contains "with no env App id and none configured, doctor says nothing about the pair" \
  "PULLWRIGHT_APPROVER_APP_ID" "$out"

# --- The notify webhook's own non-public, per-node source (issue #991,
#     TD-PPagop-26082516) --------------------------------------------------
# Unlike the Approver App id above, a set NOTIFY_WEBHOOK_URL differing from
# config.json's own notify_webhook_url is not a fault — that is the point of
# the environment source — so the check here is a `warn` about the tracked
# file still carrying a value, never a `fail` about divergence. A malformed
# value is the one thing that does fail, mirroring config.schema.json's own
# pattern on the config.json keys, which this environment source has none of.
run_doctor NOTIFY_WEBHOOK_URL='not-a-url'
assert_contains "a non-https:// NOTIFY_WEBHOOK_URL fails" \
  "[fail] NOTIFY_WEBHOOK_URL is set but is not an https:// URL" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

run_doctor NOTIFY_WEBHOOK_URL='http://insecure.example.test/hook'
assert_contains "a plain http:// NOTIFY_WEBHOOK_URL fails too" \
  "[fail] NOTIFY_WEBHOOK_URL is set but is not an https:// URL" "$out"

notify_env_config="$tmp/notify-env-config.json"
jq '.notify_webhook_url = "https://notify.example.test/hook"' "$base_config" > "$notify_env_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY PATH="$stub_bin:$PATH" NOTIFY_WEBHOOK_URL='https://env.example.test/hook' \
  bash "$DOCTOR" --config "$notify_env_config" 2>&1)"
rc=$?
assert_contains "NOTIFY_WEBHOOK_URL winning over a still-set notify_webhook_url warns about the tracked copy" \
  "[warn] NOTIFY_WEBHOOK_URL is set and wins, but notify_webhook_url is also set in config.json" "$out"
assert_eq "and this pairing alone does not fail the run" "0" "$rc"

# The deprecated alias is exactly as public as its replacement, so it earns
# the same warning: a node whose config.json carries only
# escalation_webhook_url still has a live URL committed to this repository,
# and must not be told its tracked keys "stay empty, as intended".
notify_env_alias_config="$tmp/notify-env-alias-config.json"
jq '.escalation_webhook_url = "https://escalation.example.test/hook"' "$base_config" > "$notify_env_alias_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY PATH="$stub_bin:$PATH" NOTIFY_WEBHOOK_URL='https://env.example.test/hook' \
  bash "$DOCTOR" --config "$notify_env_alias_config" 2>&1)"
rc=$?
assert_contains "NOTIFY_WEBHOOK_URL winning over a still-set escalation_webhook_url warns about the tracked copy too" \
  "[warn] NOTIFY_WEBHOOK_URL is set and wins, but escalation_webhook_url is also set in config.json" "$out"
assert_not_contains "and does not claim the tracked keys stay empty" \
  "[ ok ] NOTIFY_WEBHOOK_URL is set in the environment" "$out"
assert_eq "and this pairing alone does not fail the run either" "0" "$rc"

run_doctor NOTIFY_WEBHOOK_URL='https://env.example.test/hook'
assert_contains "NOTIFY_WEBHOOK_URL set alone (config.json empty) earns a positive ok" \
  "[ ok ] NOTIFY_WEBHOOK_URL is set in the environment" "$out"

run_doctor
assert_not_contains "with neither source set, doctor says nothing about NOTIFY_WEBHOOK_URL" \
  "NOTIFY_WEBHOOK_URL" "$out"

# STATE_SYNC_STREAMS_RETAINED (agent-ops#1826): reported whenever set, since
# config.json is baked into the image and a fleet-wide change to the key
# misses every node whose .env overrides it; a value scripts/state-sync.sh
# would ignore, or one set where no push runs, is a warn. The base fixture
# has state_repo unset, so the ok case sets one.
streams_repo_config="$tmp/streams-repo-config.json"
jq '.state_repo = "acme-org/agent-ops-state"' "$base_config" > "$streams_repo_config"
run_doctor STATE_SYNC_STREAMS_RETAINED=20 -- --config "$streams_repo_config"
assert_contains "a positive STATE_SYNC_STREAMS_RETAINED with state_repo set is reported as the override it is" \
  "[ ok ] STATE_SYNC_STREAMS_RETAINED=20 overrides config.json's state_local_streams_retained (" "$out"
run_doctor STATE_SYNC_STREAMS_RETAINED=auto -- --config "$streams_repo_config"
assert_contains "a value state-sync.sh would ignore is a warn naming the fall-back" \
  "[warn] STATE_SYNC_STREAMS_RETAINED='auto' is not a positive integer — scripts/state-sync.sh ignores it" "$out"
run_doctor STATE_SYNC_STREAMS_RETAINED=08 -- --config "$streams_repo_config"
assert_contains "…and so is a leading zero" \
  "[warn] STATE_SYNC_STREAMS_RETAINED='08' is not a positive integer" "$out"
run_doctor STATE_SYNC_STREAMS_RETAINED=20
assert_contains "a valid value where state_repo is unset warns that no push will ever apply it" \
  "[warn] STATE_SYNC_STREAMS_RETAINED=20 is set but state_repo is unset" "$out"
run_doctor
assert_not_contains "unset, doctor says nothing about STATE_SYNC_STREAMS_RETAINED" \
  "STATE_SYNC_STREAMS_RETAINED" "$out"

# agent-ops#592 (D7): repository_review is the current spelling of the review
# pipeline's config block; project_review is still accepted as a deprecated
# alias, on the same "warn while only the old name is set" shape
# escalation_webhook_url already uses above — but unlike that alias, both
# spellings set together is a schema *failure*, not a silent precedence, so
# there is no third warning to test here: the schema check above already
# reports it.
project_review_alias_config="$tmp/project-review-alias-config.json"
jq '.project_review = .repository_review | del(.repository_review)' "$base_config" > "$project_review_alias_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u NOTIFY_WEBHOOK_URL PATH="$stub_bin:$PATH" \
  bash "$DOCTOR" --config "$project_review_alias_config" 2>&1)"
rc=$?
assert_contains "project_review set alone warns, naming repository_review as the replacement" \
  "[warn] project_review is set — it is accepted as a deprecated alias for repository_review" "$out"
assert_eq "and this alone does not fail the run" "0" "$rc"
# The "Models" section reads its keys against the raw config file, not the
# config_defaults merge, so it has to look the review block up under either
# spelling: an installation still on the deprecated one must not quietly lose
# the model-id check on its review model. The reported key name follows the
# spelling actually in use, so the line names a key the operator can find.
assert_contains "the review model is still resolved under the deprecated spelling" \
  "[ ok ] project_review.defaults.model → claude-sonnet-5" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u NOTIFY_WEBHOOK_URL PATH="$stub_bin:$PATH" \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
rc=$?
assert_contains "repository_review set alone (the shipped spelling) earns a positive ok, no alias warning" \
  "[ ok ] repository_review is set (no deprecated project_review alias in use)" "$out"
assert_contains "and the review model resolves under the current spelling's own key name" \
  "[ ok ] repository_review.defaults.model → claude-sonnet-5" "$out"

both_review_spellings_config="$tmp/both-review-spellings-config.json"
jq '.project_review = .repository_review' "$base_config" > "$both_review_spellings_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u NOTIFY_WEBHOOK_URL PATH="$stub_bin:$PATH" \
  bash "$DOCTOR" --config "$both_review_spellings_config" 2>&1)"
rc=$?
assert_contains "both spellings set fails the schema check, naming both" \
  "[fail] config: both project_review and repository_review are set" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# A level above human whose environment carries no runtime credential is a
# warn, not a fail: the wrapper fails closed (exit 2, gate unreadable) and
# the Approver stage simply skips this pull request's App review rather than
# blocking it — but the operator who raised the level is waiting on
# approvals that never come.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_contains "a level above human with no runtime credential in this environment warns" \
  "[warn] merge_autonomy is above human but the Approver's runtime credential is not present in this environment" "$out"

approver_key="$tmp/approver-key.pem"
printf 'not-really-a-key\n' > "$approver_key"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_APPROVER_APP_ID=123456 \
  PULLWRIGHT_APPROVER_INSTALLATION_ID=42 \
  PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH="$approver_key" \
  bash "$DOCTOR" --config "$ma_approves_config" 2>&1)"
assert_contains "a level above human with the full credential present earns the ok" \
  "[ ok ] the Approver's runtime credential is present and its key is readable" "$out"

run_doctor
assert_not_contains "at human, doctor stays silent about the runtime credential" \
  "Approver's runtime credential" "$out"

# --- The forge authoring App's own presence and mint path (D25,
#     agent-ops#607) -------------------------------------------------------
run_doctor
assert_contains "nothing configured is reported ok — GH_TOKEN is the degrade path, never a warn" \
  "[ ok ] no forge authoring App configured — this node authors via GH_TOKEN" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_contains "a partial set (App id alone) is a warn, not a fail — likely a mistake, not a bricked node" \
  "[warn] only some of PULLWRIGHT_AUTHOR_APP_ID, an installation id (PULLWRIGHT_AUTHOR_INSTALLATION_ID, or PULLWRIGHT_AUTHOR_INSTALLATION_IDS naming at least one owner) and PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH are set" "$out"

author_key="$tmp/author-perm-key.pem"
openssl genrsa -out "$author_key" 2048 >/dev/null 2>&1
author_curl="$tmp/author-curl"
author_cache="$tmp/author-token-cache"
mkdir -p "$author_cache"
cat > "$author_curl" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
cat >/dev/null 2>&1
url=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
case "$url" in
  */access_tokens)
    [[ -f "$d/author_mint_fail" ]] && exit 1
    status="$(cat "$d/author_mint_status" 2>/dev/null || echo 201)"
    body="$(cat "$d/author_mint_body" 2>/dev/null || echo '{"token":"ghs_doctor_author_stub","expires_at":"2099-01-01T00:00:00Z"}')"
    printf '%s\n%s' "$body" "$status"
    exit 0 ;;
  */app)
    printf '{"slug":"pullwright-author","id":7710033}\n200'
    exit 0 ;;
esac
printf '{}\n404'
STUB
chmod +x "$author_curl"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 PULLWRIGHT_AUTHOR_INSTALLATION_ID=882110044 \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" AUTHOR_TOKEN_CURL="$author_curl" \
  AUTHOR_TOKEN_CACHE_DIR="$author_cache" \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_contains "a full, readable credential earns the presence ok" \
  "[ ok ] the forge authoring App's runtime credential is present and its key is readable" "$out"
assert_contains "and a successful mint names the identity this node now authors as, per owner" \
  "[ ok ] the forge authoring App installation token minted successfully for acme-org (id 882110044) — this node authors as pullwright-author[bot]" "$out"
assert_contains "  ... including crash_loop_repo's own owner, which no repos[] entry names" \
  "minted successfully for Pullwright (id 882110044) — this node authors as pullwright-author[bot]" "$out"
assert_contains "  ... and the scalar default is reported as covering both owners" \
  "[ ok ] every repository owner this node authors into (acme-org Pullwright) resolves to a forge authoring App installation" "$out"

rm -f "$author_cache"/*
printf '401' > "$tmp/author_mint_status"
printf '{"message":"Bad credentials"}' > "$tmp/author_mint_body"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 PULLWRIGHT_AUTHOR_INSTALLATION_ID=882110044 \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" AUTHOR_TOKEN_CURL="$author_curl" \
  AUTHOR_TOKEN_CACHE_DIR="$author_cache" \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
rc=$?
assert_contains "present but unmintable is a loud fail, never a silent degrade" \
  "[fail] the forge authoring App's credential is present but a token could not be minted" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"
rm -f "$tmp/author_mint_status" "$tmp/author_mint_body"

author_unreadable_key="$tmp/author-unreadable-key.pem"
printf 'not-really-a-key\n' > "$author_unreadable_key"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 PULLWRIGHT_AUTHOR_INSTALLATION_ID=882110044 \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$tmp/no-such-author-key.pem" \
  bash "$DOCTOR" --config "$base_config" 2>&1)"
assert_contains "an unreadable (missing) key file is the same partial-set warn" \
  "[warn] only some of PULLWRIGHT_AUTHOR_APP_ID, an installation id (PULLWRIGHT_AUTHOR_INSTALLATION_ID, or PULLWRIGHT_AUTHOR_INSTALLATION_IDS naming at least one owner) and PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH are set" "$out"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 PULLWRIGHT_AUTHOR_INSTALLATION_ID=882110044 \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" AUTHOR_TOKEN_CURL="$author_curl" \
  AUTHOR_TOKEN_CACHE_DIR="$author_cache" \
  bash "$DOCTOR" --config "$base_config" --offline 2>&1)"
assert_not_contains "--offline never attempts the mint, even with a full credential present" \
  "forge authoring App installation token" "$out"

# --- One App, several installations: every owner this node authors into must
#     resolve to one (the shape agent-ops#913 gave the Approver). The fleet
#     this exists for spans two organisations — `repos[]` naming the newest
#     member on one and `state_repo`/`crash_loop_repo` on the other — so the
#     owner set here is deliberately wider than `repos[]`: an unresolved
#     `state_repo` owner is `scripts/state-sync.sh` pushing nothing, which no
#     `repos[]`-only check would ever have caught. -----------------------
author_map_curl="$tmp/author-map-curl"
cat > "$author_map_curl" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null 2>&1
url=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
case "$url" in
  */access_tokens)
    id="${url#*/app/installations/}"; id="${id%%/access_tokens}"
    printf '{"token":"ghs_author_%s","expires_at":"2099-01-01T00:00:00Z"}\n201' "$id"
    exit 0 ;;
  */app)
    printf '{"slug":"pullwright-author","id":7710033}\n200'
    exit 0 ;;
esac
printf '{}\n404'
STUB
chmod +x "$author_map_curl"
author_map_cache="$tmp/author-map-cache"
mkdir -p "$author_map_cache"

# Two owners across repos[] and state_repo, one installation each. Both are
# reported, each against its own installation id — never one fleet-wide
# guess, and never the other owner's.
author_two_owner_config="$tmp/author-two-owner-config.json"
jq '.state_repo = "other-org/agent-ops-state" | .crash_loop_repo = "acme-org/target-repo"' \
  "$base_config" > "$author_two_owner_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 \
  PULLWRIGHT_AUTHOR_INSTALLATION_IDS='{"acme-org": 111111111, "other-org": 222222222}' \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" AUTHOR_TOKEN_CURL="$author_map_curl" \
  AUTHOR_TOKEN_CACHE_DIR="$author_map_cache" \
  bash "$DOCTOR" --config "$author_two_owner_config" 2>&1)"
assert_contains "a map-only credential is still present — no scalar default is needed" \
  "[ ok ] the forge authoring App's runtime credential is present and its key is readable" "$out"
assert_contains "two owners: both resolve, and the ok line names them" \
  "[ ok ] every repository owner this node authors into (acme-org other-org) resolves to a forge authoring App installation" "$out"
assert_contains "  ... repos[]'s own owner mints against its own installation" \
  "minted successfully for acme-org (id 111111111)" "$out"
assert_contains "  ... and state_repo's owner against the other one, never acme-org's" \
  "minted successfully for other-org (id 222222222)" "$out"

# An owner named by neither the map nor the scalar default: a fail naming the
# owner and both variables, never a silent skip — this is exactly what
# provisioning the App on one organisation alone would produce, and what
# would otherwise surface only as a failed push hours later.
author_gap_config="$tmp/author-gap-config.json"
jq '.state_repo = "third-org/agent-ops-state" | .crash_loop_repo = "acme-org/target-repo"' \
  "$base_config" > "$author_gap_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 \
  PULLWRIGHT_AUTHOR_INSTALLATION_IDS='{"acme-org": 111111111}' \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" AUTHOR_TOKEN_CURL="$author_map_curl" \
  AUTHOR_TOKEN_CACHE_DIR="$author_map_cache" \
  bash "$DOCTOR" --config "$author_gap_config" 2>&1)"
rc=$?
assert_contains "an owner the map does not name, with no scalar default, is a fail naming both variables" \
  "[fail] no forge authoring App installation is configured for third-org — set PULLWRIGHT_AUTHOR_INSTALLATION_IDS (a JSON map naming third-org) or PULLWRIGHT_AUTHOR_INSTALLATION_ID as the fleet-wide default" "$out"
assert_eq "  ... and doctor.sh exits 1" "1" "$rc"
assert_contains "  ... while the owner the map does name still mints normally" \
  "minted successfully for acme-org (id 111111111)" "$out"
assert_not_contains "  ... and no mint is attempted for the owner that resolves nowhere" \
  "for third-org (id" "$out"

# The same configuration with a scalar default: the gap closes, because that
# is precisely what the scalar is for.
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 \
  PULLWRIGHT_AUTHOR_INSTALLATION_IDS='{"acme-org": 111111111}' \
  PULLWRIGHT_AUTHOR_INSTALLATION_ID=999999999 \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" AUTHOR_TOKEN_CURL="$author_map_curl" \
  AUTHOR_TOKEN_CACHE_DIR="$author_map_cache" \
  bash "$DOCTOR" --config "$author_gap_config" 2>&1)"
assert_not_contains "with a scalar default set, no owner is unresolved" \
  "no forge authoring App installation is configured for" "$out"
assert_contains "  ... and the unmapped owner mints against the default installation" \
  "minted successfully for third-org (id 999999999)" "$out"

# An unresolved owner is an offline-safe fact: it is read out of the
# environment and config.json alone, so --offline still reports it (only the
# mint below it is skipped).
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  PULLWRIGHT_AUTHOR_APP_ID=7710033 \
  PULLWRIGHT_AUTHOR_INSTALLATION_IDS='{"acme-org": 111111111}' \
  PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH="$author_key" AUTHOR_TOKEN_CURL="$author_map_curl" \
  AUTHOR_TOKEN_CACHE_DIR="$author_map_cache" \
  bash "$DOCTOR" --config "$author_gap_config" --offline 2>&1)"
assert_contains "--offline still names the unresolved owner" \
  "no forge authoring App installation is configured for third-org" "$out"
assert_not_contains "  ... but spends no mint on the ones that do resolve" \
  "forge authoring App installation token" "$out"

# --- Claude credentials: both lanes reported independently (issue #2240, D30) ---

# Both credentials present: two present lanes, the api lane enabled by
# default (the key, per D4, when both are present and neither lane sets an
# explicit `enabled`).
run_doctor ANTHROPIC_API_KEY='sk-ant-api03-abc123' \
  STUB_CLAUDE_AUTH_JSON='{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'
assert_contains "both present: the api lane reports present, enabled by default" \
  "[ ok ] api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key (weight 1, enabled by default)" "$out"
assert_contains "both present: the subscription lane reports present too, naming its own weight" \
  "[ ok ] subscription lane: claude is authenticated via subscription OAuth (claude.ai, max) (weight 0, enabled not by default)" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

# A Console login bills the API account and is not a subscription lane
# (#2241) — reported as such, present on neither failure path.
run_doctor STUB_CLAUDE_AUTH_JSON='{"loggedIn":true,"authMethod":"console","apiProvider":"console"}'
assert_contains "a Console login is reported as such, not as a subscription lane" \
  "[ ok ] subscription lane: absent — the login is a Console account (console), which bills the API rather than opening a subscription lane (#2241) (weight 0, enabled not by default)" "$out"
assert_not_contains "and is never read as a failure" "[fail] claude" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

# One present (the api lane), one absent (the subscription lane).
run_doctor ANTHROPIC_API_KEY='sk-ant-api03-abc123' STUB_CLAUDE_AUTH_JSON='{"loggedIn":false}'
assert_contains "api lane present" \
  "[ ok ] api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key" "$out"
assert_contains "subscription lane absent, named as such rather than skipped" \
  "[ ok ] subscription lane: absent (weight 0, enabled not by default)" "$out"
assert_not_contains "neither lane absent, so no failure" "[fail] claude" "$out"

# The mirror: subscription present, api absent.
run_doctor STUB_CLAUDE_AUTH_JSON='{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'
assert_contains "api lane absent, enabled not by default (the login is what the CLI would use unaided)" \
  "[ ok ] api lane: ANTHROPIC_API_KEY is absent (weight 1, enabled not by default)" "$out"
assert_contains "subscription lane present, enabled by default" \
  "[ ok ] subscription lane: claude is authenticated via subscription OAuth (claude.ai, max) (weight 0, enabled by default)" "$out"

# The shipped lanes block, read back rather than repeated: its weights and
# `enabled` flags come out of `providers_load`, the resolution doctor.sh
# itself uses, so a change of weights (the credit mix's 1:9 follow-up to
# #2238) needs no change here. Both credentials are present, so a lane with
# no explicit `enabled` reads as it would on a node holding both: api open by
# default, subscription not.
shipped_lanes_config="$tmp/shipped-lanes-config.json"
jq --slurpfile shipped "$CONFIG" '.providers = $shipped[0].providers' "$base_config" > "$shipped_lanes_config"
shipped_lanes="$(source "$SCRIPT_DIR/lib/model-id.sh" \
  && providers_load "$(jq -c '.providers' "$CONFIG")" \
  && printf '%s' "${PROVIDER_LANES[anthropic]}")"
shipped_lane_desc() {  # <lane> <open-by-default 0|1> -> "weight W, enabled D"
  jq -r --arg l "$1" --argjson d "$2" '
    .[$l] | "weight \(.weight), enabled \(
      if .enabled == true then "yes" elif .enabled == false then "no"
      elif $d == 1 then "by default" else "not by default" end)"' <<<"$shipped_lanes"
}
doctor_config="$shipped_lanes_config"
run_doctor ANTHROPIC_API_KEY='sk-ant-api03-abc123' \
  STUB_CLAUDE_AUTH_JSON='{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'
unset doctor_config
assert_contains "the shipped lanes block: the api lane reports its own weight and enabled state" \
  "[ ok ] api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key ($(shipped_lane_desc api 1))" "$out"
assert_contains "the shipped lanes block: the subscription lane reports its own weight and enabled state" \
  "[ ok ] subscription lane: claude is authenticated via subscription OAuth (claude.ai, max) ($(shipped_lane_desc subscription 0))" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

# Neither lane present: still a failure, exactly as before this issue.
run_doctor STUB_CLAUDE_AUTH_JSON='{"loggedIn":false}'
assert_contains "neither lane present is a failure, naming both lanes" \
  "[fail] claude is not authenticated on either credential path" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

run_doctor STUB_CLAUDE_NO_AUTH_SUBCOMMAND=1
assert_contains "a claude with no auth subcommand is a skip of the subscription lane, not a failure" \
  "[skip] subscription lane: claude auth status did not succeed" "$out"
assert_not_contains "and is not reported as a failure" "[fail] claude" "$out"

run_doctor ANTHROPIC_API_KEY='not-a-real-key'
assert_contains "a badly-shaped ANTHROPIC_API_KEY is a warning, not a failure" \
  "[warn] api lane: ANTHROPIC_API_KEY is set but is not shaped like an Anthropic key" "$out"
assert_eq "a warning alone still exits 0" "0" "$rc"

# --- A key not scoped to a single workspace (issue #2309) -------------------

run_doctor ANTHROPIC_API_KEY='sk-ant-usr-abc123'
assert_contains "an sk-ant- key with no \"-api-\" and no workspace id warns" \
  "[warn] api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key, but not scoped to a single workspace, and no workspace id is configured" "$out"
assert_eq "a warning alone still exits 0" "0" "$rc"

run_doctor ANTHROPIC_API_KEY='sk-ant-usr-abc123' ANTHROPIC_WORKSPACE_ID='wrkspc_abc'
assert_contains "...and the same key with a well-shaped ANTHROPIC_WORKSPACE_ID is ok" \
  "[ ok ] api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key not scoped to a single workspace — ANTHROPIC_WORKSPACE_ID=wrkspc_abc supplies the anthropic-workspace-id header every request needs" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

run_doctor ANTHROPIC_API_KEY='sk-ant-usr-abc123' ANTHROPIC_WORKSPACE_ID='not-a-workspace-id'
assert_contains "...and a malformed ANTHROPIC_WORKSPACE_ID warns, naming it" \
  "[warn] api lane: ANTHROPIC_WORKSPACE_ID is set but is not shaped like a workspace id (expected a \"wrkspc_\" prefix): \"not-a-workspace-id\"" "$out"
assert_eq "a warning alone still exits 0" "0" "$rc"

run_doctor ANTHROPIC_API_KEY='sk-ant-usr-abc123' ANTHROPIC_CUSTOM_HEADERS='anthropic-workspace-id: wrkspc_abc'
assert_contains "...and an operator-supplied anthropic-workspace-id header is ok too, with no ANTHROPIC_WORKSPACE_ID" \
  "[ ok ] api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key not scoped to a single workspace — ANTHROPIC_CUSTOM_HEADERS already names anthropic-workspace-id" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

run_doctor ANTHROPIC_API_KEY='sk-ant-api03-abc123' ANTHROPIC_WORKSPACE_ID='wrkspc_abc'
assert_contains "the existing sk-ant-api03-abc123 case is unchanged even with a workspace id set" \
  "[ ok ] api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key" "$out"
assert_not_contains "...and the workspace id is not mentioned for a key already scoped to a single workspace" \
  "ANTHROPIC_WORKSPACE_ID=" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

# --- xAI credentials: four states, each reported independently (issue
#     #2139/#2349), and the move of the auth.json stat/parse below the
#     --offline/--unattended gate (issue #2369) -----------------------------

doctor_config="$xai_config"

# Subscription only: GROK_HOME/auth.json present and parses, XAI_API_KEY unset.
xai_home_sub="$tmp/grok-home-sub-only"
mkdir -p "$xai_home_sub"
printf '{"token":"stub"}' > "$xai_home_sub/auth.json"
run_doctor GROK_HOME="$xai_home_sub"
assert_contains "subscription only: the subscription lane reports present, enabled by default" \
  "[ ok ] subscription lane: $xai_home_sub/auth.json is present — grok is authenticated via a device-code login (weight 0, enabled by default)" "$out"
assert_contains "subscription only: the api lane reports absent, deferring to the login above" \
  "[ ok ] api lane: XAI_API_KEY is absent (weight 1, enabled not by default) — grok runs on the subscription login above" "$out"
assert_not_contains "subscription only: no failure" "[fail] api lane" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

# An unparsable auth.json warns, naming the file, but is still a present
# subscription lane (the login may simply need repeating).
xai_home_unparsed="$tmp/grok-home-sub-unparsed"
mkdir -p "$xai_home_unparsed"
printf 'not json' > "$xai_home_unparsed/auth.json"
run_doctor GROK_HOME="$xai_home_unparsed"
assert_contains "subscription present but unparsable: still reported present" \
  "[ ok ] subscription lane: $xai_home_unparsed/auth.json is present" "$out"
assert_contains "...and a warning names the file as not parsing" \
  "[warn] $xai_home_unparsed/auth.json does not parse as JSON — the stored session may be truncated or corrupt; repeat the login (docker compose exec scheduler grok login --device-auth) if a stage fails to authenticate" "$out"
assert_eq "a warning alone still exits 0" "0" "$rc"

# Key only: XAI_API_KEY set and live, GROK_HOME/auth.json absent.
xai_home_key="$tmp/grok-home-key-only"
mkdir -p "$xai_home_key"
run_doctor GROK_HOME="$xai_home_key" XAI_API_KEY='xai-abc123' \
  STUB_XAI_API_KEY_JSON='{"api_key_blocked":false,"api_key_disabled":false,"team_blocked":false}'
assert_contains "key only: the subscription lane reports absent, enabled not by default" \
  "[ ok ] subscription lane: absent (weight 0, enabled not by default)" "$out"
assert_contains "key only: the api lane reports shaped correctly" \
  "[ ok ] api lane: XAI_API_KEY is set and shaped like an xAI key" "$out"
assert_contains "key only: the live probe reports the key works, enabled by default (no subscription to defer to)" \
  "[ ok ] api lane: XAI_API_KEY is live (GET /v1/api-key answered 200, every block/disable flag false) (weight 1, enabled by default)" "$out"
assert_not_contains "key only: no failure" "[fail] api lane" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"

# Both present: subscription and a live key together warn about precedence.
xai_home_both="$tmp/grok-home-both"
mkdir -p "$xai_home_both"
printf '{"token":"stub"}' > "$xai_home_both/auth.json"
run_doctor GROK_HOME="$xai_home_both" XAI_API_KEY='xai-abc123' \
  STUB_XAI_API_KEY_JSON='{"api_key_blocked":false,"api_key_disabled":false,"team_blocked":false}'
assert_contains "both present: the subscription lane reports present" \
  "[ ok ] subscription lane: $xai_home_both/auth.json is present — grok is authenticated via a device-code login (weight 0, enabled by default)" "$out"
assert_contains "both present: the live probe reports the key works, enabled not by default (the login takes precedence)" \
  "[ ok ] api lane: XAI_API_KEY is live (GET /v1/api-key answered 200, every block/disable flag false) (weight 1, enabled not by default)" "$out"
assert_contains "both present: a warning names the precedence rule and the lane weight that overrides it" \
  "[warn] both XAI_API_KEY and a subscription login ($xai_home_both/auth.json) are present — grok's own auth precedence prefers the stored session, so the key above runs only on a launch the lane draw forces onto it; weight the api lane in this installation's providers.<name>.lanes to use it (the two lane lines above report what is enabled now). Do not hand-pin [auth] preferred_method in \$GROK_HOME/config.toml: the adapter points GROK_HOME at a key-only home of its own for a forced api launch, and an api_key pin on this home — the one holding the login — would break the subscription lane instead" "$out"
assert_eq "a warning alone still exits 0" "0" "$rc"

# Neither present: a failure naming both lanes.
xai_home_neither="$tmp/grok-home-neither"
mkdir -p "$xai_home_neither"
run_doctor GROK_HOME="$xai_home_neither"
assert_contains "neither present: the subscription lane reports absent" \
  "[ ok ] subscription lane: absent (weight 0, enabled not by default)" "$out"
assert_contains "neither present: the api lane fails, naming the auth file it looked for" \
  "[fail] api lane: XAI_API_KEY is unset and no subscription login is present ($xai_home_neither/auth.json) — every Grok Build stage would fail at the first invocation" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# A badly-shaped XAI_API_KEY warns rather than fails (the live probe below
# still runs and reports independently, same as the Claude section's own key
# shape check).
xai_home_badkey="$tmp/grok-home-badkey"
mkdir -p "$xai_home_badkey"
run_doctor GROK_HOME="$xai_home_badkey" XAI_API_KEY='not-a-real-key'
assert_contains "a badly-shaped XAI_API_KEY warns rather than fails" \
  "[warn] api lane: XAI_API_KEY is set but is not shaped like an xAI key (expected an \"xai-\" prefix) — grok will still try to use it as given; check for a copy-paste error" "$out"
assert_eq "a warning alone still exits 0" "0" "$rc"

run_doctor GROK_HOME="$xai_home_badkey" XAI_API_KEY='xai-abc123' STUB_XAI_API_KEY_FAIL=1
assert_contains "a key that does not answer the live probe fails, naming the endpoint" \
  "[fail] api lane: XAI_API_KEY did not answer GET https://api.x.ai/v1/api-key — either the key is invalid (xAI answers 400) or the request could not be made at all" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

unset doctor_config

# --- The PROVIDER_LANES lookup is keyed by the configured provider's own
#     name (grok_main here), never the literal "xai" (issue #2369) ---------
doctor_config="$xai_lanes_config"
xai_home_lanes="$tmp/grok-home-lanes"
mkdir -p "$xai_home_lanes"
run_doctor GROK_HOME="$xai_home_lanes" XAI_API_KEY='xai-abc123' \
  STUB_XAI_API_KEY_JSON='{"api_key_blocked":false,"api_key_disabled":false,"team_blocked":false}'
assert_contains "a non-\"xai\"-named provider's own subscription lane weight/enabled are read, not the default" \
  "[ ok ] subscription lane: absent (weight 2, enabled no)" "$out"
assert_contains "...and its own api lane weight/enabled, not the default" \
  "[ ok ] api lane: XAI_API_KEY is live (GET /v1/api-key answered 200, every block/disable flag false) (weight 7, enabled yes)" "$out"
assert_eq "and doctor.sh exits 0" "0" "$rc"
unset doctor_config

# --- --offline and --unattended skip the whole section, and --unattended
#     never stats or parses auth.json (issue #2369: it used to, ahead of
#     this very gate) -------------------------------------------------------

xai_home_gated="$tmp/grok-home-gated"
mkdir -p "$xai_home_gated"
printf '{"token":"stub"}' > "$xai_home_gated/auth.json"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u ANTHROPIC_WORKSPACE_ID -u ANTHROPIC_CUSTOM_HEADERS -u NOTIFY_WEBHOOK_URL -u XAI_API_KEY PATH="$stub_bin:$PATH" GROK_HOME="$xai_home_gated" \
  bash "$DOCTOR" --config "$xai_config" --offline 2>&1)"
assert_contains "--offline skips xAI credentials" "[skip] xAI credentials (--offline)" "$out"

# The jq wrapper below logs every call made with auth.json's own path as an
# argument, then execs the real jq unconditionally — a plain observation,
# never a behaviour change — so "never touching the file" is asserted
# rather than assumed, the same way rank_curl's log above proves a read was
# never spent. auth.json is present and non-empty (the setup above), so
# `-s` would pass and the parse would run if the gate above it were ever
# bypassed, exactly the ordering bug this issue fixes.
xai_jq_log="$tmp/xai-jq-calls.log"
: > "$xai_jq_log"
xai_jq_bin="$tmp/xai-jq-bin"
mkdir -p "$xai_jq_bin"
real_jq="$(command -v jq)"
cat > "$xai_jq_bin/jq" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in */auth.json) printf '%s\n' "\$@" >> "$xai_jq_log" ;; esac
done
exec "$real_jq" "\$@"
STUB
chmod +x "$xai_jq_bin/jq"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u ANTHROPIC_WORKSPACE_ID -u ANTHROPIC_CUSTOM_HEADERS -u NOTIFY_WEBHOOK_URL -u XAI_API_KEY PATH="$xai_jq_bin:$stub_bin:$PATH" GROK_HOME="$xai_home_gated" \
  bash "$DOCTOR" --config "$xai_config" --unattended 2>&1)"
assert_contains "--unattended skips xAI credentials, for its own reason" \
  "[skip] xAI credentials (--unattended; a scheduled pass must not read a credential)" "$out"
assert_eq "...and never stats or parses auth.json to get there" "0" \
  "$(wc -l < "$xai_jq_log" | tr -d ' ')"

# --- The rendered crontab ---------------------------------------------------

# CYCLE_MINUTE=1 makes the cycle (and therefore review) minute deterministic —
# 1, repeating every base_config's own schedule.cycle_interval_minutes (20) —
# 1,21,41 — plus its schedule.review_offset_minutes (25), past its
# schedule.review_hour (4) — so the report's minute math is checked exactly,
# not just for the presence of expected substrings. Every number here is one
# base_config sets for itself, none of them the shipped installation's.
run_doctor CYCLE_MINUTE=1
assert_contains "a successful render reports the node name" "node " "$out"
assert_contains "and the cycle minute(s) CYCLE_MINUTE asks for, every cycle_interval_minutes" \
  "cycle at minute(s) 1,21,41 past" "$out"
assert_contains "and the review minute derived from cycle + review_offset_minutes" \
  "review at 26 past 4:00" "$out"
assert_contains "and the heartbeat cadence" "heartbeat every 6 min" "$out"
assert_contains "and the background timer minutes the config asks for" \
  "state sync push every 8 min, fetch every 9 min, log rotation at :23" "$out"
assert_contains "and an allowed, explicit CYCLE_MINUTE is named as the source" \
  "cycle minute set explicitly by CYCLE_MINUTE=1" "$out"
assert_eq "a clean render does not fail the run by itself" "0" "$rc"

# With CYCLE_MINUTE unset, the same report names the hash instead — the
# derivation the review flagged as a trap: doctor.sh's node name is
# $(hostname) unless NODE_NAME overrides it, so --config PATH against a config
# not yet deployed can hash onto a minute that means nothing on the real node.
run_doctor CYCLE_MINUTE=
assert_contains "an unset CYCLE_MINUTE is reported as hashed from the node name" \
  "cycle minute hashed from node name" "$out"
assert_not_contains "and not as explicit" "set explicitly by CYCLE_MINUTE" "$out"

# An out-of-range CYCLE_MINUTE falls back to the hash exactly like unset —
# the renderer's own WARNING path — and is reported as hashed, not explicit.
run_doctor CYCLE_MINUTE=999
assert_contains "an out-of-range CYCLE_MINUTE also falls back to the hash" \
  "cycle minute hashed from node name" "$out"
assert_not_contains "and is not reported as explicit either" \
  "set explicitly by CYCLE_MINUTE" "$out"

# A config with schedule values other than the fallback defaults proves the
# background-timer line reports what the config asks for, not the renderer's
# own defaults.
custom_schedule_config="$tmp/custom-schedule-config.json"
jq '.schedule.heartbeat_minutes = 11
    | .schedule.state_sync_push_minutes = 13
    | .schedule.state_sync_fetch_minutes = 17
    | .schedule.log_rotation_minute = 42' "$base_config" > "$custom_schedule_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" CYCLE_MINUTE=1 bash "$DOCTOR" --config "$custom_schedule_config" 2>&1)"
rc=$?
assert_contains "a custom heartbeat interval is reported, not the fallback default" \
  "heartbeat every 11 min" "$out"
assert_contains "and custom background timer minutes are reported, not the fallback defaults" \
  "state sync push every 13 min, fetch every 17 min, log rotation at :42" "$out"
assert_eq "a clean render against a custom schedule does not fail the run" "0" "$rc"

# The real renderer's own failure mode: schedule.excluded_minutes ruling out
# every minute of the hour leaves it nothing to hash the node's name onto.
all_excluded_config="$tmp/all-excluded-config.json"
jq '.schedule.excluded_minutes = [range(0;60)]' "$base_config" > "$all_excluded_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$all_excluded_config" 2>&1)"
rc=$?
assert_contains "a renderer that exits non-zero is a doctor.sh failure" \
  "[fail] deploy/docker/render-crontab.sh failed" "$out"
assert_eq "and doctor.sh exits 1" "1" "$rc"

# A missing template is reproduced with a trimmed copy of the repository —
# doctor.sh resolves the template relative to its own location, so there is
# no override to poke instead.
no_tmpl_app="$tmp/no-tmpl-app"
mkdir -p "$no_tmpl_app/scripts" "$no_tmpl_app/lib" "$no_tmpl_app/deploy/docker"
cp "$SCRIPT_DIR/scripts/doctor.sh" "$no_tmpl_app/scripts/"
cp "$SCRIPT_DIR/lib/config-schema.sh" "$SCRIPT_DIR/lib/model-id.sh" "$SCRIPT_DIR/lib/labels.sh" \
  "$SCRIPT_DIR/lib/scratch.sh" "$no_tmpl_app/lib/"
cp "$SCRIPT_DIR/config.schema.json" "$no_tmpl_app/"
cp "$SCRIPT_DIR/deploy/docker/render-crontab.sh" "$no_tmpl_app/deploy/docker/"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$no_tmpl_app/scripts/doctor.sh" --config "$base_config" 2>&1)"
rc=$?
assert_contains "a missing crontab.tmpl is a skip, not a failure" \
  "[skip] deploy/docker/crontab.tmpl is missing" "$out"

# --- Repository priority: the nice reordering report ------------------------

run_doctor
assert_not_contains "no repo carries a non-zero nice, so the section prints no line" \
  "Repository priority" "$out"

niced_config="$tmp/niced-config.json"
jq '.repos[0].nice = -5' "$base_config" > "$niced_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$niced_config" 2>&1)"
assert_contains "a non-zero nice gets its own line, naming the repo and the weighting" \
  "[ ok ] $slug: nice -5 — effective age ×3.17, earlier attention" "$out"

# --- --offline still runs the crontab and nice checks, and skips the rest --

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$niced_config" --offline 2>&1)"
assert_contains "--offline still renders the crontab" "cycle at minute" "$out"
assert_contains "--offline still reports the background timer minutes" \
  "state sync push every 8 min, fetch every 9 min, log rotation at :23" "$out"
assert_contains "--offline still reports nice reordering" \
  "$slug: nice -5" "$out"
assert_contains "--offline skips write access" "[skip] every GitHub check (--offline)" "$out"
assert_contains "--offline skips Claude credentials" \
  "[skip] Claude credentials (--offline)" "$out"
# The stream-flushing probe is the one check in doctor.sh that spends, so
# --offline must skip it — and this suite must never be the thing that runs
# it. Its being reported skipped, by name, is what says it did not.
assert_contains "--offline skips the stream-flushing probe, the one check that spends" \
  "[skip] stream flushing (--offline" "$out"

# --- --unattended runs the full GitHub section but skips the two spending
#     checks, with wording distinct from --offline's, and writes
#     state_dir/.doctor-status.json for scripts/publish-dashboard.sh
#     (agent-ops#543) --------------------------------------------------------

unattended_state_dir="$tmp/unattended-state-dir"
mkdir -p "$unattended_state_dir"
unattended_config="$tmp/unattended-config.json"
jq --arg sd "$unattended_state_dir" '.state_dir = $sd' "$niced_config" > "$unattended_config"

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  bash "$DOCTOR" --config "$unattended_config" --unattended 2>&1)"
assert_contains "--unattended still renders the crontab" "cycle at minute" "$out"
assert_contains "--unattended still runs the GitHub section (write access is checked)" \
  "is writable — the token can push claim branches" "$out"
assert_contains "--unattended skips Claude credentials, for its own reason" \
  "[skip] Claude credentials (--unattended" "$out"
assert_not_contains "not with --offline's wording" "[skip] Claude credentials (--offline)" "$out"
assert_contains "--unattended skips the stream-flushing probe, the one check that spends" \
  "[skip] stream flushing (--unattended" "$out"
assert_not_contains "not with --offline's wording either" "[skip] stream flushing (--offline" "$out"

status_file="$unattended_state_dir/.doctor-status.json"
assert_eq "--unattended writes state_dir/.doctor-status.json" "1" \
  "$( [[ -f "$status_file" ]] && echo 1 || echo 0 )"
assert_eq "its verdict is warn (the stub labels endpoint always answers empty)" \
  "warn" "$(jq -r '.verdict' "$status_file" 2>/dev/null)"
assert_eq "its fails array is empty in this fixture" "[]" \
  "$(jq -c '.fails' "$status_file" 2>/dev/null)"
assert_eq "its warns array is non-empty in this fixture" "true" \
  "$(jq '(.warns | length) > 0' "$status_file" 2>/dev/null)"
assert_eq "its timestamp is a real UTC instant" "1" \
  "$(jq -r '.timestamp' "$status_file" 2>/dev/null | grep -Ecq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'; echo $((1 - $?)))"
assert_eq "no GitHub-Authentication-Token-Expiration header (this fixture's stub sends none) leaves token_expiry null" \
  "null" "$(jq -c '.token_expiry' "$status_file" 2>/dev/null)"

# --- --unattended: the memory-cgroup verdict reaches .doctor-status.json, for
#     lib/pager-invariants.sh's memory-cgroup invariant to page on fleet-wide
#     (agent-ops#2698) --------------------------------------------------------
#
# A forced cgroup fixture, not this test host's own real one — the same
# reason the plain assertion above only checks that *some* verdict was
# reported, never which one: this host may or may not be a cgroup v2
# container, and if it is, which of memory_cgroup_verdict's eight readings it
# is in is not something this test can pin. MEMORY_CGROUP_ROOT/_PARENT_HIGH/
# _PARENT_MAX, read by lib/memory.sh, override that at the source instead.

mc_status_state_dir="$tmp/mc-status-state-dir"
mkdir -p "$mc_status_state_dir"
mc_status_config="$tmp/mc-status-config.json"
jq --arg sd "$mc_status_state_dir" '.state_dir = $sd' "$niced_config" > "$mc_status_config"
mc_cgroup_root="$tmp/mc-cgroup"
mkdir -p "$mc_cgroup_root"
printf 'max\n' > "$mc_cgroup_root/memory.high"
printf '1610612736\n' > "$mc_cgroup_root/memory.max"
printf '786432000\n' > "$mc_cgroup_root/memory.current"
env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$tmp/mc-no-such-parent-high" \
  MEMORY_CGROUP_PARENT_MAX="$tmp/mc-no-such-parent-max" \
  bash "$DOCTOR" --config "$mc_status_config" --unattended >/dev/null 2>&1
mc_status_file="$mc_status_state_dir/.doctor-status.json"
assert_eq "a real ceiling with memory.high unset (unbounded) reaches .doctor-status.json's memory_cgroup field" \
  "unbounded" "$(jq -r '.memory_cgroup' "$mc_status_file" 2>/dev/null)"
assert_eq "...and with no AGENT_OPS_MEMORY_CGROUP_ACCEPTED set, memory_cgroup_accepted is false" \
  "false" "$(jq -r '.memory_cgroup_accepted' "$mc_status_file" 2>/dev/null)"

# --- Memory: an owner-recorded acceptance of unbounded (agent-ops#2885) ----
#
# Same unbounded fixture as above, but with AGENT_OPS_MEMORY_CGROUP_ACCEPTED
# set to the one value it is ever honoured for. The plain (non-unattended)
# run proves the advisory line itself flips from warn to ok and names the
# acceptance; the --unattended run proves the flag reaches .doctor-status.json
# for a peer's own memory-cgroup invariant to read.

mc_accepted_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$tmp/mc-no-such-parent-high" \
  MEMORY_CGROUP_PARENT_MAX="$tmp/mc-no-such-parent-max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbounded \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "an accepted unbounded verdict reads ok, naming the acceptance" \
  "[ ok ] container memory: this container holds" "$mc_accepted_out"
assert_contains "...and the setting that recorded it" \
  "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbounded records that the owner has accepted this trade-off" "$mc_accepted_out"
assert_not_contains "...never the ordinary unbounded warning too" \
  "[warn] container memory: this container holds" "$mc_accepted_out"

mc_accepted_status_dir="$tmp/mc-accepted-status-dir"
mkdir -p "$mc_accepted_status_dir"
mc_accepted_config="$tmp/mc-accepted-config.json"
jq --arg sd "$mc_accepted_status_dir" '.state_dir = $sd' "$niced_config" > "$mc_accepted_config"
env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$tmp/mc-no-such-parent-high" \
  MEMORY_CGROUP_PARENT_MAX="$tmp/mc-no-such-parent-max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbounded \
  bash "$DOCTOR" --config "$mc_accepted_config" --unattended >/dev/null 2>&1
mc_accepted_status_file="$mc_accepted_status_dir/.doctor-status.json"
assert_eq "the accepted flag reaches .doctor-status.json alongside the unbounded verdict" \
  "true" "$(jq -r '.memory_cgroup_accepted' "$mc_accepted_status_file" 2>/dev/null)"
assert_eq "...the verdict itself is unchanged by the acceptance" \
  "unbounded" "$(jq -r '.memory_cgroup' "$mc_accepted_status_file" 2>/dev/null)"

# A setting that no longer matches the live verdict (a typo, or a verdict
# that has since changed) is judged afresh — never grandfathered in.
mc_stale_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$tmp/mc-no-such-parent-high" \
  MEMORY_CGROUP_PARENT_MAX="$tmp/mc-no-such-parent-max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=bounded \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "a setting that does not match the live verdict still warns" \
  "[warn] container memory: this container holds" "$mc_stale_out"

# --- Memory: swap-unbounded (agent-ops#1322) --------------------------------
#
# An otherwise-parented hierarchy — a real parent memory.high, a real parent
# memory.max strictly above this cgroup's own and within the 25% headroom
# band — whose parent memory.swap.max is left unrestricted: a cgroup held at
# that ceiling still has somewhere to go, and it swaps the *host* rather than
# being reclaimed or killed (agent-ops#1305 took 100% of host swap on a
# 5.8 GiB VM). This must warn, naming all four figures, never [ ok ].

mc_swap_parent_high="$tmp/mc-swap-parent-high"
mc_swap_parent_max="$tmp/mc-swap-parent-max"
mc_swap_parent_swap_max="$tmp/mc-swap-parent-swap-max"
printf '1468006400\n' > "$mc_swap_parent_high"
printf '2147483648\n' > "$mc_swap_parent_max"
printf 'max\n' > "$mc_swap_parent_swap_max"
mc_swap_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$mc_swap_parent_high" \
  MEMORY_CGROUP_PARENT_MAX="$mc_swap_parent_max" \
  MEMORY_CGROUP_PARENT_SWAP_MAX="$mc_swap_parent_swap_max" \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "an unrestricted parent memory.swap.max warns, never ok" \
  "[warn] container memory: this container's parent cgroup has memory.swap.max left unrestricted" "$mc_swap_out"
assert_contains "...naming the parent's memory.high" "1400 MiB" "$mc_swap_out"
assert_contains "...naming the parent's memory.max" "2048 MiB" "$mc_swap_out"
assert_contains "...naming this container's own ceiling" "1536 MiB" "$mc_swap_out"
assert_contains "...and stating the parent's high reclaims before, and its max sits above, this ceiling (not the reverse)" \
  "its memory.high (1400 MiB) reclaims before, and its memory.max (2048 MiB) sits above, this container's own 1536 MiB ceiling" "$mc_swap_out"
assert_not_contains "...and never the plain parented ok line" \
  "[ ok ] container memory" "$mc_swap_out"

printf '0\n' > "$mc_swap_parent_swap_max"
mc_swap_bounded_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$mc_swap_parent_high" \
  MEMORY_CGROUP_PARENT_MAX="$mc_swap_parent_max" \
  MEMORY_CGROUP_PARENT_SWAP_MAX="$mc_swap_parent_swap_max" \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "the same fixture with the parent's own swap bounded reads ok instead" \
  "[ ok ] container memory: memory.high is set to" "$mc_swap_bounded_out"

# --- Memory: livelocked can never be accepted (agent-ops#2885) -------------
#
# A parent with no memory.max of its own (the open-ended livelock band,
# agent-ops#1305) with AGENT_OPS_MEMORY_CGROUP_ACCEPTED=livelocked set: the
# setting is ignored outright and doctor.sh warns about it, on top of the
# ordinary livelock warning — never read as ok.

mc_livelock_cgroup_root="$tmp/mc-livelock-cgroup"
mkdir -p "$mc_livelock_cgroup_root"
printf 'max\n' > "$mc_livelock_cgroup_root/memory.high"
printf '1610612736\n' > "$mc_livelock_cgroup_root/memory.max"
printf '786432000\n' > "$mc_livelock_cgroup_root/memory.current"
mc_livelock_parent_high="$tmp/mc-livelock-parent-high"
printf '805306368' > "$mc_livelock_parent_high"
mc_livelock_parent_max="$tmp/mc-livelock-parent-max"
printf 'max' > "$mc_livelock_parent_max"

mc_livelock_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_livelock_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$mc_livelock_parent_high" \
  MEMORY_CGROUP_PARENT_MAX="$mc_livelock_parent_max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=livelocked \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "the livelock warning still fires" \
  "[warn] container memory: this container" "$mc_livelock_out"
assert_contains "...and a livelocked acceptance setting is warned about, never honoured" \
  "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=livelocked is set but ignored" "$mc_livelock_out"

mc_livelock_status_dir="$tmp/mc-livelock-status-dir"
mkdir -p "$mc_livelock_status_dir"
mc_livelock_config="$tmp/mc-livelock-config.json"
jq --arg sd "$mc_livelock_status_dir" '.state_dir = $sd' "$niced_config" > "$mc_livelock_config"
env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_livelock_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$mc_livelock_parent_high" \
  MEMORY_CGROUP_PARENT_MAX="$mc_livelock_parent_max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=livelocked \
  bash "$DOCTOR" --config "$mc_livelock_config" --unattended >/dev/null 2>&1
mc_livelock_status_file="$mc_livelock_status_dir/.doctor-status.json"
assert_eq "a livelocked verdict is never recorded as accepted, whatever the setting names" \
  "false" "$(jq -r '.memory_cgroup_accepted' "$mc_livelock_status_file" 2>/dev/null)"
assert_eq "...the raw verdict itself is still livelocked" \
  "livelocked" "$(jq -r '.memory_cgroup' "$mc_livelock_status_file" 2>/dev/null)"

# --- Memory: an ignored AGENT_OPS_MEMORY_CGROUP_ACCEPTED is warned about on
#     every verdict, not just unbounded/livelocked (agent-ops#2919) ---------
#
# Before this, the "setting is ignored" warning only ever fired from inside
# the `unbounded)` and `livelocked)` arms of doctor.sh's own case statement,
# so a `bounded` node (memory.high set on the container itself) stayed
# completely silent about a setting that named `livelocked` or a typo/stale
# verdict. Both now warn, from the same check that covers every other verdict
# too.

mc_bounded_cgroup_root="$tmp/mc-bounded-cgroup"
mkdir -p "$mc_bounded_cgroup_root"
printf '786432000\n' > "$mc_bounded_cgroup_root/memory.high"
printf '1610612736\n' > "$mc_bounded_cgroup_root/memory.max"
printf '400000000\n' > "$mc_bounded_cgroup_root/memory.current"

mc_bounded_livelocked_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_bounded_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$tmp/mc-no-such-parent-high" \
  MEMORY_CGROUP_PARENT_MAX="$tmp/mc-no-such-parent-max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=livelocked \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "a bounded verdict's own line still fires" \
  "[warn] container memory: memory.high is set on this container" "$mc_bounded_livelocked_out"
assert_contains "...and a livelocked acceptance setting is now warned about on a bounded verdict too" \
  "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=livelocked is set but ignored" "$mc_bounded_livelocked_out"

mc_bounded_typo_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_bounded_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$tmp/mc-no-such-parent-high" \
  MEMORY_CGROUP_PARENT_MAX="$tmp/mc-no-such-parent-max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbonded \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "a typo'd setting on a bounded verdict is now warned about, naming the setting and the live verdict" \
  "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbonded is set but ignored — it does not match the live verdict (bounded)" "$mc_bounded_typo_out"

# The unbounded case already warns via the ordinary container-memory line
# (asserted on $mc_stale_out above); it now also names the ignored setting.
assert_contains "a mismatched setting on an unbounded verdict also names the ignored setting" \
  "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=bounded is set but ignored — it does not match the live verdict (unbounded)" "$mc_stale_out"

# A livelocked verdict never honours any setting, but a setting that merely
# fails to match it (rather than naming the wedge itself) stays as silent as
# an unset one - only a setting literally equal to "livelocked" (asserted
# above) says anything on a livelocked verdict.
mc_livelock_mismatch_out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  MEMORY_CGROUP_ROOT="$mc_livelock_cgroup_root" \
  MEMORY_CGROUP_PARENT_HIGH="$mc_livelock_parent_high" \
  MEMORY_CGROUP_PARENT_MAX="$mc_livelock_parent_max" \
  AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbounded \
  bash "$DOCTOR" --config "$mc_status_config" 2>&1)"
assert_contains "the livelock warning still fires with a mismatched (non-livelocked) setting" \
  "[warn] container memory: this container" "$mc_livelock_mismatch_out"
assert_not_contains "...but no 'is set but ignored' warning appears for it - livelocked only ever warns about the literal livelocked setting" \
  "is set but ignored" "$mc_livelock_mismatch_out"

# --- --unattended: a refused model credential is read from this node's own
#     log.jsonl, by name, without the live credential ever being read
#     (agent-ops#2308) --------------------------------------------------------

cred_unattended_state_dir="$tmp/unattended-cred-state-dir"
mkdir -p "$cred_unattended_state_dir"
cred_unattended_config="$tmp/unattended-cred-config.json"
jq --arg sd "$cred_unattended_state_dir" '.state_dir = $sd' "$niced_config" > "$cred_unattended_config"

# The newest Co-Ordinator attempt-failed since the last Co-Ordinator success
# is the credential refusal — the exact shape the 2026-10-10 outage's own
# log carried (api_error_400, the workspace-scope message), with an older
# success and an older, unrelated failure around it so the check is proven
# to read the *newest since the last success*, not merely "any failure ever".
cat > "$cred_unattended_state_dir/log.jsonl" <<'LOG'
{"ts":"2026-10-10T06:00:00Z","event":"stage-end","stage":"coordinator","exit_code":1}
{"ts":"2026-10-10T07:00:00Z","event":"stage-end","stage":"coordinator","exit_code":0}
{"ts":"2026-10-10T08:29:12Z","event":"attempt-failed","stage":"coordinator","detail":"coordinator was refused by the API before it could run: api_error_400","api_refusal":"api_error_400","api_refusal_class":"refused","api_message":"This API key is not scoped to a workspace, so this request must include the anthropic-workspace-id header."}
{"ts":"2026-10-10T08:48:12Z","event":"attempt-failed","stage":"coordinator","detail":"coordinator was refused by the API before it could run: api_error_400","api_refusal":"api_error_400","api_refusal_class":"refused","api_message":"This API key is not scoped to a workspace, so this request must include the anthropic-workspace-id header."}
LOG

out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u ANTHROPIC_WORKSPACE_ID PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  bash "$DOCTOR" --config "$cred_unattended_config" --unattended 2>&1)"
rc=$?
assert_contains "the unattended pass fails, naming the refusal" \
  "[fail] the model credential was refused on this node's most recent Co-Ordinator attempt" "$out"
assert_contains "...quoting the API's own message" \
  "not scoped to a workspace" "$out"
assert_eq "...and doctor.sh exits 1" "1" "$rc"
assert_not_contains "...still never reading the live credential itself" \
  "[ ok ] ANTHROPIC_API_KEY" "$out"

cred_status_file="$cred_unattended_state_dir/.doctor-status.json"
assert_eq "...and the failure lands in .doctor-status.json's own fails array" "true" \
  "$(jq '(.fails // []) | any(test("not scoped to a workspace"))' "$cred_status_file" 2>/dev/null)"
assert_eq "...with the verdict itself fail" "fail" "$(jq -r '.verdict' "$cred_status_file" 2>/dev/null)"

# A success after the refusal clears it — the newest event since the last
# success is what the check reads, and a recovered node reports clean.
cat >> "$cred_unattended_state_dir/log.jsonl" <<'LOG'
{"ts":"2026-10-10T20:00:00Z","event":"stage-end","stage":"coordinator","exit_code":0}
LOG
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u ANTHROPIC_WORKSPACE_ID PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  bash "$DOCTOR" --config "$cred_unattended_config" --unattended 2>&1)"
assert_not_contains "a Co-Ordinator success since the refusal clears the failure" \
  "the model credential was refused" "$out"

# The existing, unchanged case: no log.jsonl at all (a fresh node) reports
# nothing extra, same as before this check existed.
empty_unattended_state_dir="$tmp/unattended-empty-state-dir"
mkdir -p "$empty_unattended_state_dir"
empty_unattended_config="$tmp/unattended-empty-config.json"
jq --arg sd "$empty_unattended_state_dir" '.state_dir = $sd' "$niced_config" > "$empty_unattended_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH -u ANTHROPIC_API_KEY -u ANTHROPIC_WORKSPACE_ID PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  bash "$DOCTOR" --config "$empty_unattended_config" --unattended 2>&1)"
rc=$?
assert_not_contains "a fresh node with no log.jsonl at all reports nothing extra" \
  "the model credential was refused" "$out"
assert_eq "...and still exits 0" "0" "$rc"
# `$out` above captures stderr too (`2>&1`), which is the point: the check's
# own `2>/dev/null` cannot cover the input redirection bash performs before
# it, so without an `[[ -s ]]` guard the shell itself printed
# "…/log.jsonl: No such file or directory" onto the pass a scheduler reads.
assert_not_contains "...and says nothing at all about the absent log" \
  "log.jsonl" "$out"
assert_not_contains "...not even the shell's own redirection error" \
  "No such file or directory" "$out"

# --- PAT expiry (agent-ops#694) ----------------------------------------------

rm -f "$status_file"
# "+12 hours" of slack past the 3-day mark absorbs the few seconds between
# minting this header and doctor.sh reading its own clock — without it, a
# header timed exactly 3 days out could floor to 2 by the time doctor.sh
# computes days_remaining a moment later.
future_header="$(date -u -d '+3 days +12 hours' '+%Y-%m-%d %H:%M:%S UTC')"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  STUB_TOKEN_EXPIRY_HEADER="$future_header" \
  bash "$DOCTOR" --config "$unattended_config" --unattended 2>&1)"
assert_contains "a token under the 7-day threshold is reported as a warning" \
  "this node's PAT expires in 3 day(s)" "$out"
assert_contains "  ... naming the warning threshold" \
  "under the 7-day warning threshold" "$out"
assert_eq "  ... and the artefact carries the same day count" \
  "3" "$(jq -r '.token_expiry.days_remaining' "$status_file" 2>/dev/null)"
assert_eq "  ... and its own verdict is (at least) warn" \
  "true" "$(jq -r '.verdict == "warn" or .verdict == "fail"' "$status_file" 2>/dev/null)"
assert_eq "  ... and the same message rides in the artefact's warns[], same as any other warn()" \
  "true" "$(jq '.warns | any(test("PAT expires in 3 day"))' "$status_file" 2>/dev/null)"

rm -f "$status_file"
far_future_header="$(date -u -d '+90 days +12 hours' '+%Y-%m-%d %H:%M:%S UTC')"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  STUB_TOKEN_EXPIRY_HEADER="$far_future_header" \
  bash "$DOCTOR" --config "$unattended_config" --unattended 2>&1)"
assert_contains "a token well above the threshold is reported ok, not as a warning" \
  "[ ok ] this node's PAT expires in 90 day(s)" "$out"
assert_not_contains "  ... and never mentions the warning threshold" \
  "under the 7-day warning threshold" "$out"
assert_eq "  ... and the artefact still records the day count" \
  "90" "$(jq -r '.token_expiry.days_remaining' "$status_file" 2>/dev/null)"

rm -f "$status_file"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  STUB_RATE_LIMIT_FAIL=1 \
  bash "$DOCTOR" --config "$unattended_config" --unattended 2>&1)"; rc=$?
assert_not_contains "an unreadable /rate_limit call is not reported as a failure or warning" \
  "PAT expires" "$out"
assert_eq "  ... and doctor.sh still exits 0 (this fixture's only other finding is a warning)" \
  "0" "$rc"
assert_eq "  ... and the artefact's token_expiry stays null" \
  "null" "$(jq -c '.token_expiry' "$status_file" 2>/dev/null)"

rm -f "$status_file"
out_plain="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" \
  STUB_REPO_JSON='{"permissions":{"push":true},"archived":false}' \
  bash "$DOCTOR" --config "$unattended_config" 2>&1)"
assert_eq "an ordinary run (no --unattended) does not write the status file" "0" \
  "$( [[ -f "$status_file" ]] && echo 1 || echo 0 )"
assert_contains "and its Claude section actually runs (neither --unattended nor --offline)" \
  "[ ok ] subscription lane: claude is authenticated" "$out_plain"

# --- Cache directory cleanup (issue #510) ------------------------------------
#
# doctor.sh sources lib/issue-priority.sh, whose ISSUE_PRIORITY_CACHE_DIR used
# to be created at source time and never removed — a leaked directory on
# every run, including one that exits before any check runs at all. TMPDIR is
# pointed at an isolated, empty directory here so "did doctor.sh leave
# anything behind" is a question this suite can actually answer, rather than
# one lost among whatever else already lives under the real /tmp.
doctor_tmpdir="$tmp/doctor-tmpdir"
mkdir -p "$doctor_tmpdir"

run_doctor_tmp() {  # run_doctor_tmp [doctor.sh args...]
  out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" TMPDIR="$doctor_tmpdir" bash "$DOCTOR" "$@" 2>&1)"
  rc=$?
}
assert_empty_tmpdir() {
  local desc="$1" leftover
  leftover="$(find "$doctor_tmpdir" -mindepth 1 2>/dev/null)"
  assert_eq "$desc" "" "$leftover"
}

run_doctor_tmp --config "$base_config"
assert_empty_tmpdir "a clean pass leaves no cache directory under TMPDIR"

run_doctor_tmp --help
assert_empty_tmpdir "--help, which exits before any check runs, still cleans up"

run_doctor_tmp --config /nonexistent/config.json
assert_empty_tmpdir "an unreadable config, which exits at argument time, still cleans up"

rm -rf "$doctor_tmpdir"

# --- Directories: the free-space floor is configurable (agent-ops#756) -----
#
# min_free_workspace_bytes set absurdly high forces the warning
# deterministically, with no need to fake `df`: this host's real free space,
# whatever it actually is, is certainly below an exbibyte. Exercises the same
# lib/disk-space.sh requirement 2.0c's own stand-down reads
# (test/disk-space.test.sh, test/disk-space-wiring.test.sh), from doctor.sh's
# side of the shared floor.
huge_floor_config="$tmp/huge-floor-config.json"
jq '.min_free_workspace_bytes = 1152921504606846976' "$base_config" > "$huge_floor_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$huge_floor_config" 2>&1)"
rc=$?
assert_contains "a floor above real free space warns on state_dir, naming the key's own figure" \
  "state_dir: " "$out"
assert_contains "…and on workspace_root too" \
  "workspace_root: " "$out"
assert_contains "…stating the configured floor in MiB (1 EiB = 1099511627776 MiB)" \
  "1099511627776 MiB this cycle needs" "$out"
assert_eq "a warning alone (not a failure) still exits 0" "0" "$rc"

zero_floor_config="$tmp/zero-floor-config.json"
jq '.min_free_workspace_bytes = 0' "$base_config" > "$zero_floor_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$zero_floor_config" 2>&1)"
assert_contains "0 turns the warning off entirely, regardless of real free space" \
  "[ ok ] state_dir" "$out"
assert_contains "…for workspace_root too" \
  "[ ok ] workspace_root" "$out"

# --- Directories: the floor's threshold derives from a recorded clone -------
# --- footprint (agent-ops#904, the residual of #756) ------------------------
#
# A recorded `clone-footprint` event big enough that `workspace_headroom_factor
# × footprint` exceeds `min_free_workspace_bytes` forces the same warning
# deterministically, with no need to fake `df` or real free space: 2 × 2^59
# bytes (2^60, "1 EiB") is certainly below no host's real free space. Its own
# dedicated state_dir keeps this log out of the real one `base_config` points
# at (this suite's other doctor.sh runs never touch it).
footprint_state_dir="$tmp/footprint-state-dir"
mkdir -p "$footprint_state_dir"
printf '%s\n' '{"ts":"2026-01-01T00:00:00Z","event":"clone-footprint","repo":"owner/big-repo","bytes":576460752303423488}' \
  > "$footprint_state_dir/log.jsonl"
derived_floor_config="$tmp/derived-floor-config.json"
jq --arg sd "$footprint_state_dir" '.state_dir = $sd' "$base_config" > "$derived_floor_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$derived_floor_config" 2>&1)"
rc=$?
assert_contains "a recorded footprint big enough to raise the derived threshold warns on state_dir" \
  "state_dir: " "$out"
assert_contains "…and on workspace_root too" \
  "workspace_root: " "$out"
assert_contains "…stating the derived threshold in MiB (2 × 2^59 bytes = 1099511627776 MiB)" \
  "1099511627776 MiB (" "$out"
assert_contains "…naming the factor and the repository the footprint was recorded against" \
  "2x owner/big-repo's" "$out"
assert_contains "…and the footprint's own MiB figure (2^59 bytes = 549755813888 MiB)" \
  "549755813888 MiB recorded clone" "$out"
assert_eq "a warning alone (not a failure) still exits 0" "0" "$rc"

# The same recorded footprint, but `workspace_headroom_factor: 0`: nothing is
# derived from it, so only an explicitly huge floor (the same exbibyte trick
# as the plain-floor case above) can force the warning — proving the factor,
# not merely the footprint's presence, is what turns the derivation on.
derived_off_config="$tmp/derived-floor-factor-off-config.json"
jq --arg sd "$footprint_state_dir" \
  '.state_dir = $sd | .min_free_workspace_bytes = 1152921504606846976 | .workspace_headroom_factor = 0' \
  "$base_config" > "$derived_off_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$derived_off_config" 2>&1)"
assert_contains "workspace_headroom_factor: 0 derives nothing even with a recorded footprint — the plain floor's own sentence, unchanged" \
  "1099511627776 MiB this cycle needs" "$out"
assert_not_contains "…never naming the repository the footprint was recorded against" \
  "owner/big-repo" "$out"

# And the same recorded footprint with `min_free_workspace_bytes: 0`: the off
# switch is unconditional, so nothing is derived over it and this warning stays
# silent — the `zero_floor_config` case above proves only that a `0` floor with
# *no* footprint is off, which is the state every such config was in before the
# derivation existed. This is the case where doctor.sh and requirement 2.0c's
# own gate (which short-circuits the whole block on the same `0`) could
# silently disagree about whether the check is on at all.
derived_zero_floor_config="$tmp/derived-floor-zero-config.json"
jq --arg sd "$footprint_state_dir" '.state_dir = $sd | .min_free_workspace_bytes = 0' \
  "$base_config" > "$derived_zero_floor_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$derived_zero_floor_config" 2>&1)"
assert_contains "min_free_workspace_bytes: 0 turns the warning off even with a large recorded footprint — state_dir" \
  "[ ok ] state_dir" "$out"
assert_contains "…for workspace_root too" \
  "[ ok ] workspace_root" "$out"
assert_not_contains "…never naming the repository a footprint was recorded against" \
  "owner/big-repo" "$out"

# --- Memory: the free-memory floor is configurable (requirement 2.0f) -------
#
# The same trick as the free-space floor immediately above, for the same
# reason: min_free_memory_bytes set absurdly high forces the warning
# deterministically with no need to fake /proc/meminfo, since this host's real
# available memory — whatever it actually is — is certainly below an exbibyte.
# Exercises the same lib/memory.sh requirement 2.0f's own stand-down reads
# (test/memory.test.sh, test/memory-wiring.test.sh), from doctor.sh's side of
# the shared floor.
huge_mem_config="$tmp/huge-mem-config.json"
jq '.min_free_memory_bytes = 1152921504606846976' "$base_config" > "$huge_mem_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$huge_mem_config" 2>&1)"
rc=$?
assert_contains "a memory floor above real available memory warns" \
  "host memory: " "$out"
assert_contains "…stating the configured floor in MiB (1 EiB = 1099511627776 MiB)" \
  "1099511627776 MiB this cycle needs" "$out"
assert_eq "a memory warning alone (not a failure) still exits 0" "0" "$rc"

zero_mem_config="$tmp/zero-mem-config.json"
jq '.min_free_memory_bytes = 0' "$base_config" > "$zero_mem_config"
out="$(env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH PATH="$stub_bin:$PATH" bash "$DOCTOR" --config "$zero_mem_config" 2>&1)"
assert_contains "0 turns the memory warning off entirely, regardless of real available memory" \
  "[ ok ] host memory" "$out"

# The cgroup line is advisory and reports whatever this host actually is, so
# the assertion is that it always says one of the things it can say — never
# that it says a particular one, which would make the test depend on whether
# it happens to be run inside a container, and if so which of the eight
# verdicts (lib/memory.sh's memory_cgroup_verdict) that container is in.
#
# Each alternative below is the opening of one verdict's own describe text, so
# it has to be spelled from the start of that text rather than from a phrase
# somewhere inside it: `livelocked` and `unconfirmed` both open "this
# container's parent cgroup has ...", and matching them on their distinguishing
# phrases alone ("memory.high set to", "memory.max cannot be read") anchored
# straight after "container memory: " matches neither — which is how a node
# genuinely in the `unconfirmed` band (a real parent memory.high with no
# memory.max window mounted, i.e. one not yet re-run through
# cgroup-parent-setup.sh) failed this assertion while doctor.sh was emitting
# exactly the right warning. `swap-unbounded` opens "this container's parent
# cgroup has memory.swap.max left unrestricted", distinct from both for the
# same reason.
assert_eq "the container-memory line always reports one of its verdicts" \
  "yes" "$(if grep -qE "container memory: (memory\.high is set|no cgroup ceiling|no cgroup v2 memory files|this container holds|this container's parent cgroup has memory\.high set to|this container's parent cgroup has a memory\.high ceiling, but its memory\.max cannot be read|this container's parent cgroup has memory\.swap\.max left unrestricted)" <<<"$out"; then echo yes; else echo no; fi)"

# --- Memory: a rising memory.events high delta on the parent (agent-ops#1305) -
#
# The verdict above needs a correctly configured ceiling before it can say
# anything useful; this check does not — it is a raw throttling counter, so it
# still fires on a livelocked or unconfirmed node, which is exactly the gap
# agent-ops#1305 fell through (`doctor.sh` reported `[ ok ]` for 75 minutes
# while the node throttled at ~96 events/second). MEMORY_CGROUP_PARENT_EVENTS
# points doctor.sh's own read (lib/memory.sh's `memory_cgroup_parent_events_high`)
# at a fixture rather than a real cgroup, and each run persists one sample to
# state_dir so the next run can take a delta.
# max_cgroup_throttle_per_minute: 0 keeps this block on the plain "any rise
# at all" rule it has always asserted — a real elapsed time between two
# subprocess runs is sub-second here, far too fast to assert a reliable
# rate against a real per-minute threshold; the rate-threshold path
# (requirement 2.0i) is asserted separately below, against a
# manually-seeded state file rather than a real elapsed window, for exactly
# that reason.
events_state_dir="$tmp/events-state-dir"
mkdir -p "$events_state_dir"
events_config="$tmp/events-config.json"
jq --arg sd "$events_state_dir" '.state_dir = $sd | .max_cgroup_throttle_per_minute = 0' "$base_config" > "$events_config"
events_fixture="$tmp/parent-memory.events"

run_doctor_events() {
  env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH \
    PATH="$stub_bin:$PATH" MEMORY_CGROUP_PARENT_EVENTS="$events_fixture" \
    bash "$DOCTOR" --config "$events_config" 2>&1
}

printf 'low 0\nhigh 1000\nmax 0\noom 0\noom_kill 0\n' > "$events_fixture"
out="$(run_doctor_events)"
events_state_file="$events_state_dir/.doctor-memory-events-high"
assert_eq "the first sample establishes a baseline, with no verdict to compare against yet" \
  "0" "$(grep -c 'memory.events high' <<<"$out")"
assert_eq "…and persists the sample for the next run" "1" \
  "$( [[ -f "$events_state_file" ]] && echo 1 || echo 0 )"
assert_contains "…the persisted sample carries the observed count" "1000" "$(cat "$events_state_file")"

printf 'low 0\nhigh 1500\nmax 0\noom 0\noom_kill 0\n' > "$events_fixture"
out="$(run_doctor_events)"
assert_contains "a rising delta warns, naming the count" \
  "container memory: the parent cgroup's memory.events high rose by 500" "$out"

printf 'low 0\nhigh 1500\nmax 0\noom 0\noom_kill 0\n' > "$events_fixture"
out="$(run_doctor_events)"
assert_contains "a flat delta is reported ok, not warned" \
  "[ ok ] container memory: the parent cgroup's memory.events high has not moved" "$out"

# --- Memory: the parent-cgroup throttle rate agrees with the configured
#     threshold (requirement 2.0i, agent-ops#2469) -------------------------
#
# A manually-seeded state file, 600s in the past, stands in for a real
# elapsed window — approximately a 500-event rise over 600s, roughly 50/min
# — asserted against two different thresholds rather than against two real
# subprocess runs whose own real elapsed time is too fast (sub-second) to
# assert a reliable per-minute rate against. The exact rate is deliberately
# not asserted: the wall-clock time between seeding this file and doctor.sh's
# own `date -u +%s` read is a few real seconds on a fast host and enough on a
# loaded CI runner to floor the computed rate a notch below the nominal
# value — the behaviour under test is the threshold comparison and wording,
# not the precise arithmetic (test/memory.test.sh's own
# memory_cgroup_throttle_rate_per_min assertions already pin that exactly,
# against synthetic readings with no real clock involved).
rate_state_dir="$tmp/rate-state-dir"
mkdir -p "$rate_state_dir"
rate_fixture="$tmp/rate-parent-memory.events"
printf 'low 0\nhigh 1500\nmax 0\noom 0\noom_kill 0\n' > "$rate_fixture"
rate_state_file="$rate_state_dir/.doctor-memory-events-high"
printf '%s %s\n' "$(( $(date -u +%s) - 600 ))" "1000" > "$rate_state_file"

run_doctor_rate() {
  local threshold="$1" config="$2"
  jq --arg sd "$rate_state_dir" --argjson t "$threshold" \
    '.state_dir = $sd | .max_cgroup_throttle_per_minute = $t' "$base_config" > "$config"
  env -u PULLWRIGHT_APPROVER_APP_ID -u PULLWRIGHT_APPROVER_INSTALLATION_ID -u PULLWRIGHT_APPROVER_INSTALLATION_IDS -u PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH -u PULLWRIGHT_AUTHOR_APP_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_ID -u PULLWRIGHT_AUTHOR_INSTALLATION_IDS -u PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH \
    PATH="$stub_bin:$PATH" MEMORY_CGROUP_PARENT_EVENTS="$rate_fixture" \
    bash "$DOCTOR" --config "$config" 2>&1
}

out="$(run_doctor_rate 10 "$tmp/rate-config-low.json")"
assert_contains "a rate (~50/min) above a low threshold (10/min) warns, naming the rate" \
  "the parent cgroup's memory.events high rose at" "$out"
assert_contains "…and names the configured threshold" "above the 10/min this node allows" "$out"

printf '%s %s\n' "$(( $(date -u +%s) - 600 ))" "1000" > "$rate_state_file"
out="$(run_doctor_rate 10000 "$tmp/rate-config-high.json")"
assert_contains "the same rate (~50/min) at or below a high threshold (10000/min) is reported ok" \
  "[ ok ] container memory: the parent cgroup's memory.events high rate is" "$out"
assert_contains "…naming the requirement 2.0i floor it stayed under" \
  "requirement 2.0i floor of 10000/min" "$out"

# --- shellcheck ---

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -x "$DOCTOR" >/dev/null; then
    pass "scripts/doctor.sh is shellcheck-clean"
  else
    printf 'FAIL - scripts/doctor.sh is shellcheck-clean\n'
    shellcheck -x "$DOCTOR"
    failures=$(( failures + 1 ))
  fi
else
  printf 'skip - shellcheck not on PATH\n'
fi

printf '\n'
if (( failures > 0 )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
