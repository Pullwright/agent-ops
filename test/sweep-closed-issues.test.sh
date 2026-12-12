#!/usr/bin/env bash
#
# test/sweep-closed-issues.test.sh — the post-merge sweep closes an issue
# whose implementing PR merged without a real closing keyword (requirement
# 17c, acceptance check for issue #240).
#
# What this guards: PR #206 said "Implements #198" instead of "Closes #198",
# so GitHub never auto-closed #198 when the PR merged — it sat open, was
# selected and voided twice, for three days. This sweep is the backstop that
# notices a merged, marker-carrying PR whose issue is still open and closes
# it with the merge as evidence.
#
# `gh` is a stub on PATH via SWEEP_GH; no network.
#
# Run directly: ./test/sweep-closed-issues.test.sh — exit 0 iff all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWEEP="$SCRIPT_DIR/scripts/sweep-closed-issues.sh"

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

config="$tmp_dir/config.json"
jq -n '{pr_label: "autonomous-agent", enabler_escalation_label: "enabler-escalation"}' > "$config"

stub="$tmp_dir/gh"
cat > "$stub" <<'STUB'
#!/usr/bin/env bash
S="$SWEEP_STUB_DIR"
printf '%s\n' "$*" >> "$S/calls.log"
args="$*"
case "$args" in
  "pr list -R "*" --state merged --label autonomous-agent --search "*)
    [[ -f "$S/fail-cursor-list" ]] && exit 1
    if [[ "$args" == *"created:>"* ]]; then
      cat "$S/cursor-prs-next.json" 2>/dev/null || echo '[]'
    else
      cat "$S/cursor-prs.json" 2>/dev/null || echo '[]'
    fi ;;
  "pr list -R "*" --state merged --label autonomous-agent "*)
    cat "$S/prs.json" ;;
  "issue list -R "*" --label enabler-escalation --state open --search approver-adjudication "*)
    [[ -f "$S/fail-esc-list" ]] && exit 1
    cat "$S/esc-issues.json" 2>/dev/null || echo '[]' ;;
  "issue list -R "*" --state open --search approver-adjudication "*)
    [[ -f "$S/fail-esc-list-labelless" ]] && exit 1
    cat "$S/esc-issues-labelless.json" 2>/dev/null || echo '[]' ;;
  "api repos/"*"/issues/"*)
    n="${args##*issues/}"
    if [[ -f "$S/issue-$n" ]]; then cat "$S/issue-$n"; else exit 1; fi ;;
  "issue close "*" -R "*" --comment "*)
    n="${args#issue close }"; n="${n%% *}"
    [[ -f "$S/fail-close-$n" ]] && exit 1
    exit 0 ;;
  *)
    echo "stub gh: unexpected call: $args" >&2; exit 1 ;;
esac
STUB
chmod +x "$stub"

run_sweep() {
  SWEEP_STUB_DIR="$1" SWEEP_GH="$stub" AGENT_OPS_CONFIG="$config" \
    bash "$SWEEP" x/y node-1 cycle-1 "$tmp_dir/state"
}

run_sweep_for() {
  local slug="$1" stub_dir="$2" state_dir="$3"
  SWEEP_STUB_DIR="$stub_dir" SWEEP_GH="$stub" AGENT_OPS_CONFIG="$config" \
    bash "$SWEEP" "$slug" node-1 cycle-1 "$state_dir"
}

# --- Case 1: a merged, marker-carrying PR whose issue is still open --------------
c="$tmp_dir/case1"; mkdir -p "$c"
jq -n '[{number: 206, url: "https://github.com/x/y/pull/206",
         body: "Implements #198.\n\n<!-- agent-ops:closes-issue item=198 -->",
         mergeCommit: {oid: "abc123"}}]' > "$c/prs.json"
jq -n '{state: "open"}' > "$c/issue-198"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"

assert_eq "the issue is closed" \
  '{"action":"closed","issue":198,"pr_number":206,"pr_url":"https://github.com/x/y/pull/206"}' \
  "$(jq -c 'select(.action == "closed")' <<<"$out")"
assert_contains "with the PR's merge cited in the close call" \
  'issue close 198 -R x/y --comment' "$calls"
assert_eq "  ... and the item-lifecycle merge instant is reported too (requirement 49)" \
  '{"action":"merge-observed","pr_number":206,"pr_url":"https://github.com/x/y/pull/206","item":"198","merge_sha":"abc123"}' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out")"

# --- Case 2: the issue already closed (GitHub's own auto-close worked) -----------
c="$tmp_dir/case2"; mkdir -p "$c"
jq -n '[{number: 300, url: "https://github.com/x/y/pull/300",
         body: "Closes #301.\n\n<!-- agent-ops:closes-issue item=301 -->",
         mergeCommit: {oid: "def456"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-301"

out="$(run_sweep "$c")"
assert_eq "an already-closed issue is left alone" '' \
  "$(jq -c 'select(.action == "closed")' <<<"$out" 2>/dev/null || true)"
assert_eq "  ... but the merge instant still fires — it costs no issue lookup" \
  '{"action":"merge-observed","pr_number":300,"pr_url":"https://github.com/x/y/pull/300","item":"301","merge_sha":"def456"}' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out")"

# --- Case 3: a merged PR with no marker and no numeric agent branch ----------------
c="$tmp_dir/case3"; mkdir -p "$c"
jq -n '[{number: 400, url: "https://github.com/x/y/pull/400",
         body: "A tech-debt fix, nothing to close.",
         headRefName: "agent/td26072001-cache",
         mergeCommit: {oid: "ghi789"}}]' > "$c/prs.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "no action for a PR naming no issue either way" '' \
  "$(jq -c 'select(.action == "closed")' <<<"$out" 2>/dev/null || true)"
assert_not_contains "and no issue lookup is even made" "issues/" "$calls"
assert_eq "  ... and no merge instant either — there is no item to key it to" '' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out" 2>/dev/null || true)"

