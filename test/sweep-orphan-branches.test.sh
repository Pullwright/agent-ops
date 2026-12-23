#!/usr/bin/env bash
#
# test/sweep-orphan-branches.test.sh — an orphaned claim branch is put back in
# front of the pipeline (requirement 17b, acceptance check 7b).
#
# What this guards: an Implementer that pushes commits and dies before its
# draft PR exists leaves a moved ref no machinery can see — the gc keeps it
# (pushed work is never deleted), the abandoned-drafts gatherer lists PRs, not
# branches, and every later claim 422s against it. The item is wedged forever
# and nothing says so. The sweep's whole value is in its guards, each of which
# fails in a different direction if lost:
#
#   open PR          the ordinary machinery owns it — touch nothing
#   registry entry   a live claim — touch nothing
#   registry error   an unanswered question (only a clean 404 proves absence,
#                    TD-PPagop-26080201's lesson) — touch nothing, say so
#   young tip        someone may still be working — wait
#   ahead > 0        the work becomes a draft PR the abandoned-drafts source
#                    recovers; the label it keys on must be on it
#   ahead == 0       the ref was only ever the claim, and the claim is dead
#   deliberate       a closed, unmerged PR the pipeline itself retired —
#   retirement       `obsolete`-labelled, or named by a logged
#                    draft-obsolete-flagged/void-object-closed event — is
#                    deleted, never recovered (agent-ops#2923); a closed,
#                    unmerged PR with neither signal — an ordinary human
#                    decline — is left untouched and skipped instead of
#                    recovered (issue #1162)
#   the cap          a backlog surfaces a few per cycle, and the overflow is
#                    reported, never silent
#
# `gh` is a stub on PATH via SWEEP_GH; no network.
#
# Run directly: ./test/sweep-orphan-branches.test.sh — exit 0 iff all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWEEP="$SCRIPT_DIR/scripts/sweep-orphan-branches.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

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

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:   %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:   %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

# --- The config the sweep reads --------------------------------------------------
config="$tmp_dir/config.json"
jq -n '{branch_prefix: "agent/", pr_label: "autonomous-agent",
        abandoned_draft_after_hours: 3,
        state_repo: "Poetic-Poems/agent-ops-state"}' > "$config"

# --- The stub gh -----------------------------------------------------------------
# Dispatches on the argument shape the sweep actually uses, serving fixtures
# from $SWEEP_STUB_DIR and recording every call in calls.log. File names take
# the branch with `/` flattened to `_`.
stub="$tmp_dir/gh"
cat > "$stub" <<'STUB'
#!/usr/bin/env bash
S="$SWEEP_STUB_DIR"
printf '%s\n' "$*" >> "$S/calls.log"
args="$*"
flat() { local b="$1"; printf '%s' "${b//\//_}"; }
case "$args" in
  "api repos/x/y --jq .default_branch")
    echo main; exit 0 ;;
  "api repos/x/y/git/matching-refs/heads/"*)
    p="${args##*matching-refs/heads/}"; p="${p%% *}"
    f="$S/refs-$(flat "$p")tsv"
    [[ -f "$f" ]] && cat "$f"
    exit 0 ;;
  "pr list -R x/y --head "*)
    b="${args##*--head }"; b="${b%% *}"
    if [[ "$args" == *"--json number,state,labels,closedAt"* ]]; then
      if [[ -f "$S/fail-closed-detail-pr-list-$(flat "$b")" ]]; then exit 1; fi
      f="$S/closed-detail-$(flat "$b").json"
      if [[ -f "$f" ]]; then cat "$f"; else echo '[]'; fi
      exit 0
    fi
    if [[ "$args" == *"--state open"* ]]; then st=open
    elif [[ "$args" == *"--state merged"* ]]; then st=merged
    elif [[ "$args" == *"--state closed"* ]]; then st=closed
    else echo "stub gh: pr list without a recognised --state: $args" >&2; exit 1
    fi
    if [[ -f "$S/fail-$st-pr-list-$(flat "$b")" ]]; then exit 1; fi
    n=0
    [[ -f "$S/prs-$st-$(flat "$b")" ]] && n="$(cat "$S/prs-$st-$(flat "$b")")"
    # `gh pr list --state closed` is `states: [CLOSED, MERGED]` — GitHub's
    # own "Closed" tab, merged pull requests included. Model that faithfully,
    # so a caller that does not filter the listing down to `.state ==
    # "CLOSED"` itself sees this branch's merged pull requests in the count
    # too, exactly as it would against the real `gh`.
    if [[ "$st" == closed && "$args" != *'select(.state == "CLOSED")'* ]]; then
      m=0
      [[ -f "$S/prs-merged-$(flat "$b")" ]] && m="$(cat "$S/prs-merged-$(flat "$b")")"
      n=$(( n + m ))
    fi
    echo "$n"
    exit 0 ;;
  "api repos/Poetic-Poems/agent-ops-state/contents/claims/x__y/"*)
    b="${args##*claims/x__y/}"; b="${b%%.json*}"
    if [[ -f "$S/registry-500-$b" ]]; then
      echo "gh: HTTP 500 something broke" >&2; exit 1
    elif [[ -f "$S/registry-$b" ]]; then
      echo '{"content":"e30="}'; exit 0
    else
      echo "gh: Not Found (HTTP 404)" >&2; exit 1
    fi ;;
  "api repos/x/y/contents/tech-debt/"*)
    id="${args##*contents/tech-debt/}"; id="${id%%.md\?ref=*}"
    if [[ -f "$S/contents-500-$id" ]]; then
      echo "gh: HTTP 500 something broke" >&2; exit 1
    elif [[ -f "$S/contents-$id" ]]; then
      echo '{"content":"e30="}'; exit 0
    else
      echo "gh: Not Found (HTTP 404)" >&2; exit 1
    fi ;;
  "api repos/x/y/commits/"*)
    sha="${args##*commits/}"; sha="${sha%% *}"
    if [[ -f "$S/date-$sha" ]]; then cat "$S/date-$sha"; exit 0; fi
    exit 1 ;;
  "api repos/x/y/compare/main..."*)
    b="${args##*compare/main...}"; b="${b%% *}"
    f="$S/compare-$(flat "$b").json"
    if [[ -f "$f" ]]; then cat "$f"; exit 0; fi
    exit 1 ;;
  "api repos/x/y/pulls?state=closed&sort=updated&direction=desc&per_page=100")
    if [[ -f "$S/fail-rivals" ]]; then exit 1; fi
    if [[ -f "$S/rivals.json" ]]; then cat "$S/rivals.json"; else echo '[]'; fi
    exit 0 ;;
  "api -X DELETE repos/x/y/git/refs/heads/"*)
    exit 0 ;;
  "pr create -R x/y --draft --head "*)
    b="${args##*--head }"; b="${b%% *}"
    if [[ -f "$S/fail-labelled-create" && "$args" == *"--label"* ]]; then
      exit 1
    fi
    echo "https://github.com/x/y/pull/9$(flat "$b" | cksum | cut -c1-2)"
    exit 0 ;;
  *)
    echo "stub gh: unexpected call: $args" >&2; exit 1 ;;
