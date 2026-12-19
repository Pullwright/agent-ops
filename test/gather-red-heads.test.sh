#!/usr/bin/env bash
#
# test/gather-red-heads.test.sh — regression test for the candidate rule of
# scripts/gather-red-heads.sh (issue #3048).
#
# The rule decides which of *our own* open, non-draft, non-conflicting pull
# requests have gone red on a required check after their last review round
# was already answered, and it has the same two dangerous directions every
# finishing source in this codebase has:
#   - too eager, and it offers a head whose checks are still settling
#     (`pending`), or one too young for every required context to have
#     reported yet, as if the rollup were final;
#   - too shy, and a genuinely broken pull request sits forever looking like
#     any other open PR, occupying a back-pressure slot while every other
#     source reports it healthy — exactly what left PR #2924 red for 17 days.
# The terminal-bucket-plus-at-least-one-failure gate, the ten-minute settle
# delay, and the `mergeable != CONFLICTING` partition against requirement 3g
# are what hold the line. Keep this in step with the filters in the script.
#
# A fourth gate mirrors scripts/gather-dequeued.sh's own answered clause: a
# fix push changes the head SHA and so, unlike a dequeue, naturally clears the
# condition for the *new* head (its required checks restart at `pending`) —
# but the clause still stops an Implementer's non-fixing reply (a rerun
# request, "could not reproduce") from reopening the *same* ref the moment a
# rerun resettles red. Its assertions below are the ones to be most careful
# with.
#
# The candidate rule is exercised for real, through RED_HEADS_GH, against a
# stub `gh` combining a `pr list` fixture (the "ours" listing), a `pr checks`
# fixture (the required-checks rollup) and an `api repos/.../commits/<sha>`
# fixture (the settle-delay clock) — the same combined-stub technique
# test/gather-dequeued.test.sh already uses.
#
# Run directly:
#
#   ./test/gather-red-heads.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=lib/handoff.sh
. "$SCRIPT_DIR/lib/handoff.sh"

failures=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected: %s\n     actual:   %s\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}

# --- The "ours" filter: which open PRs might even be in scope? -------------
prs='[
  {"number": 90, "isDraft": false, "mergeable": "MERGEABLE",   "headRefName": "agent/td1-fix"},
  {"number": 91, "isDraft": true,  "mergeable": "MERGEABLE",   "headRefName": "agent/td2-fix"},
  {"number": 92, "isDraft": false, "mergeable": "CONFLICTING", "headRefName": "agent/td3-fix"},
  {"number": 93, "isDraft": false, "mergeable": "UNKNOWN",     "headRefName": "agent/td4-fix"},
  {"number": 94, "isDraft": false, "mergeable": "MERGEABLE",   "headRefName": "feature/a-humans-branch"}
]'

candidate_filter() {
  jq -c '[.[] | select(.isDraft | not)
              | select(.mergeable != "CONFLICTING")
              | select(.headRefName | startswith("agent/"))
              | .number]' <<<"$prs"
}

assert_eq "open, non-draft, non-CONFLICTING, ours-by-branch PRs pass the ours filter" \
  "[90,93]" "$(candidate_filter)"

# - #91 draft: a draft is this system's own claim marker (abandoned-drafts'
#   source), never a red-head candidate.
# - #92 CONFLICTING: requirement 3g's own candidate — the two rules must
#   never both admit the same PR head.
# - #93 UNKNOWN: accepted here, unlike gather-dequeued.sh's stricter
#   MERGEABLE-only test — see the script's own "Why this source and
#   merge-conflicts never overlap".
# - #94 human branch: only agent/ branches are ours.
assert_eq "a draft PR is never a red-head candidate" \
  "0" "$(jq '[.[] | select(.number == 91) | select(.isDraft | not)] | length' <<<"$prs")"
assert_eq "a CONFLICTING PR is never a red-head candidate — that is merge-conflicts' alone" \
  "0" "$(jq '[.[] | select(.number == 92) | select(.mergeable != "CONFLICTING")] | length' <<<"$prs")"