# --- Case 3a: no marker, but the head branch is agent/<N> --------------------------
# The branch is the Script's own name for an issue-sourced work order — the
# anchor that survives an Implementer forgetting the marker, so the sweep and
# the CI check cannot both be blinded by the same omission (issue #240).
c="$tmp_dir/case3a"; mkdir -p "$c"
jq -n '[{number: 600, url: "https://github.com/x/y/pull/600",
         body: "Implements the thing. No marker, no keyword.",
         headRefName: "agent/601",
         mergeCommit: {oid: "mno345"}}]' > "$c/prs.json"
jq -n '{state: "open"}' > "$c/issue-601"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "the branch-named issue is closed" \
  '{"action":"closed","issue":601,"pr_number":600,"pr_url":"https://github.com/x/y/pull/600"}' \
  "$(jq -c 'select(.action == "closed")' <<<"$out")"
assert_contains "with the branch cited as the anchor" "agent/601" "$calls"
assert_not_contains "and the marker not claimed as evidence" \
  "closes-issue item=601\` marker" "$calls"

# --- Case 3b: an issue a human reopened after a close ------------------------------
# "Open" alone cannot tell "never closed" from "somebody put it back"; without
# the state_reason test the sweep would re-close this every cycle, forever,
# commenting each time.
c="$tmp_dir/case3b"; mkdir -p "$c"
jq -n '[{number: 500, url: "https://github.com/x/y/pull/500",
         body: "Implements #501.\n\n<!-- agent-ops:closes-issue item=501 -->",
         mergeCommit: {oid: "jkl012"}}]' > "$c/prs.json"
jq -n '{state: "open", state_reason: "reopened"}' > "$c/issue-501"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a reopened issue is not closed again" '' \
  "$(jq -c 'select(.action == "closed")' <<<"$out" 2>/dev/null || true)"
assert_not_contains "and no close call is made for it" "issue close 501" "$calls"
assert_contains "the skip is reported, not silent" "reopened" \
  "$(jq -r 'select(.action == "warning") | .detail' <<<"$out")"

# --- Case 4: the action cap defers the rest ---------------------------------------
c="$tmp_dir/case4"; mkdir -p "$c"
jq -n '[
  {number: 1, url: "https://github.com/x/y/pull/1", mergeCommit: {oid: "s1"},
   body: "<!-- agent-ops:closes-issue item=11 -->"},
  {number: 2, url: "https://github.com/x/y/pull/2", mergeCommit: {oid: "s2"},
   body: "<!-- agent-ops:closes-issue item=12 -->"},
  {number: 3, url: "https://github.com/x/y/pull/3", mergeCommit: {oid: "s3"},
   body: "<!-- agent-ops:closes-issue item=13 -->"},
  {number: 4, url: "https://github.com/x/y/pull/4", mergeCommit: {oid: "s4"},
   body: "<!-- agent-ops:closes-issue item=14 -->"}
]' > "$c/prs.json"
for n in 11 12 13 14; do jq -n '{state: "open"}' > "$c/issue-$n"; done

out="$(run_sweep "$c")"
assert_eq "closes exactly the per-run cap" 3 \
  "$(jq -c 'select(.action == "closed")' <<<"$out" | wc -l | tr -d ' ')"
assert_eq "and reports the rest as deferred" \
  '{"action":"deferred","remaining":1}' \
  "$(jq -c 'select(.action == "deferred")' <<<"$out")"
assert_eq "  ... but the merge instant is never capped (requirement 49)" 4 \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out" | wc -l | tr -d ' ')"

# --- Case 5: the merge instant is not re-reported once a node has seen it ---------
# `sweep-closed-issues.sh` re-lists the same recently-merged window every
# stand-down; without the seen-file this PR's merge-observed action would
# repeat forever. A shared state-dir (this file's own `run_sweep`) is what
# lets the second call see the first's own memo.
c="$tmp_dir/case5"; mkdir -p "$c"
jq -n '[{number: 700, url: "https://github.com/x/y/pull/700",
         body: "<!-- agent-ops:closes-issue item=701 -->",
         mergeCommit: {oid: "pqr901"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-701"

out1="$(run_sweep "$c")"
assert_eq "the first sighting reports the merge instant" \
  '{"action":"merge-observed","pr_number":700,"pr_url":"https://github.com/x/y/pull/700","item":"701","merge_sha":"pqr901"}' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out1")"

out2="$(run_sweep "$c")"
assert_eq "a second sighting of the same window reports it not at all" '' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out2" 2>/dev/null || true)"

# --- Case 6: a seen-file the sweep cannot write is warned about, not lost ---------
# Silently losing the memo re-emits every merge-observed key in the window,
# up to `pr_search_limit` of them, on every future stand-down — into a log
# that is never rotated. The sweep still succeeds (the caller keeps this
# run's own actions); it just says so. A state-dir whose parent is a regular
# file makes `mkdir -p` fail for any user, root included.
printf 'not a directory\n' > "$tmp_dir/blocking-file"
out="$(SWEEP_STUB_DIR="$c" SWEEP_GH="$stub" AGENT_OPS_CONFIG="$config" \
  bash "$SWEEP" x/y node-1 cycle-1 "$tmp_dir/blocking-file/state")"
assert_eq "an unwritable state-dir still lets the sweep exit 0" "0" "$?"
assert_contains "  ... and warns that the seen-file write failed" \
  'failed to write merge-observed seen-file' \
  "$(jq -r 'select(.action == "warning") | .detail' <<<"$out")"
assert_eq "  ... while this run's own merge instant is still reported" \
  '{"action":"merge-observed","pr_number":700,"pr_url":"https://github.com/x/y/pull/700","item":"701","merge_sha":"pqr901"}' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out")"

# --- Case 7: an Approver-adjudication escalation for a merged pull request -------
# requirement 8c/17c, agent-ops#1215: `lib/approver.sh`'s own `land`-path
# retirement never runs for a pull request a human merges directly, so this
# sweep is the only fleet-wide site that ever notices and retires it.
c="$tmp_dir/case7"; mkdir -p "$c"
jq -n '[{number: 800, url: "https://github.com/x/y/pull/800",
         body: "<!-- agent-ops:closes-issue item=801 -->",
         mergeCommit: {oid: "stu234"},
         mergedAt: "2026-09-06T11:09:07Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-801"
jq -n '[{number: 850, url: "https://github.com/x/y/issues/850",
         body: "Item: `pr-800-approver-adjudication` · pull request https://github.com/x/y/pull/800"}]' \
  > "$c/esc-issues.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "the escalation is retired" \
  '{"action":"approver-escalation-retired","pr_url":"https://github.com/x/y/pull/800","issue_number":850,"issue_url":"https://github.com/x/y/issues/850","cause":"merged","merged_by":"a-human","merged_at":"2026-09-06T11:09:07Z"}' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out")"