esac
STUB
chmod +x "$stub"

# compare_fixture DIR BRANCH AHEAD [FIRST-COMMIT-DATE] — writes the compare
# endpoint's full JSON payload the sweep now reads once for both `ahead_by`
# and (when about to recover) the branch's first commit date.
compare_fixture() {
  local dir="$1" branch="$2" ahead="$3" date="${4:-}"
  local flat="${branch//\//_}"
  if [[ -n "$date" ]]; then
    jq -n --argjson a "$ahead" --arg d "$date" \
      '{ahead_by: $a, commits: [{commit: {committer: {date: $d}}}]}' \
      > "$dir/compare-$flat.json"
  else
    jq -n --argjson a "$ahead" '{ahead_by: $a, commits: []}' \
      > "$dir/compare-$flat.json"
  fi
}

stale=2020-01-01T00:00:00Z
fresh="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# run_sweep CASE_DIR [UNION_LOG] — invoke the sweep against that fixture
# dir, optionally handing it a union log (agent-ops#2923's
# draft-obsolete-flagged/void-object-closed events).
run_sweep() {
  SWEEP_STUB_DIR="$1" SWEEP_GH="$stub" AGENT_OPS_CONFIG="$config" \
    bash "$SWEEP" x/y "${2:-}"
}

# --- Case 1: every guard, one branch each ---------------------------------------
c="$tmp_dir/guards"; mkdir -p "$c"
printf 'agent/open-pr\tsha1\nagent/claimed\tsha2\nagent/reg-err\tsha3\nagent/fresh\tsha4\nagent/moved\tsha5\nagent/empty\tsha6\n' > "$c/refs-agent_tsv"
echo 1 > "$c/prs-open-agent_open-pr"
touch "$c/registry-agent__claimed"
touch "$c/registry-500-agent__reg-err"
for s in sha1 sha2 sha3 sha5 sha6; do echo "$stale" > "$c/date-$s"; done
echo "$fresh" > "$c/date-sha4"
compare_fixture "$c" agent/moved 2 "$stale"
compare_fixture "$c" agent/empty 0

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"

assert_eq "a stale moved orphan is recovered as a draft PR" \
  '{"action":"recovered","branch":"agent/moved","pr_url":"https://github.com/x/y/pull/9'"$(printf 'agent_moved' | cksum | cut -c1-2)"'","ahead_by":2}' \
  "$(jq -c 'select(.action == "recovered")' <<<"$out")"
assert_contains "and the draft carries the abandoned-drafts label" \
  "pr create -R x/y --draft --head agent/moved --base main --title chore(recover): resume orphaned branch agent/moved" \
  "$calls"
assert_contains "with the label the gatherer keys on" \
  "--label autonomous-agent" "$calls"
assert_eq "a stale empty orphan's ref is released" \
  '{"action":"released","branch":"agent/empty"}' \
  "$(jq -c 'select(.action == "released")' <<<"$out")"
assert_contains "by deleting the ref" \
  "api -X DELETE repos/x/y/git/refs/heads/agent/empty" "$calls"

assert_not_contains "a branch with an open PR is left alone" "agent/open-pr" \
  "$(jq -c 'select(.action != "warning")' <<<"$out")"
assert_not_contains "a branch with a live registry entry is left alone" "agent/claimed" "$out"
assert_not_contains "and its tip is never even dated" \
  "api repos/x/y/commits/sha2" "$calls"
assert_not_contains "a branch younger than the threshold is left alone" "agent/fresh" "$out"
assert_eq "a registry error that is not 404 warns and touches nothing" \
  '{"action":"warning","branch":"agent/reg-err","detail":"registry read failed with something other than 404 — leaving it alone"}' \
  "$(jq -c 'select(.action == "warning")' <<<"$out")"
assert_not_contains "so no compare, delete or create ever mentions it" \
  "agent/reg-err" "$(grep -vE '^(api repos/Poetic-Poems|pr list)' "$c/calls.log")"