assert_eq "an UNKNOWN-mergeability PR still passes the ours filter — unlike dequeued's stricter gate" \
  "1" "$(jq '[.[] | select(.number == 93) | select(.mergeable != "CONFLICTING")] | length' <<<"$prs")"
assert_eq "a human's own branch is never ours to fix" \
  "0" "$(jq '[.[] | select(.number == 94) | select(.headRefName | startswith("agent/"))] | length' <<<"$prs")"

# --- The ref: scoped to the head SHA, identically to gather-dequeued.sh ----
ref_of() { jq -r '"pr-\(.number)-redhead-\(.head_sha[0:12])"' <<<"$1"; }
assert_eq "the ref pins to the PR number and the head SHA's first 12 chars" \
  "pr-90-redhead-1a2b3c4d5e6f" \
  "$(ref_of '{"number": 90, "head_sha": "1a2b3c4d5e6f7a8b9c0d"}')"
assert_eq "a fresh push (a fix, or anyone else's) yields a different ref no old block covers" \
  "pr-90-redhead-ffffffffffff" \
  "$(ref_of '{"number": 90, "head_sha": "ffffffffffffaaaa1111"}')"

# --- Exercised for real: the script against a combined stub gh -------------
#
# $tmp_dir/prlist.json   the `gh pr list --json ...` payload
# $tmp_dir/commits.json  {"<sha>": "<committer-date>"|absent}; absent makes
#                        the head-commit-date read fail, exactly as a real
#                        `gh api` failure would.
# $tmp_dir/checks.json   {"<number>": [ {name, bucket, link, completedAt}, … ] | absent}
#                        absent (or an empty array) makes the required-checks
#                        read behave like "no required checks" — not a
#                        candidate, never read as "head is green".
# $tmp_dir/reviews.json  {"<number>": [ {submitted_at, body}, … ]}
# $tmp_dir/comments.json {"<number>": [ {created_at, body}, … ]}
#                        the answered clause's two reads, on the same terms
#                        test/gather-dequeued.test.sh already documents.
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

cat > "$tmp_dir/gh" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"

if [[ "$1 $2" == "pr list" ]]; then
  cat "$d/prlist.json"
  exit 0
fi

if [[ "$1 $2" == "pr checks" ]]; then
  number="$3"
  entries="$(jq -c --arg n "$number" '.[$n] // empty' "$d/checks.json" 2>/dev/null)"
  [[ -n "$entries" ]] || exit 1
  jq -c '.' <<<"$entries"
  exit 0
fi

if [[ "$1" == "api" && "$2" == repos/*/commits/* ]]; then
  sha="${2##*/commits/}"
  date_val="$(jq -r --arg s "$sha" '.[$s] // empty' "$d/commits.json" 2>/dev/null)"
  [[ -n "$date_val" ]] || exit 1
  # Real `gh api --jq` prints a scalar filter's result raw, the same as
  # `jq -r` — no surrounding quotes — which is what the script's own
  # `[[ -n "$committed_at" ]]` test against this call's output depends on.
  printf '%s\n' "$date_val"
  exit 0
fi

# The answered clause's reads: `api repos/<slug>/pulls/<n>/reviews` and
# `api repos/<slug>/issues/<n>/comments`, each with --paginate --jq. Real `gh`
# applies the filter per page and streams one object per line; so does this.
if [[ "$1" == "api" && "$2" == repos/*/pulls/*/reviews ]] \
   || [[ "$1" == "api" && "$2" == repos/*/issues/*/comments ]]; then
  case "$2" in
    */pulls/*) fixture="$d/reviews.json";  number="${2#*/pulls/}"; number="${number%/reviews}" ;;
    *)         fixture="$d/comments.json"; number="${2#*/issues/}"; number="${number%/comments}" ;;
  esac
  entries="$(jq -c --arg n "$number" '.[$n] // empty' "$fixture" 2>/dev/null)"
  [[ -n "$entries" ]] || exit 1
  jqfilter="" prev=""
  for a in "$@"; do
    [[ "$prev" == "--jq" ]] && jqfilter="$a"
    prev="$a"
  done
  jq -c "$jqfilter" <<<"$entries"
  exit 0