assert_contains "  ... with a real close call naming issue 850" \
  "issue close 850 -R x/y --comment" "$calls"

# --- Case 8: the same escalation shape, but its pull request has not merged ------
c="$tmp_dir/case8"; mkdir -p "$c"
jq -n '[]' > "$c/prs.json"
jq -n '[{number: 851, url: "https://github.com/x/y/issues/851",
         body: "Item: `pr-802-approver-adjudication` · pull request https://github.com/x/y/pull/802"}]' \
  > "$c/esc-issues.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "an escalation for a pull request that has not merged is left alone" '' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out" 2>/dev/null || true)"
assert_not_contains "  ... and no close call is made for it" "issue close 851" "$calls"

# --- Case 9: closing the escalation issue itself fails ----------------------------
c="$tmp_dir/case9"; mkdir -p "$c"
jq -n '[{number: 900, url: "https://github.com/x/y/pull/900",
         body: "<!-- agent-ops:closes-issue item=901 -->",
         mergeCommit: {oid: "vwx567"},
         mergedAt: "2026-09-06T12:00:00Z", mergedBy: {login: "another-human"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-901"
jq -n '[{number: 950, url: "https://github.com/x/y/issues/950",
         body: "Item: `pr-900-approver-adjudication` · pull request https://github.com/x/y/pull/900"}]' \
  > "$c/esc-issues.json"
: > "$c/fail-close-950"

out="$(run_sweep "$c")"
assert_eq "a close GitHub refuses is reported as a warning, not silently dropped" '' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out" 2>/dev/null || true)"
assert_contains "  ... naming the issue it could not close" "950" \
  "$(jq -r 'select(.action == "warning") | .detail' <<<"$out")"

# --- Case 10: an escalation a human reopened after a retirement -------------------
# The same rule case 4 asserts for the closing-keyword sweep: this pass re-lists
# the same merged pull request every stand-down for as long as it stays inside
# `pr_search_limit`, so without the `stateReason` check a re-open would be undone
# — with a fresh comment — on the hour, every hour.
c="$tmp_dir/case10"; mkdir -p "$c"
jq -n '[{number: 1000, url: "https://github.com/x/y/pull/1000",
         body: "<!-- agent-ops:closes-issue item=1001 -->",
         mergeCommit: {oid: "yza890"},
         mergedAt: "2026-09-06T13:00:00Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-1001"
jq -n '[{number: 1050, url: "https://github.com/x/y/issues/1050",
         body: "Item: `pr-1000-approver-adjudication` · pull request https://github.com/x/y/pull/1000",
         stateReason: "REOPENED"}]' > "$c/esc-issues.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "an escalation a human reopened is left to whoever reopened it" '' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out" 2>/dev/null || true)"
assert_not_contains "  ... and is never closed a second time" "issue close 1050" "$calls"

# --- Case 11: the escalation listing itself fails ---------------------------------
# A successful listing with nothing matching answers `[]`, so an empty result
# means the call did not answer at all — and skipping that silently is
# indistinguishable from the common "nothing is escalated" case, retiring
# nothing for as long as the failure lasts. The merged-pull-request listing
# above already warns on its own failure; so does this one.
c="$tmp_dir/case11"; mkdir -p "$c"
jq -n '[{number: 1100, url: "https://github.com/x/y/pull/1100",
         body: "<!-- agent-ops:closes-issue item=1101 -->",
         mergeCommit: {oid: "bcd123"},
         mergedAt: "2026-09-06T14:00:00Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
jq -n '{state: "open"}' > "$c/issue-1101"
: > "$c/fail-esc-list"

out="$(run_sweep "$c")"
assert_contains "a failed escalation listing is warned about, not read as \"nothing is escalated\"" \
  "could not list open enabler-escalation issues" \
  "$(jq -r 'select(.action == "warning") | .detail' <<<"$out")"
assert_eq "  ... and the rest of the pass still runs, since it does not depend on that call" \
  '{"action":"closed","issue":1101,"pr_number":1100,"pr_url":"https://github.com/x/y/pull/1100"}' \
  "$(jq -c 'select(.action == "closed")' <<<"$out")"

# --- Case 13: a label-less escalation is retired when the labelled listing finds nothing ---
# agent-ops#2685/#2686: `create_escalation_issue`'s retry-without-label path
# (#2657) files an escalation carrying no $enabler_escalation_label, which
# the labelled-only listing above never finds. The sweep must still retire
# it when the pull request merges directly, exactly as a labelled one
# already is.
c="$tmp_dir/case13"; mkdir -p "$c"
jq -n '[{number: 1150, url: "https://github.com/x/y/pull/1150",
         body: "A direct merge, no issue to close.",
         mergeCommit: {oid: "lbl001"},
         mergedAt: "2026-09-06T15:00:00Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
jq -n '[{number: 1160, url: "https://github.com/x/y/issues/1160",
         body: "Item: `pr-1150-approver-adjudication` · pull request https://github.com/x/y/pull/1150"}]' \
  > "$c/esc-issues-labelless.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a label-less escalation is retired via the fallback listing" \
  '{"action":"approver-escalation-retired","pr_url":"https://github.com/x/y/pull/1150","issue_number":1160,"issue_url":"https://github.com/x/y/issues/1160","cause":"merged","merged_by":"a-human","merged_at":"2026-09-06T15:00:00Z"}' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out")"