# --- Case 2: the per-run cap ----------------------------------------------------
c="$tmp_dir/cap"; mkdir -p "$c"
: > "$c/refs-td_tsv"
for i in 1 2 3 4 5; do
  printf 'agent/orphan-%s\tsha-%s\n' "$i" "$i" >> "$c/refs-agent_tsv"
  echo "$stale" > "$c/date-sha-$i"
  compare_fixture "$c" "agent/orphan-$i" 1 "$stale"
done

out="$(run_sweep "$c")"
assert_eq "a backlog past the cap acts on the cap's worth" \
  "3" "$(jq -c 'select(.action == "recovered")' <<<"$out" | wc -l | tr -d ' ')"
assert_eq "and reports the remainder rather than staying silent" \
  '{"action":"deferred","remaining":2}' \
  "$(jq -c 'select(.action == "deferred")' <<<"$out")"

# --- Case 3: the label fallback -------------------------------------------------
c="$tmp_dir/label"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/unlabelled\tsha-u\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-u"
compare_fixture "$c" agent/unlabelled 1 "$stale"
touch "$c/fail-labelled-create"

out="$(run_sweep "$c")"
assert_eq "a repo without the label still gets its work back" \
  "agent/unlabelled" "$(jq -r 'select(.action == "recovered") | .branch' <<<"$out")"
assert_contains "and the fallback is loud about the gatherer's blindness" \
  "recovered without the autonomous-agent label" \
  "$(jq -r 'select(.action == "warning") | .detail' <<<"$out")"

# --- Case 4: a squash-merged branch never left `ahead_by` -----------------------
# Every repo here squash-merges, so a branch's own commits never enter the
# default branch's history: `ahead_by` stays positive forever even though the
# work already landed. A merged PR against the head is what tells the sweep
# this is a leftover ref, not unrecovered work (issue #302).
c="$tmp_dir/merged-leftover"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/landed\tsha-landed\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-landed"
compare_fixture "$c" agent/landed 4
echo 1 > "$c/prs-merged-agent_landed"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a squash-merged leftover is released, not recovered" \
  '{"action":"released","branch":"agent/landed"}' \
  "$(jq -c 'select(.branch == "agent/landed")' <<<"$out")"
assert_contains "by deleting the ref" \
  "api -X DELETE repos/x/y/git/refs/heads/agent/landed" "$calls"
assert_not_contains "and no recovery draft is ever opened for it" \
  "pr create" "$(grep 'agent/landed' "$c/calls.log" || true)"

# --- Case 5: the merged-PR check itself is fail-closed ---------------------------
c="$tmp_dir/merged-check-fails"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/unknown\tsha-unknown\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-unknown"
compare_fixture "$c" agent/unknown 3
touch "$c/fail-merged-pr-list-agent_unknown"

out="$(run_sweep "$c")"
assert_eq "a merged-PR check that errors warns rather than guessing" \
  '{"action":"warning","branch":"agent/unknown","detail":"could not check for a merged PR — leaving it alone"}' \
  "$(jq -c 'select(.branch == "agent/unknown")' <<<"$out")"

# --- Case 6: superseded by a rival branch that landed the same work (issue #500) --
# The exact PR #370 shape: this orphan lost a race to a rival that merged
# after the orphan's first commit — its work is not unrecovered, it is
# already on the default branch under a different head.
c="$tmp_dir/superseded"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/human-visibility-16d187652d3f\tsha-loser\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-loser"
compare_fixture "$c" agent/human-visibility-16d187652d3f 2 2026-08-13T21:39:00Z
jq -n '[{head: {ref: "agent/human-visibility-1a87f76d0cd3"},
         merged_at: "2026-08-13T21:47:49Z",
         html_url: "https://github.com/x/y/pull/358"}]' > "$c/rivals.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a branch superseded by a rival is released, not recovered" \
  '{"action":"released","branch":"agent/human-visibility-16d187652d3f","reason":"superseded","superseded_by":"https://github.com/x/y/pull/358"}' \
  "$(jq -c 'select(.branch == "agent/human-visibility-16d187652d3f")' <<<"$out")"
assert_contains "by deleting the ref" \
  "api -X DELETE repos/x/y/git/refs/heads/agent/human-visibility-16d187652d3f" "$calls"
assert_not_contains "and no recovery draft is ever opened for it" \
  "pr create" "$(grep 'human-visibility-16d187652d3f' "$c/calls.log" || true)"

# --- Case 7: superseded, tech-debt id stems ---------------------------------------
# A claim branch reduces to its bare ID whether or not a random suffix
# is present — the algorithm strips the prefix and the suffix independently,
# so a loser carrying a suffix must still match a winner that never had one.
c="$tmp_dir/superseded-td-stem"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/TD26051201-1a87f76d0cd3\tsha-td-loser\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-td-loser"
compare_fixture "$c" agent/TD26051201-1a87f76d0cd3 1 2026-08-10T00:00:00Z
jq -n '[{head: {ref: "agent/TD26051201"},
         merged_at: "2026-08-11T00:00:00Z",
         html_url: "https://github.com/x/y/pull/400"}]' > "$c/rivals.json"

out="$(run_sweep "$c")"
assert_eq "a loser is matched to a suffix-less winner by bare ID" \
  '{"action":"released","branch":"agent/TD26051201-1a87f76d0cd3","reason":"superseded","superseded_by":"https://github.com/x/y/pull/400"}' \
  "$(jq -c 'select(.branch == "agent/TD26051201-1a87f76d0cd3")' <<<"$out")"