fi

exit 1
STUB
chmod +x "$tmp_dir/gh"

pr_entry() {  # <number> <headRefName> <mergeable> <isDraft> [updatedAt]
  jq -nc --argjson n "$1" --arg h "$2" --arg m "$3" --argjson d "$4" --arg sha "sha${1}00000000" \
    --arg u "${5:-2026-08-01T00:00:00Z}" \
    '{number: $n, title: ("fix " + ($n|tostring)), headRefName: $h, headRefOid: $sha,
      baseRefName: "main", isDraft: $d, mergeable: $m,
      updatedAt: $u, url: ("https://github.com/o/r/pull/" + ($n|tostring)),
      body: "body"}'
}

marker() {  # <actor>
  printf '<!-- agent-ops:pipeline-comment cycle=20261205T010000Z-n-1 actor=%s -->' "$1"
}

# Fixture: PRs exercising every gate at once, plus the six cases issue #3048's
# body names.
#   200 MERGEABLE, one required check `fail`, old enough, never answered
#       -> candidate ("head red -> gathered")
#   201 MERGEABLE, every required check `pass`                           -> not a candidate ("head green -> not gathered")
#   202 draft, every required check `fail`                               -> excluded by the "ours" filter ("draft -> not gathered")
#   203 MERGEABLE, every required check `pass` (the merge-group-dequeue-
#       with-a-green-head shape — this script reads no merge-queue state at
#       all, so a green head here is indistinguishable from #201's case,
#       which is the non-overlap the header's "Why this source and dequeued
#       never overlap" section describes) -> not a candidate
#   204 CONFLICTING, every required check `fail`                         -> not a candidate ("conflicting -> not gathered")
#   205 MERGEABLE, every required check `fail`, head commit less than ten
#       minutes old                                                      -> not a candidate (settle delay)
#   206 MERGEABLE, one required check still `pending`, one `fail`        -> not a candidate (not yet terminal)
#   207 MERGEABLE, one required check `fail`, implementer's marked reply
#       AFTER red_since                                                  -> not a candidate (answered)
#   208 MERGEABLE, one required check `fail`, the same reply BEFORE
#       red_since (a later rerun resettled red since)                    -> candidate (re-opened)
#   209 MERGEABLE, one required check `cancel` (never `fail` itself)      -> candidate (cancel counts as a failure signal)
#   210 MERGEABLE, no required checks configured at all                  -> not a candidate (never read as "head is green")
#
# 200 and 208 are the two candidates alongside 209; their `red_since` order is
# deliberately the reverse of their `updatedAt` order, so the closing sort
# cannot pass by accident on either field.
jq -nc \
  --argjson p200 "$(pr_entry 200 agent/td200 MERGEABLE false 2026-08-20T00:00:00Z)" \
  --argjson p201 "$(pr_entry 201 agent/td201 MERGEABLE false)" \
  --argjson p202 "$(pr_entry 202 agent/td202 MERGEABLE true)" \
  --argjson p203 "$(pr_entry 203 agent/td203 MERGEABLE false)" \
  --argjson p204 "$(pr_entry 204 agent/td204 CONFLICTING false)" \
  --argjson p205 "$(pr_entry 205 agent/td205 MERGEABLE false)" \
  --argjson p206 "$(pr_entry 206 agent/td206 MERGEABLE false)" \
  --argjson p207 "$(pr_entry 207 agent/td207 MERGEABLE false)" \
  --argjson p208 "$(pr_entry 208 agent/td208 MERGEABLE false 2026-07-01T00:00:00Z)" \
  --argjson p209 "$(pr_entry 209 agent/td209 MERGEABLE false 2026-08-19T00:00:00Z)" \
  --argjson p210 "$(pr_entry 210 agent/td210 MERGEABLE false)" \
  '[$p200, $p201, $p202, $p203, $p204, $p205, $p206, $p207, $p208, $p209, $p210]' > "$tmp_dir/prlist.json"