assert_contains "  ... the label-less listing itself was made" \
  "-R x/y --state open --search approver-adjudication" "$calls"
assert_contains "  ... with a real close call naming issue 1160" \
  "issue close 1160 -R x/y --comment" "$calls"

# --- Case 13a: the label-less fallback is never tried once the labelled listing already matched ---
c="$tmp_dir/case13a"; mkdir -p "$c"
jq -n '[{number: 1151, url: "https://github.com/x/y/pull/1151",
         body: "A direct merge, no issue to close.",
         mergeCommit: {oid: "lbl002"},
         mergedAt: "2026-09-06T15:05:00Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
jq -n '[{number: 1161, url: "https://github.com/x/y/issues/1161",
         body: "pr-1151-approver-adjudication"}]' > "$c/esc-issues.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "the labelled escalation is retired" \
  '{"action":"approver-escalation-retired","pr_url":"https://github.com/x/y/pull/1151","issue_number":1161,"issue_url":"https://github.com/x/y/issues/1161","cause":"merged","merged_by":"a-human","merged_at":"2026-09-06T15:05:00Z"}' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out")"
assert_not_contains "  ... and no label-less fallback call is made — the labelled listing already had what it needed" \
  "-R x/y --state open --search approver-adjudication" "$calls"

# --- Case 13b: a labelled match for a non-swept PR does not suppress the fallback for a swept one ---
# The exact gap the review on #2689 found: a labelled escalation is open for
# PR 1153, which has not merged this round (it is not in prs.json, so the
# labelled listing's match for it is not "for a PR currently being swept"),
# while a label-less escalation for PR 1152 — merged this round — sits
# unfound by the labelled listing. Testing `esc_rows` (any labelled match at
# all) for emptiness would see the 1153 match and skip the fallback,
# permanently stranding the label-less escalation for 1152. The fallback
# must trigger whenever the labelled listing has no match for a PR actually
# in this round's merged listing — regardless of what else it matched.
c="$tmp_dir/case13b"; mkdir -p "$c"
jq -n '[{number: 1152, url: "https://github.com/x/y/pull/1152",
         body: "A direct merge, no issue to close.",
         mergeCommit: {oid: "lbl005"},
         mergedAt: "2026-09-06T15:07:00Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
jq -n '[{number: 1162, url: "https://github.com/x/y/issues/1162",
         body: "pr-1153-approver-adjudication"}]' > "$c/esc-issues.json"
jq -n '[{number: 1172, url: "https://github.com/x/y/issues/1172",
         body: "Item: `pr-1152-approver-adjudication` · pull request https://github.com/x/y/pull/1152"}]' \
  > "$c/esc-issues-labelless.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "the swept PR's label-less escalation is retired despite the unrelated labelled match" \
  '{"action":"approver-escalation-retired","pr_url":"https://github.com/x/y/pull/1152","issue_number":1172,"issue_url":"https://github.com/x/y/issues/1172","cause":"merged","merged_by":"a-human","merged_at":"2026-09-06T15:07:00Z"}' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out")"
assert_contains "  ... the label-less fallback listing itself was made" \
  "-R x/y --state open --search approver-adjudication" "$calls"
assert_not_contains "  ... and the unrelated labelled escalation for the non-swept PR is left alone" \
  "issue close 1162" "$calls"

# --- Case 14: a decision-log issue quoting the same reference is excluded from the fallback ---
# The label-less listing has nothing but the body to match on, so without the
# `<!-- agent-ops:decision-log` exclusion a `pw::decision` veto issue
# (`enabler_decision_log_body`, lib/enabler.sh) that happens to quote the
# same `Item: \`pr-<n>-approver-adjudication\`` footer would be mistaken for
# the escalation and closed as if it were one.
c="$tmp_dir/case14"; mkdir -p "$c"
jq -n '[{number: 1250, url: "https://github.com/x/y/pull/1250",
         body: "A direct merge, no issue to close.",
         mergeCommit: {oid: "lbl003"},
         mergedAt: "2026-09-06T15:10:00Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
jq -n '[{number: 1260, url: "https://github.com/x/y/issues/1260",
         body: "<!-- agent-ops:decision-log item=pr-1250-approver-adjudication repo=x/y reason_key=foo -->\n\n## Decision taken by the pipeline\n\n---\nItem: `pr-1250-approver-adjudication` · repo `x/y`"}]' \
  > "$c/esc-issues-labelless.json"

out="$(run_sweep "$c")"
calls="$(cat "$c/calls.log")"
assert_eq "a decision-log issue quoting the same reference is left alone" '' \
  "$(jq -c 'select(.action == "approver-escalation-retired")' <<<"$out" 2>/dev/null || true)"
assert_not_contains "  ... and no close call is made for it" "issue close 1260" "$calls"

# --- Case 15: the label-less fallback listing itself fails ----------------------------
c="$tmp_dir/case15"; mkdir -p "$c"
jq -n '[{number: 1350, url: "https://github.com/x/y/pull/1350",
         body: "A direct merge, no issue to close.",
         mergeCommit: {oid: "lbl004"},
         mergedAt: "2026-09-06T15:15:00Z", mergedBy: {login: "a-human"}}]' > "$c/prs.json"
: > "$c/fail-esc-list-labelless"

out="$(run_sweep "$c")"
assert_contains "a failed label-less fallback listing is warned about, not read as \"nothing is escalated\"" \
  "could not list open issues for the label-less approver-adjudication fallback" \
  "$(jq -r 'select(.action == "warning") | .detail' <<<"$out")"

# --- Case 12: two repositories sharing one state dir don't erase each other's merge-observed keys ---
# `lib/standdown.sh`'s 2.1c sweep invokes this script once per configured
# repository, all against one shared state_dir and therefore one seen-file
# (agent-ops#2476). The first repo's own write must not wipe the second
# repo's previously recorded keys, and vice versa — and a repo's own
# already-seen key must still not re-emit after a *different* repo's own
# invocation has written to the shared file in between.
c="$tmp_dir/case12"; mkdir -p "$c"
shared_state="$tmp_dir/case12-state"