# --- Case 8: a same-stem rival that merged before this branch even started -------
# Coincidence, not a race: a same-named rival that merged before this
# branch's own first commit cannot be what superseded it, so this is still
# unrecovered work and gets the ordinary recovery draft.
c="$tmp_dir/rival-too-old"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/foo-aaaaaaaaaaaa\tsha-foo\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-foo"
compare_fixture "$c" agent/foo-aaaaaaaaaaaa 1 2026-08-13T22:00:00Z
jq -n '[{head: {ref: "agent/foo-bbbbbbbbbbbb"},
         merged_at: "2026-08-13T20:00:00Z",
         html_url: "https://github.com/x/y/pull/500"}]' > "$c/rivals.json"

out="$(run_sweep "$c")"
assert_eq "a rival that merged before this branch started does not supersede it" \
  "agent/foo-aaaaaaaaaaaa" \
  "$(jq -r 'select(.action == "recovered") | .branch' <<<"$out")"

# --- Case 9: the rival lookup itself fails ----------------------------------------
# Unlike every guard above this one does not leave the ref untouched on an
# unanswered question — it changes nothing about *today's* behaviour, so the
# declined-close check below still runs and, this branch having no closed
# pull request of its own, the recovery draft still gets filed — but a
# lookup that actually failed still
# warns, naming the branch, distinct from a clean "no rival found" which
# stays silent (case 1's "agent/moved" and case 3's "agent/unlabelled" both
# exercise that silent path already).
c="$tmp_dir/rivals-fetch-fails"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/bar-cccccccccccc\tsha-bar\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-bar"
compare_fixture "$c" agent/bar-cccccccccccc 1 "$stale"
touch "$c/fail-rivals"

out="$(run_sweep "$c")"
assert_eq "an unreadable rival lookup still files the recovery draft" \
  "agent/bar-cccccccccccc" \
  "$(jq -r 'select(.action == "recovered") | .branch' <<<"$out")"
assert_contains "and warns, naming the branch, rather than staying silent" \
  "could not check for a rival branch" \
  "$(jq -r 'select(.action == "warning" and .branch == "agent/bar-cccccccccccc") | .detail' <<<"$out")"

# --- Case 10: the tech-debt id stem bound is exact, not a lower bound ------------
# `TD-PPagop-26081403`'s own trailing `-26081403` is eight hex-legal
# characters. If the suffix strip were relaxed from exactly twelve to `{8,}`,
# this would wrongly reduce to the stem `TD-PPagop` and collide with any
# other tech-debt item under the same scope prefix — deleting a branch that
# carries real, unrelated, unlanded work.
c="$tmp_dir/td-stem-bound"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/TD-PPagop-26081403\tsha-td-real\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-td-real"
compare_fixture "$c" agent/TD-PPagop-26081403 1 2026-08-10T00:00:00Z
jq -n '[{head: {ref: "agent/TD-PPagop-99999999"},
         merged_at: "2026-08-11T00:00:00Z",
         html_url: "https://github.com/x/y/pull/600"}]' > "$c/rivals.json"

out="$(run_sweep "$c")"
assert_eq "an unrelated same-scope tech-debt id is not read as a rival" \
  "agent/TD-PPagop-26081403" \
  "$(jq -r 'select(.action == "recovered") | .branch' <<<"$out")"

# --- Case 11: the compare payload itself carries no readable first-commit date ---
# Distinct from case 9 (the rivals list fetch failing): here the compare
# call the sweep already made for `ahead_by` comes back without a commit
# date to anchor the rival search on at all, so the rivals lookup is never
# even attempted — but this is still a failure to get an answer, not a
# clean "no rival found", so it must warn exactly as case 9 does rather
# than fall silent.
c="$tmp_dir/no-first-commit-date"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/baz-dddddddddddd\tsha-baz\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-baz"
compare_fixture "$c" agent/baz-dddddddddddd 1

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "an unreadable first-commit date still files the recovery draft" \
  "agent/baz-dddddddddddd" \
  "$(jq -r 'select(.action == "recovered") | .branch' <<<"$out")"
assert_contains "and warns, naming the branch, rather than staying silent" \
  "could not check for a rival branch" \
  "$(jq -r 'select(.action == "warning" and .branch == "agent/baz-dddddddddddd") | .detail' <<<"$out")"
assert_not_contains "without ever asking GitHub for rivals at all" \
  "pulls?state=closed" "$calls"

# --- Case 12: a human declined this branch's own PR without merging it (issue #1162) --
# poetic-fiddle#368/#369: a human closed this branch's own pull request
# without merging it. The generic arm's analogue of `sweep_record_branch`'s
# td-record/ skip (TD-PPagop-26082310) — same signal, different namespace,
# different action: no new recovery draft is filed, but (unlike the
# td-record/ arm) the ref itself is left untouched, not deleted.
c="$tmp_dir/declined-own-pr"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/declined-pr\tsha-declined-pr\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-declined-pr"
compare_fixture "$c" agent/declined-pr 1 "$stale"
echo 1 > "$c/prs-closed-agent_declined-pr"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a branch whose own PR was closed unmerged is skipped, not recovered" \
  '{"action":"skipped","branch":"agent/declined-pr","reason":"declined"}' \
  "$(jq -c 'select(.branch == "agent/declined-pr")' <<<"$out")"
assert_not_contains "and no recovery draft is ever opened for it" \
  "pr create" "$(grep 'agent/declined-pr' "$c/calls.log" || true)"