# Commit dates: every head is comfortably more than ten minutes old (this
# fixture is fixed to 2026, read against a real clock long since past it),
# except #205's, read fresh off the clock so it is always inside the window
# whenever this test actually runs.
recent="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
jq -nc --arg recent "$recent" '{
  "sha20000000000": "2026-08-14T00:00:00Z",
  "sha20100000000": "2026-08-14T00:00:00Z",
  "sha20300000000": "2026-08-14T00:00:00Z",
  "sha20400000000": "2026-08-14T00:00:00Z",
  "sha20500000000": $recent,
  "sha20600000000": "2026-08-14T00:00:00Z",
  "sha20700000000": "2026-08-14T00:00:00Z",
  "sha20800000000": "2026-08-14T00:00:00Z",
  "sha20900000000": "2026-08-14T00:00:00Z",
  "sha21000000000": "2026-08-14T00:00:00Z"
}' > "$tmp_dir/commits.json"
# #202 is excluded by the "ours" filter before a commit-date read is ever
# made, so it carries none here — proving the script never needs one.

jq -nc '{
  "200": [{name: "build", bucket: "fail", link: "https://x/1", completedAt: "2026-08-14T01:00:00Z"}],
  "201": [{name: "build", bucket: "pass", link: "https://x/2", completedAt: "2026-08-14T01:00:00Z"}],
  "203": [{name: "build", bucket: "pass", link: "https://x/3", completedAt: "2026-08-14T01:00:00Z"}],
  "204": [{name: "build", bucket: "fail", link: "https://x/4", completedAt: "2026-08-14T01:00:00Z"}],
  "205": [{name: "build", bucket: "fail", link: "https://x/5", completedAt: "2026-08-14T01:00:00Z"}],
  "206": [{name: "build", bucket: "fail", link: "https://x/6", completedAt: "2026-08-14T01:00:00Z"},
          {name: "lint",  bucket: "pending", link: "https://x/6b", completedAt: null}],
  "207": [{name: "build", bucket: "fail", link: "https://x/7", completedAt: "2026-08-14T01:00:00Z"}],
  "208": [{name: "build", bucket: "fail", link: "https://x/8", completedAt: "2026-08-13T01:00:00Z"}],
  "209": [{name: "build", bucket: "cancel", link: "https://x/9", completedAt: "2026-08-15T01:00:00Z"}]
}' > "$tmp_dir/checks.json"
# #210 is deliberately absent — "no required checks at all" fails the read,
# exactly as a repository configuring none would, never read as "head is
# green".

# Reviews: every PR has an empty (but readable) review list in this fixture.
jq -nc '{"200": [], "201": [], "203": [], "204": [], "205": [], "206": [], "207": [], "208": [], "209": [], "210": []}' \
  > "$tmp_dir/reviews.json"

# Comments: the answered clause's other half.
jq -nc --arg impl "$(marker implementer)" '{
  "200": [], "201": [], "203": [], "204": [], "205": [], "206": [], "209": [], "210": [],
  "207": [{created_at: "2026-08-14T02:00:00Z", body: ("Fixed it.\n\n" + $impl)}],
  "208": [{created_at: "2026-08-12T02:00:00Z", body: ("Fixed it.\n\n" + $impl)}]
}' > "$tmp_dir/comments.json"

out="$(RED_HEADS_GH="$tmp_dir/gh" "$SCRIPT_DIR/scripts/gather-red-heads.sh" "o/r" "autonomous-agent" "agent/" 2>"$tmp_dir/stderr")"

assert_eq "gather-red-heads.sh exits with a valid JSON array" \
  "array" "$(jq -r 'type' <<<"$out" 2>/dev/null || echo "not-json")"
assert_eq "only the terminal, settled, failing, unanswered heads are candidates" \
  "[208,200,209]" "$(jq -c '[.[].number]' <<<"$out")"