jq -n '[{number: 1200, url: "https://github.com/a/one/pull/1200",
         body: "<!-- agent-ops:closes-issue item=1201 -->",
         mergeCommit: {oid: "aaa111"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-1201"

out1="$(run_sweep_for "a/one" "$c" "$shared_state")"
assert_eq "the first repo's merge instant is reported" \
  '{"action":"merge-observed","pr_number":1200,"pr_url":"https://github.com/a/one/pull/1200","item":"1201","merge_sha":"aaa111"}' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out1")"

jq -n '[{number: 1300, url: "https://github.com/b/two/pull/1300",
         body: "<!-- agent-ops:closes-issue item=1301 -->",
         mergeCommit: {oid: "bbb222"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-1301"

out2="$(run_sweep_for "b/two" "$c" "$shared_state")"
assert_eq "the second repo's own merge instant is reported too" \
  '{"action":"merge-observed","pr_number":1300,"pr_url":"https://github.com/b/two/pull/1300","item":"1301","merge_sha":"bbb222"}' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out2")"

seen_file="$shared_state/sweep-closed-issues-merge-observed-seen.json"
assert_contains "  ... and the seen-file still holds the first repo's key after the second repo's write" \
  '"a/one#1200"' "$(cat "$seen_file")"
assert_contains "  ... alongside the second repo's own key" \
  '"b/two#1300"' "$(cat "$seen_file")"

jq -n '[{number: 1200, url: "https://github.com/a/one/pull/1200",
         body: "<!-- agent-ops:closes-issue item=1201 -->",
         mergeCommit: {oid: "aaa111"}}]' > "$c/prs.json"

out3="$(run_sweep_for "a/one" "$c" "$shared_state")"
assert_eq "  ... and a later run back on the first repo does not re-emit its own already-seen key" '' \
  "$(jq -c 'select(.action == "merge-observed")' <<<"$out3" 2>/dev/null || true)"

# --- Case 16: a pull request's own closingIssuesReferences names a second issue ---
# agent-ops#2851: PR #2812 closed both #2801 and #2813, but the marker/branch
# resolution above only ever anchors a single target (#2801 here), so #2813
# sat open for five days after #2801 closed within the half hour. Every
# same-repository issue `closingIssuesReferences` names beyond that single
# target must be closed too, under the same budget.
c="$tmp_dir/case16"; mkdir -p "$c"
state16="$tmp_dir/case16-state"
jq -n '[{number: 2812, url: "https://github.com/x/y/pull/2812",
         body: "Fixes #2801.\n\n<!-- agent-ops:closes-issue item=2801 -->",
         mergeCommit: {oid: "mno678"},
         closingIssuesReferences: [
           {number: 2801, repository: {name: "y", owner: {login: "x"}}},
           {number: 2813, repository: {name: "y", owner: {login: "x"}}}
         ]}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-2801"
jq -n '{state: "open"}' > "$c/issue-2813"

out="$(run_sweep_for "x/y" "$c" "$state16")"
calls="$(cat "$c/calls.log")"

assert_eq "the marker's own target is left alone (already closed)" '' \
  "$(jq -c 'select(.action == "closed" and .issue == 2801)' <<<"$out" 2>/dev/null || true)"
assert_eq "  ... but the second, closingIssuesReferences-named issue is closed too" \
  '{"action":"closed","issue":2813,"pr_number":2812,"pr_url":"https://github.com/x/y/pull/2812"}' \
  "$(jq -c 'select(.action == "closed")' <<<"$out")"
assert_contains "  ... citing closingIssuesReferences as its own evidence, not the marker's" \
  "also names this issue among the issues it closes" "$calls"
assert_not_contains "  ... and the already-closed marker target is never reclosed" \
  "issue close 2801" "$calls"

# --- Case 17: a persistent cursor reaches a merged pull request the "most ---
# --- recently updated" window has already pushed out ------------------------------
# agent-ops#2851: PR #2425 merged 2026-10-20 and met every closing criterion,
# but #2393 sat open for three weeks because it never again surfaced near the
# top of the "most recently updated" ordering. A second, persistent,
# ascending-by-creation listing must still reach it — and the cursor it
# leaves behind must make the next pass continue from there, not restart.
c="$tmp_dir/case17"; mkdir -p "$c"
state17="$tmp_dir/case17-state"
jq -n '[{number: 5000, url: "https://github.com/x/y/pull/5000",
         body: "<!-- agent-ops:closes-issue item=5001 -->",
         mergeCommit: {oid: "unrelated"}}]' > "$c/prs.json"
jq -n '{state: "closed"}' > "$c/issue-5001"
jq -n '[{number: 2425, url: "https://github.com/x/y/pull/2425",
         body: "Implements #2393.\n\n<!-- agent-ops:closes-issue item=2393 -->",
         mergeCommit: {oid: "cur001"}, createdAt: "2026-10-20T23:00:00Z"}]' \
  > "$c/cursor-prs.json"
jq -n '{state: "open"}' > "$c/issue-2393"

out1="$(run_sweep_for "x/y" "$c" "$state17")"
assert_eq "the pull request the window alone would miss is still found and closed" \
  '{"action":"closed","issue":2393,"pr_number":2425,"pr_url":"https://github.com/x/y/pull/2425"}' \
  "$(jq -c 'select(.action == "closed" and .issue == 2393)' <<<"$out1")"

cursor_file="$state17/sweep-closed-issues-cursor.json"
assert_contains "  ... and the cursor is saved past it" \
  '"x/y":{"created_at":"2026-10-20T23:00:00Z"}' "$(cat "$cursor_file")"

jq -n '[{number: 2450, url: "https://github.com/x/y/pull/2450",
         body: "Implements #2394.\n\n<!-- agent-ops:closes-issue item=2394 -->",
         mergeCommit: {oid: "cur002"}, createdAt: "2026-10-21T00:00:00Z"}]' \
  > "$c/cursor-prs-next.json"
jq -n '{state: "open"}' > "$c/issue-2394"