assert_not_contains "and the ref itself is left untouched, unlike a declined td-record/ filing" \
  "api -X DELETE repos/x/y/git/refs/heads/agent/declined-pr" "$calls"

# --- Case 13: the closed-PR check itself is fail-closed --------------------------
# Mirrors case 5 (the merged-PR check failing): an unreadable closed-PR list
# must warn and leave the branch alone, never guess that no closed PR exists.
c="$tmp_dir/closed-check-fails"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/closed-check-fails\tsha-closed-check\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-closed-check"
compare_fixture "$c" agent/closed-check-fails 1 "$stale"
touch "$c/fail-closed-pr-list-agent_closed-check-fails"

out="$(run_sweep "$c")"
assert_eq "a closed-PR check that errors warns rather than guessing" \
  '{"action":"warning","branch":"agent/closed-check-fails","detail":"could not check for a closed pull request — leaving it alone"}' \
  "$(jq -c 'select(.branch == "agent/closed-check-fails")' <<<"$out")"

# --- Case 13a: a declined own PR and a merged rival both apply — superseded wins --
# PR #2979's own review round: the two signals are not mutually exclusive.
# A branch whose own PR was closed unmerged (issue #1162's decline check)
# might still have had its work land anyway via a same-stem rival that
# merged (issue #500) — the rival lookup is checked first, so the ref is
# still released as superseded rather than left alone as merely declined.
c="$tmp_dir/declined-and-superseded"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/declined-and-superseded-16d187652d3f\tsha-both\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-both"
compare_fixture "$c" agent/declined-and-superseded-16d187652d3f 2 2026-08-13T21:39:00Z
echo 1 > "$c/prs-closed-agent_declined-and-superseded-16d187652d3f"
jq -n '[{head: {ref: "agent/declined-and-superseded-1a87f76d0cd3"},
         merged_at: "2026-08-13T21:47:49Z",
         html_url: "https://github.com/x/y/pull/359"}]' > "$c/rivals.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a branch with both a declined own PR and a merged rival is released as superseded" \
  '{"action":"released","branch":"agent/declined-and-superseded-16d187652d3f","reason":"superseded","superseded_by":"https://github.com/x/y/pull/359"}' \
  "$(jq -c 'select(.branch == "agent/declined-and-superseded-16d187652d3f")' <<<"$out")"
assert_not_contains "and it is never reported merely skipped as declined" \
  '"action":"skipped"' \
  "$(jq -c 'select(.branch == "agent/declined-and-superseded-16d187652d3f")' <<<"$out")"
assert_contains "by deleting the ref" \
  "api -X DELETE repos/x/y/git/refs/heads/agent/declined-and-superseded-16d187652d3f" "$calls"

# --- Case 14: td-record/ delete-only — a declined filing releases both refs -----
# TD-PPagop-26082310: a human closed the filing pull request without merging,
# so the record was declined. Recovering it as a draft would hand back
# exactly the record they declined — the sweep instead deletes
# td-record/<id> outright, then (the record never having reached main any
# other way) releases the id's paired td/<id> reservation too.
c="$tmp_dir/declined-filing"; mkdir -p "$c"
: > "$c/refs-td_tsv"
: > "$c/refs-agent_tsv"
printf 'td-record/TD-PPagop-30000001\tsha-declined\n' > "$c/refs-td-record_tsv"
echo "$stale" > "$c/date-sha-declined"
echo 1 > "$c/prs-closed-td-record_TD-PPagop-30000001"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a declined filing's record branch is released" \
  '{"action":"released","branch":"td-record/TD-PPagop-30000001","reason":"filing-declined"}' \
  "$(jq -c 'select(.branch == "td-record/TD-PPagop-30000001")' <<<"$out")"
assert_eq "and its paired reservation is released too, since the record never landed" \
  '{"action":"released","branch":"td/TD-PPagop-30000001"}' \
  "$(jq -c 'select(.branch == "td/TD-PPagop-30000001")' <<<"$out")"
assert_contains "by deleting the record ref" \
  "api -X DELETE repos/x/y/git/refs/heads/td-record/TD-PPagop-30000001" "$calls"
assert_contains "and the reservation ref" \
  "api -X DELETE repos/x/y/git/refs/heads/td/TD-PPagop-30000001" "$calls"
assert_not_contains "and no recovery draft is ever opened for it" \
  "pr create" "$(grep 'TD-PPagop-30000001' "$c/calls.log" || true)"

# --- Case 15: same, but the record landed some other way — reservation kept ------
# The declined-filing arm still deletes td-record/<id> (its pull request was
# still closed unmerged, regardless of how the id's record made it to main),
# but must not release td/<id> when the record did reach main some other way.
c="$tmp_dir/declined-filing-record-landed"; mkdir -p "$c"
: > "$c/refs-td_tsv"
: > "$c/refs-agent_tsv"
printf 'td-record/TD-PPagop-30000002\tsha-declined2\n' > "$c/refs-td-record_tsv"
echo "$stale" > "$c/date-sha-declined2"
echo 1 > "$c/prs-closed-td-record_TD-PPagop-30000002"
touch "$c/contents-TD-PPagop-30000002"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "the record branch is still released" \
  '{"action":"released","branch":"td-record/TD-PPagop-30000002","reason":"filing-declined"}' \
  "$(jq -c 'select(.branch == "td-record/TD-PPagop-30000002")' <<<"$out")"
assert_eq "but the reservation is left alone" "" \
  "$(jq -c 'select(.branch == "td/TD-PPagop-30000002")' <<<"$out")"