assert_eq "the candidate carries source, ref, red_since and the failing check(s)" \
  '{"source":"red-heads","ref":"pr-200-redhead-sha200000000","red_since":"2026-08-14T01:00:00Z"}' \
  "$(jq -c '.[] | select(.number == 200) | {source, ref, red_since}' <<<"$out")"
assert_eq "the failing_checks field names the failed required check" \
  "build" "$(jq -r '.[] | select(.number == 200) | .failing_checks[0].name' <<<"$out")"

# --- The six cases issue #3048's body names ---------------------------------
assert_eq "head green -> not gathered" \
  "0" "$(jq '[.[] | select(.number == 201)] | length' <<<"$out")"
assert_eq "draft -> not gathered (that is abandoned-drafts')" \
  "0" "$(jq '[.[] | select(.number == 202)] | length' <<<"$out")"
assert_eq "a merge-group dequeue's own green head reads identically to an ordinary green head here -> not gathered" \
  "0" "$(jq '[.[] | select(.number == 203)] | length' <<<"$out")"
assert_eq "conflicting -> not gathered (that is requirement 3g's)" \
  "0" "$(jq '[.[] | select(.number == 204)] | length' <<<"$out")"
assert_eq "a head younger than the ten-minute settle delay -> not gathered" \
  "0" "$(jq '[.[] | select(.number == 205)] | length' <<<"$out")"
assert_eq "a still-pending required check -> not gathered (not yet terminal)" \
  "0" "$(jq '[.[] | select(.number == 206)] | length' <<<"$out")"
assert_eq "no required checks configured at all -> not gathered, never read as green" \
  "0" "$(jq '[.[] | select(.number == 210)] | length' <<<"$out")"

# --- The answered clause ----------------------------------------------------
assert_eq "a red state the Implementer has already answered is not a candidate" \
  "0" "$(jq '[.[] | select(.number == 207)] | length' <<<"$out")"
assert_eq "the same reply BEFORE red_since does not answer it — a later rerun re-opens candidacy" \
  "1" "$(jq '[.[] | select(.number == 208)] | length' <<<"$out")"
assert_eq "a cancel bucket counts as a failure signal exactly like fail" \
  "1" "$(jq '[.[] | select(.number == 209)] | length' <<<"$out")"

# --- Ordering: by red_since, not updated_at ---------------------------------
#
# #208 settled red first (2026-08-13) but has the oldest `updatedAt`
# (2026-07-01); #209 settled red last (2026-08-15) but has a newer
# `updatedAt` (2026-08-19) than #200's (2026-08-20) is not actually newer —
# ordering on `updated_at` would not reproduce the same order as `red_since`.
assert_eq "candidates are ordered longest-red first" \
  "[208,200,209]" "$(jq -c '[.[].number]' <<<"$out")"
assert_eq "…which is not the order updated_at would have given" \
  "[208,209,200]" "$(jq -c '[sort_by(.updated_at)[].number]' <<<"$out")"

# --- A fresh push mints a new ref --------------------------------------------
#
# The head SHA this cycle's own gather reads is the only thing the ref is
# scoped to: a later push at the same PR number yields a different ref that
# no block recorded against the old one covers (requirement 3z's own
# reasoning, mirrored verbatim — see the script's own header).
assert_eq "a fresh push yields a new ref at the same PR number" \
  "pr-200-redhead-shaafter0000" \
  "$(ref_of '{"number": 200, "head_sha": "shaafter00001111"}')"

# --- Fails safe --------------------------------------------------------------
empty_out="$(RED_HEADS_GH="$tmp_dir/gh-missing" "$SCRIPT_DIR/scripts/gather-red-heads.sh" "o/r" "autonomous-agent" "agent/" 2>/dev/null)"
assert_eq "an unreachable gh degrades to an empty array, exit 0" \
  "[]" "$empty_out"

if (( failures > 0 )); then
  printf '\n%d assertion(s) FAILED\n' "$failures"
  exit 1
fi
printf '\nAll assertions passed.\n'