out2="$(run_sweep_for "x/y" "$c" "$state17")"
calls="$(cat "$c/calls.log")"
assert_contains "  ... so the next pass queries at or past the saved cursor, not from the start" \
  "created:>=2026-10-20T23:00:00Z" "$calls"
assert_eq "  ... and finds the next stray batch along, not the one already handled" \
  '{"action":"closed","issue":2394,"pr_number":2450,"pr_url":"https://github.com/x/y/pull/2450"}' \
  "$(jq -c 'select(.action == "closed" and .issue == 2394)' <<<"$out2")"
assert_contains "  ... advancing the saved cursor again" \
  '"x/y":{"created_at":"2026-10-21T00:00:00Z"}' "$(cat "$cursor_file")"

# --- Case 18: the cursor does not advance past a batch the shared budget ---
# --- left unfinished, and a later pass still reaches the deferred PR ------------
# agent-ops#2869 review: `cursor_newest_created_at` used to be written
# unconditionally over the whole cursor batch, even though `close_named_issue`
# defers once the shared `max_actions` budget is spent. The next pass then
# searched strictly past that point, so a cursor-batch pull request whose own
# close was deferred became permanently unreachable — it is too old to ever
# resurface in the "most recently updated" window either. Here the window
# listing alone spends the whole budget, so the one cursor-sourced pull
# request is deferred; the cursor must stay put until a later pass actually
# finishes it.
c="$tmp_dir/case18"; mkdir -p "$c"
state18="$tmp_dir/case18-state"

jq -n '[
  {number: 6001, url: "https://github.com/x/y/pull/6001", mergeCommit: {oid: "w1"},
   body: "<!-- agent-ops:closes-issue item=6011 -->"},
  {number: 6002, url: "https://github.com/x/y/pull/6002", mergeCommit: {oid: "w2"},
   body: "<!-- agent-ops:closes-issue item=6012 -->"},
  {number: 6003, url: "https://github.com/x/y/pull/6003", mergeCommit: {oid: "w3"},
   body: "<!-- agent-ops:closes-issue item=6013 -->"}
]' > "$c/prs.json"
for n in 6011 6012 6013; do jq -n '{state: "open"}' > "$c/issue-$n"; done

jq -n '[{number: 6100, url: "https://github.com/x/y/pull/6100",
         body: "<!-- agent-ops:closes-issue item=6101 -->",
         mergeCommit: {oid: "cur100"}, createdAt: "2026-11-01T00:00:00Z"}]' \
  > "$c/cursor-prs.json"
jq -n '{state: "open"}' > "$c/issue-6101"

out1="$(run_sweep_for "x/y" "$c" "$state18")"
assert_eq "the window's three closes spend the whole per-run budget" 3 \
  "$(jq -c 'select(.action == "closed")' <<<"$out1" | wc -l | tr -d ' ')"
assert_eq "the cursor-batch pull request's own close is deferred, not skipped silently" \
  '{"action":"deferred","remaining":1}' \
  "$(jq -c 'select(.action == "deferred")' <<<"$out1")"
assert_eq "  ... so its issue is left open" '' \
  "$(jq -c 'select(.action == "closed" and .issue == 6101)' <<<"$out1" 2>/dev/null || true)"

cursor_file18="$state18/sweep-closed-issues-cursor.json"
assert_eq "  ... and the cursor is not advanced past the batch it could not finish" "" \
  "$(cat "$cursor_file18" 2>/dev/null || true)"

# Simulate: the window's three issues really are closed now, by the close
# calls the first run just made — only the deferred one is still open.
for n in 6011 6012 6013; do jq -n '{state: "closed"}' > "$c/issue-$n"; done

out2="$(run_sweep_for "x/y" "$c" "$state18")"
assert_eq "a later pass — the cursor was never advanced — still finds the deferred pull request" \
  '{"action":"closed","issue":6101,"pr_number":6100,"pr_url":"https://github.com/x/y/pull/6100"}' \
  "$(jq -c 'select(.action == "closed")' <<<"$out2")"
assert_contains "  ... and the cursor now advances, since this batch finished clean" \
  '"x/y":{"created_at":"2026-11-01T00:00:00Z"}' "$(cat "$cursor_file18")"

# --- Case 19: a cursor-sourced issue that 404s on every read, three ---------
# --- consecutive passes running, gets skip-listed, and the cursor then -----
# --- advances past it; a louder warning names what was skipped -------------
# agent-ops#2891: the cursor-advance gate above (Case 18) deliberately holds
# the cursor on *any* incomplete cursor-sourced row, including a permanently
# unreadable one — an issue deleted, transferred, or never existing at the
# number a malformed marker names. Nothing distinguished that from Case 18's
# ordinary, self-resolving budget defer, so the walk wedged behind it
# forever. Three consecutive passes blocked by the same pull request now
# skip-lists it instead, and the gate stops honouring that one pull request
# from then on.
c="$tmp_dir/case19"; mkdir -p "$c"
state19="$tmp_dir/case19-state"
cursor_file19="$state19/sweep-closed-issues-cursor.json"

jq -n '[]' > "$c/prs.json"
jq -n '[{number: 7100, url: "https://github.com/x/y/pull/7100",
         body: "<!-- agent-ops:closes-issue item=7101 -->",
         mergeCommit: {oid: "s1"}, createdAt: "2026-11-05T00:00:00Z"}]' \
  > "$c/cursor-prs.json"
# No issue-7101 fixture at all: the stub's issue-read branch exits 1 for a
# number it has no fixture for, modelling a 404.

out1="$(run_sweep_for "x/y" "$c" "$state19")"
assert_contains "pass 1: the ordinary per-run warning fires" \
  "could not read issue #7101" "$out1"
assert_not_contains "  ... but nothing is skip-listed on the first failure" \
  "skip-listing" "$out1"
assert_contains "  ... and the stall counter starts at 1" \
  '"x/y":{"stall":{"pr_number":7100,"count":1}}' "$(cat "$cursor_file19")"

out2="$(run_sweep_for "x/y" "$c" "$state19")"
assert_not_contains "pass 2: still not skip-listed" "skip-listing" "$out2"
assert_contains "  ... and the stall counter increments" \
  '"x/y":{"stall":{"pr_number":7100,"count":2}}' "$(cat "$cursor_file19")"