assert_not_contains "so td/<id> is never deleted" \
  "api -X DELETE repos/x/y/git/refs/heads/td/TD-PPagop-30000002" "$calls"

# --- Case 16: a td-record/ branch with an open PR is untouched -------------------
# The ordinary open-PR guard applies to every prefix, td-record/ included.
c="$tmp_dir/record-open-pr"; mkdir -p "$c"
: > "$c/refs-td_tsv"
: > "$c/refs-agent_tsv"
printf 'td-record/TD-PPagop-30000003\tsha-open\n' > "$c/refs-td-record_tsv"
echo 1 > "$c/prs-open-td-record_TD-PPagop-30000003"

out="$(run_sweep "$c")"
assert_eq "a td-record/ branch with an open PR is left alone" "" \
  "$(jq -c 'select(.branch == "td-record/TD-PPagop-30000003")' <<<"$out")"

# --- Case 17: a td-record/ branch with no PR at all still yields a draft ---------
# A filing killed between its contents write and `gh pr create` is a genuine
# crash orphan, not a declined one — the ordinary recovery-draft path lands
# it exactly as any other orphan.
c="$tmp_dir/record-no-pr"; mkdir -p "$c"
: > "$c/refs-td_tsv"
: > "$c/refs-agent_tsv"
printf 'td-record/TD-PPagop-30000004\tsha-nopr\n' > "$c/refs-td-record_tsv"
echo "$stale" > "$c/date-sha-nopr"
compare_fixture "$c" td-record/TD-PPagop-30000004 1 "$stale"

out="$(run_sweep "$c")"
assert_eq "a td-record/ branch with no PR at all still gets a recovery draft" \
  "td-record/TD-PPagop-30000004" \
  "$(jq -r 'select(.action == "recovered") | .branch' <<<"$out")"

# --- Case 18: the contents check fails with something other than 404 ------------
# The record branch was already confirmed declined and deleted; the
# reservation-release question is a separate read, and its own failure must
# not be read as either a 404 or a 200 — fail closed, leave td/<id> alone.
c="$tmp_dir/declined-filing-contents-fail"; mkdir -p "$c"
: > "$c/refs-td_tsv"
: > "$c/refs-agent_tsv"
printf 'td-record/TD-PPagop-30000005\tsha-declined5\n' > "$c/refs-td-record_tsv"
echo "$stale" > "$c/date-sha-declined5"
echo 1 > "$c/prs-closed-td-record_TD-PPagop-30000005"
touch "$c/contents-500-TD-PPagop-30000005"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "the record branch is still released even though the contents check later fails" \
  '{"action":"released","branch":"td-record/TD-PPagop-30000005","reason":"filing-declined"}' \
  "$(jq -c 'select(.branch == "td-record/TD-PPagop-30000005" and .action == "released")' <<<"$out")"
assert_eq "a contents check that fails with something other than 404 warns rather than guessing" \
  "{\"action\":\"warning\",\"branch\":\"td/TD-PPagop-30000005\",\"detail\":\"could not confirm tech-debt/TD-PPagop-30000005.md's absence from main — leaving the paired reservation alone\"}" \
  "$(jq -c 'select(.branch == "td/TD-PPagop-30000005")' <<<"$out")"
assert_not_contains "and td/<id> is never deleted" \
  "api -X DELETE repos/x/y/git/refs/heads/td/TD-PPagop-30000005" "$calls"

# --- Case 18a: a merged filing is not a declined one -----------------------------
# `gh pr list --state closed` is `states: [CLOSED, MERGED]`, so the declined-
# filing arm has to count only the pull requests whose own state is `CLOSED`.
# Read the merged one as declined and a landed filing would be reported
# `filing-declined` and skip the merged arm that owns it — and, worse, would
# put the paired reservation in front of a contents check that never should
# have been asked. The record here landed on main, as a merged filing's
# always has.
c="$tmp_dir/merged-filing"; mkdir -p "$c"
: > "$c/refs-td_tsv"
: > "$c/refs-agent_tsv"
printf 'td-record/TD-PPagop-30000007\tsha-merged\n' > "$c/refs-td-record_tsv"
echo "$stale" > "$c/date-sha-merged"
echo 1 > "$c/prs-merged-td-record_TD-PPagop-30000007"
touch "$c/contents-TD-PPagop-30000007"
compare_fixture "$c" td-record/TD-PPagop-30000007 1 "$stale"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a merged filing's leftover ref is released by the ordinary merged-PR arm" \
  '{"action":"released","branch":"td-record/TD-PPagop-30000007"}' \
  "$(jq -c 'select(.branch == "td-record/TD-PPagop-30000007")' <<<"$out")"
assert_not_contains "never as a declined filing" "filing-declined" "$out"
assert_not_contains "and the paired-reservation question is never even asked" \
  "contents/tech-debt/TD-PPagop-30000007" "$calls"
assert_not_contains "so td/<id> is never deleted" \
  "api -X DELETE repos/x/y/git/refs/heads/td/TD-PPagop-30000007" "$calls"

# --- Case 20: the declined-filing pair defers whole, never straddling the cap ----
# Review feedback on PR #907: the entry-level `actions >= max_actions` check
# alone let a declined filing's own delete push `actions` to the cap and then
# its paired reservation release push it one past — two ordinary orphans
# already spend two of the run's three actions here, leaving one slot, which
# is not enough for the pair, so the record must be deferred untouched rather
# than deleted with its reservation stranded.
c="$tmp_dir/cap-declined-pair"; mkdir -p "$c"
printf 'agent/spend-1\tsha-spend-1\nagent/spend-2\tsha-spend-2\n' > "$c/refs-agent_tsv"
: > "$c/refs-td_tsv"
printf 'td-record/TD-PPagop-30000008\tsha-declined8\n' > "$c/refs-td-record_tsv"
echo "$stale" > "$c/date-sha-spend-1"
echo "$stale" > "$c/date-sha-spend-2"
compare_fixture "$c" agent/spend-1 0
compare_fixture "$c" agent/spend-2 0
echo "$stale" > "$c/date-sha-declined8"
echo 1 > "$c/prs-closed-td-record_TD-PPagop-30000008"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "the two ordinary orphans still spend their actions" \
  "2" "$(jq -c 'select(.action == "released" and (.branch | startswith("agent/")))' <<<"$out" | wc -l | tr -d ' ')"
assert_eq "the declined filing's pair is deferred, not split" \
  '{"action":"deferred","remaining":1}' \
  "$(jq -c 'select(.action == "deferred")' <<<"$out")"
assert_not_contains "so the record ref is never deleted" \
  "api -X DELETE repos/x/y/git/refs/heads/td-record/TD-PPagop-30000008" "$calls"
assert_not_contains "and the reservation question is never even asked" \
  "contents/tech-debt/TD-PPagop-30000008" "$calls"

# --- Case 21: a deliberate pipeline retirement, labelled, is deleted not
# recovered (agent-ops#2923) --------------------------------------------------
# The branch's own head never merged, but its most recent closed pull
# request carries `obsolete` — the pipeline (or a human corroborating it)
# already judged this work unwanted, so recovering it as a draft would
# re-file exactly what was just retired.
c="$tmp_dir/retired-obsolete"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/obsolete-retired\tsha-obsolete\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-obsolete"
compare_fixture "$c" agent/obsolete-retired 1
jq -n '[{number: 50, state: "CLOSED", labels: [{name: "obsolete"}],
         closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_obsolete-retired.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "an obsolete-labelled retirement is released, not recovered" \
  '{"action":"released","branch":"agent/obsolete-retired","reason":"retired"}' \
  "$(jq -c 'select(.branch == "agent/obsolete-retired")' <<<"$out")"
assert_contains "by deleting the ref" \
  "api -X DELETE repos/x/y/git/refs/heads/agent/obsolete-retired" "$calls"
assert_not_contains "and no recovery draft is ever opened for it" \
  "pr create" "$(grep 'obsolete-retired' "$c/calls.log" || true)"

# --- Case 22: a deliberate pipeline retirement, logged but never labelled,
# is deleted not recovered (agent-ops#2923) -----------------------------------
# No `obsolete` label on the closed pull request either time, but a
# `draft-obsolete-flagged` (an Enabler verdict) or `void-object-closed` (the
# void-close sweep) event already names the branch's own item — the union
# log an optional second argument hands the sweep.
c="$tmp_dir/retired-logged"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/flag-event-retired\tsha-flag\nagent/void-event-retired\tsha-void\n' \
  > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-flag"
echo "$stale" > "$c/date-sha-void"
compare_fixture "$c" agent/flag-event-retired 1
compare_fixture "$c" agent/void-event-retired 1
jq -n '[{number: 51, state: "CLOSED", labels: [], closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_flag-event-retired.json"
jq -n '[{number: 52, state: "CLOSED", labels: [], closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_void-event-retired.json"
union_log="$c/union.jsonl"
printf '%s\n' \
  '{"event":"draft-obsolete-flagged","repo":"x/y","item":"flag-event-retired"}' \
  '{"event":"void-object-closed","repo":"x/y","item":"void-event-retired"}' \
  > "$union_log"

out="$(run_sweep "$c" "$union_log")"
calls="$(cat "$c/calls.log")"
assert_eq "a draft-obsolete-flagged retirement is released, not recovered" \
  '{"action":"released","branch":"agent/flag-event-retired","reason":"retired"}' \
  "$(jq -c 'select(.branch == "agent/flag-event-retired")' <<<"$out")"
assert_eq "and so is a void-object-closed retirement" \
  '{"action":"released","branch":"agent/void-event-retired","reason":"retired"}' \
  "$(jq -c 'select(.branch == "agent/void-event-retired")' <<<"$out")"
assert_not_contains "with no recovery draft opened for either" \
  "pr create" "$(grep -E 'flag-event-retired|void-event-retired' "$c/calls.log" || true)"

# --- Case 23: an ordinary declined close carries neither signal, and is not
# mistaken for a retirement (agent-ops#2923, issue #1162) --------------------
# The regression this fix must not cause: a closed, unmerged pull request a
# human simply declined — no `obsolete` label, no logged retirement event —
# is not mistaken for a deliberate pipeline retirement and deleted; it still
# reaches the generic declined check (issue #1162) and is skipped instead.
c="$tmp_dir/declined-ordinary"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/declined-ordinary\tsha-declined-ord\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-declined-ord"
compare_fixture "$c" agent/declined-ordinary 1 "$stale"
jq -n '[{number: 53, state: "CLOSED", labels: [{name: "some-other-label"}],
         closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_declined-ordinary.json"
echo 1 > "$c/prs-closed-agent_declined-ordinary"
union_log="$c/union.jsonl"
printf '%s\n' \
  '{"event":"void-object-closed","repo":"x/y","item":"some-unrelated-item"}' \
  > "$union_log"