out3="$(run_sweep_for "x/y" "$c" "$state19")"
assert_contains "pass 3: the threshold is reached, and skip-listing is reported loudly" \
  "issue #7101 (named by PR #7100) has failed to close on 3 consecutive passes" \
  "$out3"
assert_contains "  ... the pull request is skip-listed and the stall counter clears" \
  '"x/y":{"skip_list":[7100]}' "$(cat "$cursor_file19")"

out4="$(run_sweep_for "x/y" "$c" "$state19")"
assert_not_contains "pass 4: no fresh skip-listing — it already happened" \
  "skip-listing" "$out4"
assert_contains "  ... and the cursor now advances past the skip-listed pull request" \
  '"x/y":{"created_at":"2026-11-05T00:00:00Z","skip_list":[7100]}' \
  "$(cat "$cursor_file19")"

# --- Case 20: a stall that resolves before the threshold clears entirely ---
# A transient failure must never accumulate toward skip-listing once it
# actually succeeds — only a run of consecutive failures at the same pull
# request counts.
c="$tmp_dir/case20"; mkdir -p "$c"
state20="$tmp_dir/case20-state"
cursor_file20="$state20/sweep-closed-issues-cursor.json"

jq -n '[]' > "$c/prs.json"
jq -n '[{number: 7200, url: "https://github.com/x/y/pull/7200",
         body: "<!-- agent-ops:closes-issue item=7201 -->",
         mergeCommit: {oid: "s2"}, createdAt: "2026-11-06T00:00:00Z"}]' \
  > "$c/cursor-prs.json"
jq -n '{state: "open"}' > "$c/issue-7201"
touch "$c/fail-close-7201"

run_sweep_for "x/y" "$c" "$state20" >/dev/null
assert_contains "pass 1: the close call fails and the stall counter starts" \
  '"x/y":{"stall":{"pr_number":7200,"count":1}}' "$(cat "$cursor_file20")"

rm "$c/fail-close-7201"
out2="$(run_sweep_for "x/y" "$c" "$state20")"
assert_eq "pass 2: the close now succeeds" \
  '{"action":"closed","issue":7201,"pr_number":7200,"pr_url":"https://github.com/x/y/pull/7200"}' \
  "$(jq -c 'select(.action == "closed")' <<<"$out2")"
assert_not_contains "  ... and the stall clears rather than reaching the threshold" \
  '"stall"' "$(cat "$cursor_file20")"
assert_contains "  ... with the cursor now free to advance" \
  '"x/y":{"created_at":"2026-11-06T00:00:00Z"}' "$(cat "$cursor_file20")"

# --- Case 21: a different blocking pull request on the very next pass ------
# --- resets the counter instead of accumulating across unrelated PRs -------
c="$tmp_dir/case21"; mkdir -p "$c"
state21="$tmp_dir/case21-state"
cursor_file21="$state21/sweep-closed-issues-cursor.json"

jq -n '[]' > "$c/prs.json"
jq -n '[{number: 7300, url: "https://github.com/x/y/pull/7300",
         body: "<!-- agent-ops:closes-issue item=7301 -->",
         mergeCommit: {oid: "s3"}, createdAt: "2026-11-07T00:00:00Z"}]' \
  > "$c/cursor-prs.json"
jq -n '{state: "open"}' > "$c/issue-7301"
touch "$c/fail-close-7301"

run_sweep_for "x/y" "$c" "$state21" >/dev/null
assert_contains "pass 1: PR #7300 blocks, the counter starts at 1" \
  '"x/y":{"stall":{"pr_number":7300,"count":1}}' "$(cat "$cursor_file21")"

jq -n '[{number: 7400, url: "https://github.com/x/y/pull/7400",
         body: "<!-- agent-ops:closes-issue item=7401 -->",
         mergeCommit: {oid: "s4"}, createdAt: "2026-11-08T00:00:00Z"}]' \
  > "$c/cursor-prs.json"
jq -n '{state: "open"}' > "$c/issue-7401"
touch "$c/fail-close-7401"

run_sweep_for "x/y" "$c" "$state21" >/dev/null
assert_contains "pass 2: a different pull request (#7400) blocks instead, resetting the counter" \
  '"x/y":{"stall":{"pr_number":7400,"count":1}}' "$(cat "$cursor_file21")"

# --- Case 22: a budget-deferred pass preserves an already-running stall ----
# --- count rather than wiping it, and a later real stall resumes from it ---
# agent-ops#2891 review: $blocking_stall_pr is empty on a pass where the
# shared budget, not a real failure, left the stalled cursor-sourced row
# unreached — $cursor_batch_incomplete still holds the gate for it, same as
# Case 18. Clearing the persisted counter on such a pass (rather than
# carrying it forward unchanged) would let recurring budget exhaustion wipe
# out progress toward the skip-list threshold indefinitely, even though the
# row itself never stopped being stuck.
c="$tmp_dir/case22"; mkdir -p "$c"
state22="$tmp_dir/case22-state"
cursor_file22="$state22/sweep-closed-issues-cursor.json"

jq -n '[]' > "$c/prs.json"
jq -n '[{number: 8100, url: "https://github.com/x/y/pull/8100",
         body: "<!-- agent-ops:closes-issue item=8101 -->",
         mergeCommit: {oid: "t1"}, createdAt: "2026-11-09T00:00:00Z"}]' \
  > "$c/cursor-prs.json"
jq -n '{state: "open"}' > "$c/issue-8101"
touch "$c/fail-close-8101"

run_sweep_for "x/y" "$c" "$state22" >/dev/null
assert_contains "pass 1: PR #8100 fails to close — a real stall starts at 1" \
  '"x/y":{"stall":{"pr_number":8100,"count":1}}' "$(cat "$cursor_file22")"