out="$(run_sweep "$c" "$union_log")"
assert_eq "an ordinary declined close is skipped, not retired" \
  '{"action":"skipped","branch":"agent/declined-ordinary","reason":"declined"}' \
  "$(jq -c 'select(.branch == "agent/declined-ordinary")' <<<"$out")"
assert_not_contains "and its ref is never deleted" \
  "api -X DELETE repos/x/y/git/refs/heads/agent/declined-ordinary" \
  "$(cat "$c/calls.log")"

# --- Case 24: the `obsolete` label is matched case-insensitively
# (agent-ops#2923) ------------------------------------------------------------
# GitHub label names are case-preserving but case-insensitively unique, and
# `lib/void-guard.sh` and `scripts/close-void-github-items.sh` both read this
# very label lower-cased. An `Obsolete` those two already act on must not be
# a retirement this sweep silently fails to see and recovers a draft from.
c="$tmp_dir/retired-obsolete-cased"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/obsolete-cased\tsha-obs-cased\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-obs-cased"
compare_fixture "$c" agent/obsolete-cased 1
jq -n '[{number: 54, state: "CLOSED", labels: [{name: "Obsolete"}],
         closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_obsolete-cased.json"

out="$(run_sweep "$c")"
assert_eq "an Obsolete-labelled retirement is released, not recovered" \
  '{"action":"released","branch":"agent/obsolete-cased","reason":"retired"}' \
  "$(jq -c 'select(.branch == "agent/obsolete-cased")' <<<"$out")"

# --- Case 25: a finishing-source retirement is matched by pull request
# number, since its event is never logged under any claim branch's own name
# (agent-ops#2923, review feedback on agent-ops#2929) -------------------------
# A finishing source (an Enabler engagement flagging a draft, or
# `close-void-github-items.sh` acting on its void) works on the *target pull
# request's own existing head branch* — there is no separate branch named
# after the engagement's own ref (`pr-60-abandoned-1a2b3c4d5e6f`, say) for
# the sweep to find. The event it logs is keyed on that engagement ref, a
# string the actual wedged claim branch (`agent/2910`, the motivating case)
# never equals however it is reduced. What ties the two together is the pull
# request number: this branch's own most recent closed pull request (here,
# #60) is exactly the one the finishing engagement worked on, and that is
# what `draft_obsolete_flags`'s own `pr` field, or `void_object_closed_
# items`'s own `number` field, is matched against.
c="$tmp_dir/retired-finishing-pr"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/2910\tsha-fin-flag\nagent/2911\tsha-fin-void\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-fin-flag"
echo "$stale" > "$c/date-sha-fin-void"
compare_fixture "$c" agent/2910 1
compare_fixture "$c" agent/2911 1
jq -n '[{number: 60, state: "CLOSED", labels: [], closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_2910.json"
jq -n '[{number: 61, state: "CLOSED", labels: [], closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_2911.json"
union_log="$c/union.jsonl"
printf '%s\n' \
  '{"event":"draft-obsolete-flagged","repo":"x/y","item":"pr-60-abandoned-1a2b3c4d5e6f","pr":60}' \
  '{"event":"void-object-closed","repo":"x/y","item":"pr-61-superseded-2b3c4d5e6f7a","number":61}' \
  > "$union_log"

out="$(run_sweep "$c" "$union_log")"
assert_eq "a draft-obsolete-flagged event is matched by pull request number, not recovered" \
  '{"action":"released","branch":"agent/2910","reason":"retired"}' \
  "$(jq -c 'select(.branch == "agent/2910")' <<<"$out")"
assert_eq "and so is a void-object-closed event matched the same way" \
  '{"action":"released","branch":"agent/2911","reason":"retired"}' \
  "$(jq -c 'select(.branch == "agent/2911")' <<<"$out")"
assert_not_contains "with no recovery draft opened for either" \
  "pr create" "$(grep -E 'agent/2910|agent/2911' "$c/calls.log" || true)"

# --- Case 26: an omitted union log reads no events, and never stdin
# (agent-ops#2923) ------------------------------------------------------------
# `draft_obsolete_flags`/`void_object_closed_items` both take `[LOG_FILE]`
# defaulting to `-`, so handing them an empty argument asks them to read
# *stdin*. That stdin is the repo-slug stream `lib/standdown.sh`'s own
# enclosing `while … done < <(jq -r '.repos[].slug' …)` loop is reading, and
# from a terminal it is a wait for an EOF nobody sends. The sweep must leave
# its own stdin entirely alone: the sentinel below is still there to be read
# after the sweep has run.
c="$tmp_dir/no-union-log"; mkdir -p "$c"
: > "$c/refs-td_tsv"
printf 'agent/no-union-log\tsha-noul\n' > "$c/refs-agent_tsv"
echo "$stale" > "$c/date-sha-noul"
compare_fixture "$c" agent/no-union-log 1 "$stale"
jq -n '[{number: 56, state: "CLOSED", labels: [], closedAt: "2026-01-01T00:00:00Z"}]' \
  > "$c/closed-detail-agent_no-union-log.json"

leftover="$( { run_sweep "$c" >/dev/null; cat; } <<<'sentinel' )"
assert_eq "the sweep reads no stdin when the union log is omitted" \
  "sentinel" "$leftover"
assert_eq "and an omitted union log is 'no events', so the branch is recovered as usual" \
  "agent/no-union-log" \
  "$(jq -r 'select(.action == "recovered") | .branch' <<<"$(run_sweep "$c")")"

printf '\n'
if (( failures )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