# The window alone now spends the whole per-run budget, so the cursor-sourced
# PR #8100 — still blocked, but never actually reached this pass — is merely
# deferred, not re-confirmed as a stall.
jq -n '[
  {number: 8001, url: "https://github.com/x/y/pull/8001", mergeCommit: {oid: "u1"},
   body: "<!-- agent-ops:closes-issue item=8011 -->"},
  {number: 8002, url: "https://github.com/x/y/pull/8002", mergeCommit: {oid: "u2"},
   body: "<!-- agent-ops:closes-issue item=8012 -->"},
  {number: 8003, url: "https://github.com/x/y/pull/8003", mergeCommit: {oid: "u3"},
   body: "<!-- agent-ops:closes-issue item=8013 -->"}
]' > "$c/prs.json"
for n in 8011 8012 8013; do jq -n '{state: "open"}' > "$c/issue-$n"; done

out2="$(run_sweep_for "x/y" "$c" "$state22")"
assert_eq "pass 2: the window's three closes spend the whole per-run budget" 3 \
  "$(jq -c 'select(.action == "closed")' <<<"$out2" | wc -l | tr -d ' ')"
assert_eq "  ... so PR #8100's own cursor-sourced row is deferred, not reached" \
  '{"action":"deferred","remaining":1}' \
  "$(jq -c 'select(.action == "deferred")' <<<"$out2")"
assert_contains "  ... and the already-running stall count survives unchanged" \
  '"x/y":{"stall":{"pr_number":8100,"count":1}}' "$(cat "$cursor_file22")"

# Budget is free again, and PR #8100 still fails to close — a real stall,
# resuming from the count the deferred pass in between carried forward.
jq -n '[]' > "$c/prs.json"

run_sweep_for "x/y" "$c" "$state22" >/dev/null
assert_contains "pass 3: PR #8100 fails again — the count resumes from 1, not from 0" \
  '"x/y":{"stall":{"pr_number":8100,"count":2}}' "$(cat "$cursor_file22")"


# --- Case 23: a failed cursor-side listing preserves an already-running ---
# --- stall count rather than wiping it (agent-ops#2908) --------------------
# A transient `gh pr list` failure on the cursor-side call degrades
# $cursor_prs_json to [] with only a warning — which, with no flag of its
# own, would look exactly like a pass that genuinely found nothing
# cursor-sourced-incomplete and clear any stall this slug was carrying, even
# though the blocking pull request was never actually reached this pass.
c="$tmp_dir/case23"; mkdir -p "$c"
state23="$tmp_dir/case23-state"
cursor_file23="$state23/sweep-closed-issues-cursor.json"

jq -n '[]' > "$c/prs.json"
jq -n '[{number: 9100, url: "https://github.com/x/y/pull/9100",
         body: "<!-- agent-ops:closes-issue item=9101 -->",
         mergeCommit: {oid: "v1"}, createdAt: "2026-11-09T00:00:00Z"}]' \
  > "$c/cursor-prs.json"
jq -n '{state: "open"}' > "$c/issue-9101"
touch "$c/fail-close-9101"

run_sweep_for "x/y" "$c" "$state23" >/dev/null
assert_contains "pass 1: PR #9100 fails to close — a real stall starts at 1" \
  '"x/y":{"stall":{"pr_number":9100,"count":1}}' "$(cat "$cursor_file23")"

# The cursor-side listing call itself now fails outright — PR #9100's row
# is never reached this pass, so this must not count as the gate resolving.
touch "$c/fail-cursor-list"
run_sweep_for "x/y" "$c" "$state23" >/dev/null
assert_contains "pass 2: the cursor listing itself fails — the stall survives unchanged" \
  '"x/y":{"stall":{"pr_number":9100,"count":1}}' "$(cat "$cursor_file23")"

# The listing recovers, and PR #9100 still fails to close — the count
# resumes from 1, never having been wiped by the failed listing in between.
rm -f "$c/fail-cursor-list"
run_sweep_for "x/y" "$c" "$state23" >/dev/null
assert_contains "pass 3: the count resumes from 1, not from 0" \
  '"x/y":{"stall":{"pr_number":9100,"count":2}}' "$(cat "$cursor_file23")"

# --- Case 24: a PR body past the single-argv cap doesn't crash the union ----------
# (agent-ops#3098) — the union of the two listings passes each one's full JSON
# text, PR bodies included, through `jq --argjson`. Once either listing's text
# alone crosses the kernel's single-argument cap (MAX_ARG_STRLEN, 131072 bytes
# on Linux) that `jq` exec fails outright with "Argument list too long" before
# jq ever runs, and the union — and every merged PR's issue-close behind it —
# silently goes empty. Sized well past that cap, not merely near it, so this
# keeps testing something once the cap itself, or the fixture bodies, change
# size.
over_cap_body="$(head -c 200000 /dev/zero | tr '\0' 'x')"
if /bin/true "$over_cap_body" 2>/dev/null; then
  printf 'ok   - this kernel imposes no single-argument cap; Case 24 has nothing to guard\n'
else
  c="$tmp_dir/case24"; mkdir -p "$c"
  # $over_cap_body goes to jq via --rawfile, never --arg: an --arg value is
  # itself argv, so building the fixture that way would trip the very cap
  # this case means to test, before the sweep script is even reached.
  over_cap_body_file="$c/over-cap-body.txt"
  printf '%s' "$over_cap_body" > "$over_cap_body_file"
  jq -n --rawfile body "$over_cap_body_file" \
    '[{number: 9200, url: "https://github.com/x/y/pull/9200",
       body: ("<!-- agent-ops:closes-issue item=9201 -->\n" + $body),
       mergeCommit: {oid: "v24"}}]' > "$c/prs.json"
  jq -n '{state: "open"}' > "$c/issue-9201"

  out="$(run_sweep "$c")"
  assert_eq "a PR body past the single-argv cap still gets its issue closed" \
    '{"action":"closed","issue":9201,"pr_number":9200,"pr_url":"https://github.com/x/y/pull/9200"}' \
    "$(jq -c 'select(.action == "closed")' <<<"$out")"
fi

if (( failures > 0 )); then
  echo "$failures failure(s)"
  exit 1
fi
echo "all tests passed"
