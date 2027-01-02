#!/usr/bin/env bash
#
# test/pager-invariants.test.sh — the invariants lib/pager-invariants.sh
# ships with: agent-ops#1278's `verdict-unanimous` (fixture heartbeat sets)
# and `page-outlived-item` (a stubbed `gh`); agent-ops#1282's five
# peer-vantage invariants; agent-ops#1281's seven selection/ledger
# invariants (idle-with-demand, coordinator-fit-ladder-pinned, work-order-repaired-rate,
# blocked-label-orphaned, claim-unreconciled, escalation-burst,
# digest-truncated); agent-ops#2277's `gather-claimed-degraded`; agent-ops#2698's
# `memory-cgroup`.
#
# lib/pager.sh's own registry/state-machine/remedy-class behaviour is
# test/pager.test.sh's job; this file calls each invariant's EVAL_FN and
# remedy function directly rather than through pager_evaluate, since what
# it is proving is what fires and what the remedy actually does — not the
# claim/hysteresis/event-sourcing machinery around it.
#
# No test framework is used (none exists elsewhere in this repo). Run it
# directly:
#
#   ./test/pager-invariants.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=lib/pager.sh
. "$SCRIPT_DIR/lib/pager.sh"
# shellcheck source=lib/pager-invariants.sh
. "$SCRIPT_DIR/lib/pager-invariants.sh"
# agent-ops#1281's own three invariants need these for the real detection
# functions (requirement 38b's release path, the #815 correction-comment
# convention, requirement 36d's reason-key fingerprint) rather than a
# reimplementation.
# shellcheck source=lib/config-schema.sh
. "$SCRIPT_DIR/lib/config-schema.sh"
# shellcheck source=lib/cycle-state.sh
. "$SCRIPT_DIR/lib/cycle-state.sh"
# shellcheck source=lib/refinement.sh
. "$SCRIPT_DIR/lib/refinement.sh"
# shellcheck source=lib/label-marker.sh
. "$SCRIPT_DIR/lib/label-marker.sh"
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"
# shellcheck source=lib/escalation-autonomy.sh
. "$SCRIPT_DIR/lib/escalation-autonomy.sh"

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
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# --- verdict-unanimous ---------------------------------------------------------

# DOCTOR_FAILS is optional and is a JSON array — the bounded `fails`
# scripts/state-sync.sh folds into the heartbeat (agent-ops#1397). Omitting it
# leaves the `doctor` object exactly the `{timestamp, verdict}` shape every
# peer published before that, which is what keeps the no-detail cases below
# honest about an older peer rather than merely about an empty array.
# ROLE is the row's published `role` — `active`, a standby's, or `unknown`
# (scripts/publish-dashboard.sh's own value for a peer whose heartbeat
# carries none). An empty ROLE leaves the field out altogether, which is the
# shape a row built before the field existed has. One builder for every
# invariant's rows, so a fixture cannot drift from what
# scripts/publish-dashboard.sh actually assembles.
node_row() {  # node_row NAME STALE ROLE STAGE_VERDICT UPDATER_STATUS DOCTOR_VERDICT [DOCTOR_FAILS]
  jq -nc --arg n "$1" --argjson stale "$2" --arg role "$3" \
         --arg sv "$4" --arg us "$5" --arg dv "$6" \
         --argjson df "${7:-null}" '
    {node: $n, stale: $stale}
    + (if $role == "" then {} else {role: $role} end)
    + {stage_health: (if $sv == "" then null else {stages: {coordinator: {verdict: $sv}}} end),
       updater: (if $us == "" then null else {status: $us} end),
       doctor: (if $dv == "" then null
                else ({verdict: $dv} + (if $df == null then {} else {fails: $df} end))
                end)}'
}
# fleet_rows ROW... -> a JSON array of however many rows it was given. Built
# by feeding each row to `jq -s` on stdin rather than process substitution
# (`<(...)`): this sandbox's /dev/fd entries are not always openable by a
# second process, so `<(...)` is avoided throughout this file.
fleet_rows() { printf '%s\n' "$@" | jq -sc '.'; }

fleet3_all_failing="$(fleet_rows "$(node_row n1 false active failing "" "")" \
  "$(node_row n2 false active failing "" "")" "$(node_row n3 false active failing "" "")")"
verdict="$(pager_eval_verdict_unanimous "$fleet3_all_failing" /dev/null)"
assert_eq "three active nodes, the same stage failing on all: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the #1071 signature" "1" "$(grep -c '#1071' <<<"$(jq -r '.evidence' <<<"$verdict")")"

fleet3_split="$(fleet_rows "$(node_row n1 false active failing "" "")" \
  "$(node_row n2 false active ok "" "")" "$(node_row n3 false active failing "" "")")"
verdict="$(pager_eval_verdict_unanimous "$fleet3_split" /dev/null)"
assert_eq "three active nodes, only two agree: does not fire" "false" "$(jq -r '.firing' <<<"$verdict")"

fleet_one_active="$(fleet_rows "$(node_row n1 false active failing "" "")" \
  "$(node_row n2 true active failing "" "")" "$(node_row n3 true active failing "" "")")"
verdict="$(pager_eval_verdict_unanimous "$fleet_one_active" /dev/null)"
assert_eq "fewer than two active nodes: never unanimous, even if all named nodes agree" \
  "false" "$(jq -r '.firing' <<<"$verdict")"

fleet_stale_disagrees="$(fleet_rows "$(node_row n1 false active failing "" "")" \
  "$(node_row n2 false active failing "" "")" "$(node_row n3 true active ok "" "")")"
verdict="$(pager_eval_verdict_unanimous "$fleet_stale_disagrees" /dev/null)"
assert_eq "a stale node's own disagreement does not break the active nodes' unanimity" \
  "true" "$(jq -r '.firing' <<<"$verdict")"

fleet3_updater_stuck="$(fleet_rows "$(node_row n1 false active "" stuck "")" \
  "$(node_row n2 false active "" stuck "")" "$(node_row n3 false active "" stuck "")")"
verdict="$(pager_eval_verdict_unanimous "$fleet3_updater_stuck" /dev/null)"
assert_eq "updater.status stuck on every active node: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
fleet3_updater_split="$(fleet_rows "$(node_row n1 false active "" stuck "")" \
  "$(node_row n2 false active "" stuck "")" "$(node_row n3 false active "" running "")")"
assert_eq "  ... two active nodes stuck, one running: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_verdict_unanimous "$fleet3_updater_split" /dev/null)")"

fleet3_doctor_fail="$(fleet_rows "$(node_row n1 false active "" "" fail)" \
  "$(node_row n2 false active "" "" fail)" "$(node_row n3 false active "" "" fail)")"
verdict="$(pager_eval_verdict_unanimous "$fleet3_doctor_fail" /dev/null)"
assert_eq "doctor.verdict fail on every active node: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... a peer publishing no fails at all names no check, rather than an empty one" \
  "0" "$(grep -c 'failing on every one of them' <<<"$(jq -r '.evidence' <<<"$verdict")")"

# agent-ops#1397: the failing check travels with the verdict, so the page
# names it instead of sending someone to read four nodes' .doctor-status.json
# by hand — which is exactly what #1398 cost.
d_write='Poetic-Poems/poetic is readable but not writable with this token — a cycle would claim work here and lose it at push'
d_state='Poetic-Poems/agent-ops-state is readable but not writable with this token — this node could fetch fleet state and never publish its own'
shared_fails="$(jq -nc --arg a "$d_write" --arg b "$d_state" '[$a, $b]')"
fleet3_doctor_named="$(fleet_rows "$(node_row n1 false active "" "" fail "$shared_fails")" \
  "$(node_row n2 false active "" "" fail "$shared_fails")" \
  "$(node_row n3 false active "" "" fail "$shared_fails")")"
verdict="$(pager_eval_verdict_unanimous "$fleet3_doctor_named" /dev/null)"
evidence="$(jq -r '.evidence' <<<"$verdict")"
assert_eq "a fail every node shares still fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... and the evidence names the check, not merely the verdict" \
  "1" "$(grep -cF "$d_write" <<<"$evidence")"
assert_eq "  ... naming the second shared check too" \
  "1" "$(grep -cF "$d_state" <<<"$evidence")"
assert_eq "  ... and still carries the #1071 signature it always did" \
  "1" "$(grep -c '#1071' <<<"$evidence")"

# Only the intersection: a check one node alone reports is not what the
# unanimity is about, and naming it would point the reader at the wrong node.
odd_fails="$(jq -nc --arg a "$d_write" '[$a, "n2 alone says this"]')"
fleet3_doctor_partial="$(fleet_rows "$(node_row n1 false active "" "" fail "$shared_fails")" \
  "$(node_row n2 false active "" "" fail "$odd_fails")" \
  "$(node_row n3 false active "" "" fail "$shared_fails")")"
evidence="$(jq -r '.evidence' <<<"$(pager_eval_verdict_unanimous "$fleet3_doctor_partial" /dev/null)")"
assert_eq "a check every node shares is named" "1" "$(grep -cF "$d_write" <<<"$evidence")"
assert_eq "  ... while one node's own extra fail is not" \
  "0" "$(grep -c 'n2 alone says this' <<<"$evidence")"
assert_eq "  ... and neither is a check the other two share but n2 does not" \
  "0" "$(grep -cF "$d_state" <<<"$evidence")"

# Nodes failing genuinely different checks: the verdict is still unanimous,
# so it still fires, but there is no shared check to name and inventing one
# would be worse than the bare verdict.
disjoint_a="$(jq -nc '["only n1 and n3 say this"]')"
disjoint_b="$(jq -nc '["only n2 says this"]')"
fleet3_doctor_disjoint="$(fleet_rows "$(node_row n1 false active "" "" fail "$disjoint_a")" \
  "$(node_row n2 false active "" "" fail "$disjoint_b")" \
  "$(node_row n3 false active "" "" fail "$disjoint_a")")"
verdict="$(pager_eval_verdict_unanimous "$fleet3_doctor_disjoint" /dev/null)"
assert_eq "nodes failing different checks still fire on the unanimous verdict" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... but no check is named, rather than the wrong one" \
  "0" "$(grep -c 'failing on every one of them' <<<"$(jq -r '.evidence' <<<"$verdict")")"

# At most two, however many they share: this is a page title's worth of
# evidence, not the whole array.
many_fails="$(jq -nc '["check one","check two","check three","check four"]')"
fleet3_doctor_many="$(fleet_rows "$(node_row n1 false active "" "" fail "$many_fails")" \
  "$(node_row n2 false active "" "" fail "$many_fails")" \
  "$(node_row n3 false active "" "" fail "$many_fails")")"
evidence="$(jq -r '.evidence' <<<"$(pager_eval_verdict_unanimous "$fleet3_doctor_many" /dev/null)")"
assert_eq "four shared fails name the first two" "1" "$(grep -c 'check one' <<<"$evidence")"
assert_eq "  ... and stop there" "0" "$(grep -c 'check three' <<<"$evidence")"

# The stage_health and updater branches carry no detail, and their evidence
# is unchanged to the byte — agent-ops#1397 called their formatting adequate
# and left it alone.
verdict="$(pager_eval_verdict_unanimous "$fleet3_all_failing" /dev/null)"
assert_eq "the stage_health branch's evidence is untouched" \
  "stage_health[coordinator] on every active node (n1, n2, n3) — the #1071 signature: a uniform fleet-wide failure is almost always the reader being wrong, not every node failing alike at once" \
  "$(jq -r '.evidence' <<<"$verdict")"

fleet3_healthy="$(fleet_rows "$(node_row n1 false active ok stuck fail)" \
  "$(node_row n2 false active ok running ok)" "$(node_row n3 false active failing running ok)")"
verdict="$(pager_eval_verdict_unanimous "$fleet3_healthy" /dev/null)"
assert_eq "no single signal is unanimous across all three: does not fire" \
  "false" "$(jq -r '.firing' <<<"$verdict")"

# --- verdict-unanimous remedy: files a pw::type:tech-debt issue against the reader
#
# One `gh` stub for the rest of this file, driven by state variables rather
# than a mid-file redefinition — a second `gh() { ... }` later on reads as
# dead code to a static reader (and to shellcheck) even though it is real,
# temporally-scoped behaviour; a single function with a case per subcommand
# has no such ambiguity.

GH_CALLS_FILE="$WORKDIR/gh-calls"; : > "$GH_CALLS_FILE"
STUB_GH_LIST_OPEN="[]"
# Per-label listings, keyed by the `--label` value the call actually passes.
# The stub answers *by label* rather than returning one fixed array for every
# listing, because the relation `_pager_open_page_issues` needs is a union and
# `gh issue list --label "a,b"` gives an intersection — a label-blind stub
# cannot tell the two apart, and the comma-joined listing this replaced was
# empty against real GitHub while passing every assertion here.
declare -A STUB_GH_LIST_BY_LABEL=()
STUB_GH_CREATE_URL="https://github.com/o/r/issues/701"
STUB_GH_PR_STATE_MAP=""    # "<url>=<state>;<url>=<state>;..." — pr view lookups
STUB_GH_ISSUE_STATE_MAP="" # same shape, for issue view lookups
gh_state_lookup() {  # gh_state_lookup MAP URL -> STATE, default OPEN
  local map="$1" url="$2" pair
  IFS=';' read -ra pairs <<<"$map"
  for pair in "${pairs[@]}"; do
    [[ "${pair%%=*}" == "$url" ]] && { printf '%s' "${pair#*=}"; return 0; }
  done
  printf 'OPEN'
}
stub_gh_label_of() {  # stub_gh_label_of ARGS... -> the value after --label
  local a next=""
  for a in "$@"; do
    [[ "$next" == "label" ]] && { printf '%s' "$a"; return 0; }
    [[ "$a" == "--label" ]] && next="label"
  done
  return 0
}
stub_gh_repo_of() {  # stub_gh_repo_of ARGS... -> the value after -R
  local a next=""
  for a in "$@"; do
    [[ "$next" == "repo" ]] && { printf '%s' "$a"; return 0; }
    [[ "$a" == "-R" ]] && next="repo"
  done
  return 0
}
# agent-ops#1281's own three stub knobs: STUB_GH_EDIT_OK (issue edit's own
# exit status, for blocked-label-orphaned's remedy), STUB_GH_API_MAP (path
# -> value, for digest-truncated's live search/issues counts), and
# STUB_GH_COMMENT_OK (issue comment's own exit status, for
# claim-unreconciled's remedy). agent-ops#1280's own:
# STUB_GH_PR_LIST_BY_REPO (repo -> `gh pr list` JSON array, answered per the
# `-R` repository the call actually names, mirroring `issue list`'s own
# per-label answering above), for pr-unreviewed's own listing. agent-ops#2232's
# own: STUB_GH_EDIT_STDERR, the text a failing `issue edit` writes to stderr —
# the same channel `refinement_label_remove`'s own `STDERR_VAR` capture reads,
# so blocked-label-orphaned's remedy can be tested for passing it through
# rather than discarding it.
STUB_GH_EDIT_OK=1
STUB_GH_EDIT_STDERR="'the-label' not found"
declare -A STUB_GH_API_MAP=()
STUB_GH_COMMENT_OK=1
declare -A STUB_GH_PR_LIST_BY_REPO=()
# agent-ops#3004's own: `_pager_refresh_issue_evidence`'s `gh issue view
# <n> -R <repo> --json title --jq .title` — distinguished from the
# PR/issue-state `issue view <n> -R <repo>` lookup above (no `--json`) by
# whether `--json` is present at all, since both share the same "$1 $2".
# Empty by default, so every existing dedup-free test (STUB_GH_LIST_OPEN is
# always "[]" / empty-by-label in this file) never reaches it.
STUB_GH_VIEW_TITLE=""
gh() {
  printf '%s\n' "$*" >> "$GH_CALLS_FILE"
  if [[ "$1" == "api" ]]; then
    printf '%s' "${STUB_GH_API_MAP[$2]:-}"
    return 0
  fi
  case "$1 $2" in
    "issue list")
      local lbl; lbl="$(stub_gh_label_of "$@")"
      if (( ${#STUB_GH_LIST_BY_LABEL[@]} )); then
        printf '%s' "${STUB_GH_LIST_BY_LABEL[$lbl]:-[]}"
      else
        printf '%s' "$STUB_GH_LIST_OPEN"
      fi
      return 0 ;;
    "pr list")
      local repo; repo="$(stub_gh_repo_of "$@")"
      printf '%s' "${STUB_GH_PR_LIST_BY_REPO[$repo]:-[]}"
      return 0 ;;
    "issue create")
      # Capture --body-file's own content before the caller's own `rm -f`
      # deletes it (issue #1992's own remedy tests need to read what the
      # body actually says, not just that an issue was created) — the stub
      # runs synchronously, ahead of that cleanup, so the file still exists
      # here.
      local create_args=("$@") ci bf=""
      for (( ci=0; ci<${#create_args[@]}; ci++ )); do
        if [[ "${create_args[$ci]}" == "--body-file" ]]; then
          bf="${create_args[$ci+1]}"
          break
        fi
      done
      if [[ -n "$bf" && -f "$bf" ]]; then cp "$bf" "$WORKDIR/last-issue-body"; else : > "$WORKDIR/last-issue-body"; fi
      printf 'created: %s\n' "$STUB_GH_CREATE_URL"; return 0 ;;
    "issue close") return 0 ;;
    "issue comment") if (( STUB_GH_COMMENT_OK )); then return 0; else return 1; fi ;;
    "issue edit") if (( STUB_GH_EDIT_OK )); then return 0; else printf '%s\n' "$STUB_GH_EDIT_STDERR" >&2; return 1; fi ;;
    "pr view") gh_state_lookup "$STUB_GH_PR_STATE_MAP" "$3" ;;
    "issue view")
      if [[ " $* " == *" title "* ]]; then printf '%s' "$STUB_GH_VIEW_TITLE"
      else gh_state_lookup "$STUB_GH_ISSUE_STATE_MAP" "$3"; fi ;;
    *) return 1 ;;
  esac
}
PAGER_REMEDY_REPO="reader/repo"
outcome="$(pager_remedy_verdict_unanimous verdict-unanimous "updater.status=stuck on every active node")"
assert_eq "the remedy reports what it filed" "1" "$(grep -c 'reader/repo#701' <<<"$outcome")"
assert_eq "  ... labelled pw::type:tech-debt" "1" \
  "$(grep '^issue create' "$GH_CALLS_FILE" | grep -c 'pw::type:tech-debt')"
assert_eq "  ... filed in the reader's own repo (PAGER_REMEDY_REPO), unassigned" "0" \
  "$(grep '^issue create' "$GH_CALLS_FILE" | grep -c -- '--assignee')"

PAGER_REMEDY_REPO=""
if pager_remedy_verdict_unanimous verdict-unanimous "x" >/dev/null 2>&1; then
  printf 'FAIL - no PAGER_REMEDY_REPO should return failure\n'; failures=$(( failures + 1 ))
else
  printf 'ok   - no PAGER_REMEDY_REPO returns failure rather than filing nowhere\n'
fi

# --- The declared reduction every invariant is evaluated over (agent-ops#2429)
# `_pager_evaluate_one` hands an EVAL_FN not the union but the union reduced
# by `union_prefilter` to the event types `pager_register_builtin_invariants`
# declares for its key. For every invariant this file drives with a fixture
# union, the verdict over that reduction must equal the verdict over the
# whole fixture — the same `firing`, `evidence` and `nodes` — so a
# declaration that misses a type a fixture uses fails here rather than
# firing a quiet zero in production. test/union-stream.test.sh's program
# check sees the helpers an EVAL_FN reads through (`blocked_items`,
# `refinement_blocked_label_stale`, `_pager_blocked_label_candidate_repos`,
# `refinement_blocked_label_orphaned`, `_pager_pr_unreviewed_candidates`)
# only because its `pager_program_of` appends their bodies by hand, since
# its checker cannot follow a call; this comparison is the second net, for a
# type neither body shows. The
# fixture is padded first with a record of an undeclared type
# (`merge-observed`, the real union's commonest) and a record of another
# type carrying the key's first declared type in a nested object — the one
# shape that passes the byte-level prefilter — so the reduction is a proper
# subset of what the whole-fixture verdict read, and the equality says
# something: recall of every declared line, and the EVAL_FN's own precision
# over the decoy. Each comparison runs right after its invariant's own
# fixture assertions, under the same PAGER_EVAL_* and `gh` stub state.
pager_register_builtin_invariants 180 15 >/dev/null 2>&1
for key in "${PAGER_KEYS[@]}"; do
  assert_eq "built-in invariant '$key' declares the event types it reads" "yes" \
    "$([[ -v "PAGER_EVAL_EVENTS[$key]" ]] && echo yes || echo no)"
done
assert_reduced_verdict_eq() {  # assert_reduced_verdict_eq KEY NODES_JSON LOG_FILE
  local key="$1" nodes="$2" log="$3" fn padded="$WORKDIR/padded.jsonl" reduced="$WORKDIR/reduced.jsonl"
  local first whole over_reduced
  fn="${PAGER_EVAL_FN[$key]}"
  first="${PAGER_EVAL_EVENTS[$key]%% *}"
  {
    printf '{"ts":"2026-01-01T00:00:00Z","node":"n0","cycle":"c0","event":"merge-observed","repo":"o/r","item":"1"}\n'
    cat "$log"
    jq -nc --arg e "${first:-stage-end}" \
      '{ts: "2026-01-01T00:00:01Z", node: "n0", cycle: "c0", event: "log-repaired", nested: {event: $e}}'
  } > "$padded"
  # shellcheck disable=SC2086  # a word list by design.
  union_prefilter "$padded" ${PAGER_EVAL_EVENTS[$key]} > "$reduced"
  assert_eq "$key: the declared reduction of $(basename "$log") is a proper subset of the padded fixture" "yes" \
    "$( (( $(wc -l < "$reduced") < $(wc -l < "$padded") )) && echo yes || echo no)"
  whole="$("$fn" "$nodes" "$padded" | jq -c '{firing, evidence, nodes}')"
  over_reduced="$("$fn" "$nodes" "$reduced" | jq -c '{firing, evidence, nodes}')"
  assert_eq "  ... and the verdict over it equals the verdict over the whole fixture" "$whole" "$over_reduced"
}
assert_reduced_verdict_eq verdict-unanimous "$fleet3_all_failing" /dev/null

# --- viewer-probe-unanimous (agent-ops#2781) --------------------------------

vp_row() {  # vp_row NAME STALE PROBE_SPEC
  # PROBE_SPEC: "NOHOST" for a node whose host-facts record has not arrived
  # yet (.host == null — the collector hasn't run, or hasn't replicated
  # here); "EMPTY" for a node whose host-facts record carries an empty
  # viewer_probe object; otherwise "target:ok,target:ok,..." (ok is
  # "true"/"false") naming every target this node probed. `viewer_probe` is
  # embedded as a top-level sibling field of the host-facts record, the way
  # scripts/publish-dashboard.sh lays it out — never nested under that
  # record's own, differently-shaped `host` sub-object of disk/mem facts.
  local n="$1" stale="$2" probe_spec="$3" host
  case "$probe_spec" in
    NOHOST) host=null ;;
    EMPTY) host='{"viewer_probe":{}}' ;;
    *) host="$(jq -nc --arg s "$probe_spec" \
         '{viewer_probe: ($s | split(",") | map(split(":")) | map({(.[0]): {ok: (.[1] == "true")}}) | add)}')" ;;
  esac
  jq -nc --arg n "$n" --argjson stale "$stale" --argjson host "$host" \
    '{node: $n, stale: $stale, host: $host}'
}

fleet_vp_all_failing="$(fleet_rows "$(vp_row n1 false t1:false,t2:false)" \
  "$(vp_row n2 false t1:false,t2:false)" "$(vp_row n3 false t1:false,t2:false)")"
verdict="$(pager_eval_viewer_probe_unanimous "$fleet_vp_all_failing" /dev/null)"
assert_eq "every target on every active node reads ok:false: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the #1071 signature" "1" "$(grep -c '#1071' <<<"$(jq -r '.evidence' <<<"$verdict")")"

fleet_vp_one_ok="$(fleet_rows "$(vp_row n1 false t1:false,t2:true)" \
  "$(vp_row n2 false t1:false,t2:false)" "$(vp_row n3 false t1:false,t2:false)")"
assert_eq "one target ok:true on one node: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_viewer_probe_unanimous "$fleet_vp_one_ok" /dev/null)")"

fleet_vp_one_active="$(fleet_rows "$(vp_row n1 false t1:false)" \
  "$(vp_row n2 true t1:false)" "$(vp_row n3 true t1:false)")"
assert_eq "fewer than two active nodes: never unanimous, even if all named nodes agree" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_viewer_probe_unanimous "$fleet_vp_one_active" /dev/null)")"

fleet_vp_nohost="$(fleet_rows "$(vp_row n1 false NOHOST)" \
  "$(vp_row n2 false t1:false)" "$(vp_row n3 false t1:false)")"
assert_eq "a node whose host-facts record has not replicated yet is no evidence, not a hit" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_viewer_probe_unanimous "$fleet_vp_nohost" /dev/null)")"

fleet_vp_empty="$(fleet_rows "$(vp_row n1 false EMPTY)" \
  "$(vp_row n2 false t1:false)" "$(vp_row n3 false t1:false)")"
assert_eq "an empty viewer_probe object is no evidence either, not vacuously all-failing" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_viewer_probe_unanimous "$fleet_vp_empty" /dev/null)")"

fleet_vp_healthy="$(fleet_rows "$(vp_row n1 false t1:true,t2:true)" \
  "$(vp_row n2 false t1:true,t2:true)" "$(vp_row n3 false t1:true,t2:true)")"
assert_eq "a healthy fleet does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_viewer_probe_unanimous "$fleet_vp_healthy" /dev/null)")"

assert_reduced_verdict_eq viewer-probe-unanimous "$fleet_vp_all_failing" /dev/null

# --- page-outlived-item ---------------------------------------------------------

: > "$GH_CALLS_FILE"
PAGER_EVAL_REPO="o/r"
PAGER_EVAL_ESCALATION_LABEL="enabler-escalation"

# Three open pages: one whose PR merged (outlived), one whose PR is still
# open (not outlived), one whose linked issue is closed (outlived) — split
# across the two labels the way real pages are, an Enabler escalation never
# carrying `pw::pager` and vice versa. Issue #3 is reachable only through the
# `pw::pager` listing, so a reader that asks GitHub for both labels at once
# (an intersection) sees nothing at all here.
STUB_GH_LIST_BY_LABEL=(
  [enabler-escalation]="$(jq -nc \
    --arg b1 'This page is about https://github.com/o/r/pull/10 among other things.' \
    --arg b2 'This page is about https://github.com/o/r/pull/11 among other things.' \
    '[{number:1,url:"https://github.com/o/r/issues/1",body:$b1},
      {number:2,url:"https://github.com/o/r/issues/2",body:$b2}]')"
  [pw::pager]="$(jq -nc \
    --arg b3 'This page is about https://github.com/o/r/issues/12 among other things.' \
    '[{number:3,url:"https://github.com/o/r/issues/3",body:$b3}]')"
)

# _pager_open_page_issues reads one `gh issue list`; per-item pr/issue view
# calls answer per the *referenced* URL, via the shared gh() stub's lookup
# maps above.
STUB_GH_PR_STATE_MAP="https://github.com/o/r/pull/10=MERGED;https://github.com/o/r/pull/11=OPEN"
STUB_GH_ISSUE_STATE_MAP="https://github.com/o/r/issues/12=CLOSED"

verdict="$(pager_eval_page_outlived_item "" "")"
assert_eq "two of three pages' own items already concluded: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence counts exactly two" "1" "$(grep -c '^2 page' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... one listing per label, never one comma-joined (which GitHub ANDs)" "0" \
  "$(grep '^issue list' "$GH_CALLS_FILE" | grep -c -- '--label [^ ]*,')"
assert_eq "  ... both labels were asked for" "2" \
  "$(grep '^issue list' "$GH_CALLS_FILE" | grep -c -- '--label')"
assert_reduced_verdict_eq page-outlived-item "" /dev/null

: > "$GH_CALLS_FILE"
outcome="$(pager_remedy_page_outlived_item page-outlived-item "irrelevant, re-derived live")"
assert_eq "the remedy closes exactly the two outlived pages" "closed 2 outlived page(s)" "$outcome"
assert_eq "  ... issue #1 (merged PR) was closed" "1" \
  "$(grep -c '^issue close 1 ' "$GH_CALLS_FILE")"
assert_eq "  ... issue #2 (still-open PR) was left alone" "0" \
  "$(grep -c '^issue close 2 ' "$GH_CALLS_FILE")"
assert_eq "  ... issue #3 (closed issue) was closed" "1" \
  "$(grep -c '^issue close 3 ' "$GH_CALLS_FILE")"

STUB_GH_LIST_BY_LABEL=([enabler-escalation]="[]" [pw::pager]="[]")
verdict="$(pager_eval_page_outlived_item "" "")"
assert_eq "no open pages at all: does not fire" "false" "$(jq -r '.firing' <<<"$verdict")"

# --- page-outlived-item: footer resolution (agent-ops#2482) ----------------
#
# Every Enabler escalation body carries a footer line naming its own item
# (prompts/enabler.md: "Item: `<item>` · repo `<repo>` · blocked since
# `<ts>`"). Page #4 below cites, in prose, a pull request that has since
# merged — the exact shape of agent-ops#2452, which was wrongly retired this
# way 28 minutes after being filed while its own item (#2441) was still
# open. Page #6 carries no footer at all and exercises the fallback scan's
# own priority: an issues URL must not be outranked by a `/pull/` URL the
# body happens to cite first.
: > "$GH_CALLS_FILE"
# shellcheck disable=SC2016  # literal backticks in the footer's own markdown, not command substitution.
footer() { printf 'Item: `%s` · repo `%s` · blocked since `2026-01-01T00:00:00Z`\nRaised by the Enabler · cycle `c0` · node `n0`' "$1" "$2"; }
STUB_GH_LIST_BY_LABEL=(
  [enabler-escalation]="$(jq -nc \
    --arg b4 "This escalation cites https://github.com/o/r/pull/30 as context; that pull request has since merged.

---
$(footer 31 o/r)" \
    --arg b5 "This escalation's own item has genuinely concluded.

---
$(footer 32 o/r)" \
    '[{number:4,url:"https://github.com/o/r/issues/4",body:$b4},
      {number:5,url:"https://github.com/o/r/issues/5",body:$b5}]')"
  [pw::pager]="$(jq -nc \
    --arg b6 'This page cites a merged pull request https://github.com/o/r/pull/33 ahead of its own still-open issue https://github.com/o/r/issues/34 in document order, and carries no footer at all.' \
    '[{number:6,url:"https://github.com/o/r/issues/6",body:$b6}]')"
)
STUB_GH_API_MAP=(["repos/o/r/issues/31"]="issue" ["repos/o/r/issues/32"]="issue")
STUB_GH_PR_STATE_MAP="https://github.com/o/r/pull/30=MERGED;https://github.com/o/r/pull/33=MERGED"
STUB_GH_ISSUE_STATE_MAP="https://github.com/o/r/issues/31=OPEN;https://github.com/o/r/issues/32=CLOSED;https://github.com/o/r/issues/34=OPEN"

verdict="$(pager_eval_page_outlived_item "" "")"
evidence="$(jq -r '.evidence' <<<"$verdict")"
assert_eq "exactly one of the three pages has genuinely concluded: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence counts exactly one" "1" "$(grep -c '^1 page' <<<"$evidence")"
assert_eq "  ... page #4 (footer names a still-open issue; body only cites a merged PR) is not retired" "0" \
  "$(grep -c '#4' <<<"$evidence")"
assert_eq "  ... page #5 (footer names a genuinely closed issue) is retired" "1" \
  "$(grep -c '#5' <<<"$evidence")"
assert_eq "  ... page #6 (no footer; a merged PR URL cited first does not outrank the issue URL) is not retired" "0" \
  "$(grep -c '#6' <<<"$evidence")"

: > "$GH_CALLS_FILE"
outcome="$(pager_remedy_page_outlived_item page-outlived-item "irrelevant, re-derived live")"
assert_eq "the remedy closes exactly the one genuinely outlived page" "closed 1 outlived page(s)" "$outcome"
assert_eq "  ... issue #4 was left alone (footer protects it from the merged PR cited in its own body)" "0" \
  "$(grep -c '^issue close 4 ' "$GH_CALLS_FILE")"
assert_eq "  ... issue #5 was closed" "1" \
  "$(grep -c '^issue close 5 ' "$GH_CALLS_FILE")"
assert_eq "  ... issue #6 was left alone (no footer; the issue URL outranks the merged pull URL cited first)" "0" \
  "$(grep -c '^issue close 6 ' "$GH_CALLS_FILE")"

# --- page-outlived-item: orphaned/renamed invariant key (agent-ops#2575) ---
#
# #2372's own real shape: a page filed under `fit-ladder-pinned`
# (pager_file's own `ref: pager:<key>` footer, lib/pager.sh) after that
# invariant key was renamed to `coordinator-fit-ladder-pinned` and
# re-registered under the new name. `pager_register_builtin_invariants`
# above has already registered every real built-in key — `fit-ladder-pinned`
# absent among them — so this needs no fixture registry of its own. Page #8
# carries the still-registered key with no concluded item (left alone); #9
# carries the same still-registered key but its own item has concluded,
# proving the orphaned-key check does not crowd out the pre-existing
# item-concluded one for a page whose key is still live.
: > "$GH_CALLS_FILE"
STUB_GH_LIST_BY_LABEL=(
  [enabler-escalation]="[]"
  [pw::pager]="$(jq -nc \
    --arg b7 'Pager: fit-ladder-pinned fired.

---
Filed automatically by lib/pager.sh (issue #1278).
ref: pager:fit-ladder-pinned' \
    --arg b8 'Pager: coordinator-fit-ladder-pinned fired.

---
Filed automatically by lib/pager.sh (issue #1278).
ref: pager:coordinator-fit-ladder-pinned' \
    --arg b9 'This page is about https://github.com/o/r/issues/40 among other things.

---
Filed automatically by lib/pager.sh (issue #1278).
ref: pager:coordinator-fit-ladder-pinned' \
    '[{number:7,url:"https://github.com/o/r/issues/7",body:$b7},
      {number:8,url:"https://github.com/o/r/issues/8",body:$b8},
      {number:9,url:"https://github.com/o/r/issues/9",body:$b9}]')"
)
STUB_GH_ISSUE_STATE_MAP="https://github.com/o/r/issues/40=CLOSED"

verdict="$(pager_eval_page_outlived_item "" "")"
evidence="$(jq -r '.evidence' <<<"$verdict")"
assert_eq "a retired-key page, a live-key page with no concluded item, and a live-key page with a concluded item: fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... names the one orphaned-key page" "1" "$(grep -c 'key no longer registered' <<<"$evidence")"
assert_eq "  ... and the one item-concluded page" "1" "$(grep -c 'item already concluded' <<<"$evidence")"
assert_eq "  ... page #7 (key fit-ladder-pinned, retired) is named" "1" "$(grep -c '#7' <<<"$evidence")"
assert_eq "  ... page #8 (key coordinator-fit-ladder-pinned, still registered, no concluded item) is not named" "0" \
  "$(grep -c '#8' <<<"$evidence")"
assert_eq "  ... page #9 (same still-registered key, its own item closed) is named" "1" "$(grep -c '#9' <<<"$evidence")"
assert_reduced_verdict_eq page-outlived-item "" /dev/null

: > "$GH_CALLS_FILE"
outcome="$(pager_remedy_page_outlived_item page-outlived-item "irrelevant, re-derived live")"
assert_eq "the remedy closes the orphaned-key page and the concluded-item page, leaving the live key's open page alone" \
  "closed 2 outlived page(s)" "$outcome"
assert_eq "  ... issue #7 (retired key) was closed" "1" "$(grep -c '^issue close 7 ' "$GH_CALLS_FILE")"
assert_eq "  ... issue #8 (live key, own item still open) was left alone" "0" "$(grep -c '^issue close 8 ' "$GH_CALLS_FILE")"
assert_eq "  ... issue #9 (live key, own item concluded) was closed" "1" "$(grep -c '^issue close 9 ' "$GH_CALLS_FILE")"

# --- page-outlived-item: a directly-driven key is exempt (agent-ops#2918) --
#
# `pager-eval-frozen` is never in PAGER_KEYS — it is driven directly from
# inside pager_evaluate's own peer-view-stale branch
# (_pager_evaluate_frozen_guard, lib/pager.sh), never through
# pager_register — so without pager_direct_keys' own exemption its page
# would read exactly like #7's genuinely orphaned one above and be retired
# within one evaluation pass of ever being filed (the defect found in
# review on PR #2924). Page #10 carries no item footer at all — the real
# shape pager_file leaves an owner-only page in, since the evidence it
# files is prose about a frozen timestamp, not a PR or issue link — so a
# regression here would show up as an orphaned-key retirement, never an
# item-concluded one.
: > "$GH_CALLS_FILE"
STUB_GH_LIST_BY_LABEL=(
  [enabler-escalation]="[]"
  [pw::pager]="$(jq -nc \
    --arg b10 'Pager: pager-eval-frozen fired.

---
Filed automatically by lib/pager.sh (issue #1278).
ref: pager:pager-eval-frozen' \
    '[{number:10,url:"https://github.com/o/r/issues/10",body:$b10}]')"
)

verdict="$(pager_eval_page_outlived_item "" "")"
assert_eq "a directly-driven key's own open page: does not fire" "false" "$(jq -r '.firing' <<<"$verdict")"

outcome="$(pager_remedy_page_outlived_item page-outlived-item "irrelevant, re-derived live")"
assert_eq "the remedy leaves the directly-driven key's page alone" "closed 0 outlived page(s)" "$outcome"
assert_eq "  ... issue #10 was not closed" "0" "$(grep -c '^issue close 10 ' "$GH_CALLS_FILE")"

# --- firing-missed (agent-ops#1282) ---------------------------------------------

cycle_ev() {  # cycle_ev TS NODE CYCLE EVENT [EXTRA_JSON]
  jq -nc --arg ts "$1" --arg n "$2" --arg c "$3" --arg e "$4" --argjson extra "${5:-{\}}" \
    '{ts: $ts, node: $n, cycle: $c, event: $e} + $extra'
}
write_log() { local path="$1"; shift; printf '%s\n' "$@" > "$path"; }
# rel SECONDS_OFFSET -> an ISO-8601 timestamp that many seconds from *now*
# (negative = in the past). The EVAL_FN reads the real clock (`date -u
# +%s`), so every fixture below is anchored to whenever this file actually
# runs, not to a fixed calendar date.
rel() { date -u -d "@$(( $(date -u +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }

# fm_row NAME STALE ROLE -> node_row with the three fields this invariant
# reads and nothing else, so the fixtures below stay legible.
fm_row() { node_row "$1" "$2" "$3" "" "" ""; }
# n1: last cycle completed 3 minutes ago — well within the interval, never
# fires. n2: last cycle-start 4 hours ago, cleanly completed (no lock held)
# — fires, with a two-entry duration histogram. n3: last cycle-start equally
# ancient, but its heartbeat itself is stale — excluded regardless. n4:
# cycling, its only event an unmatched cycle-start 90 minutes ago — past 2x
# the interval but well within the four-hour lock-staleness bound, so still
# never fires. n5: cycle-start 40 minutes ago,
# still unmatched (a cycle genuinely still running, past 2x the 15-minute
# interval), with two later cycle-skipped events (own, distinct cycle ids,
# same as a real skipped attempt logs — agent-cycle.sh:1472) at -25m and
# -10m proving the scheduler kept ticking and correctly deferred to the
# still-running cycle — never fires, since a recent skip is itself evidence
# the scheduler is alive (agent-ops#1312's own review of #1282: a trailing
# skip must not invert "holds no lock" into "missed").
#
# n6 to n10 share one history — a cleanly completed cycle five days old,
# and nothing since, which is the agent-ops#1686 shape (requirement 2.4
# means a standby tick writes nothing newer) — and differ only in the role
# their row publishes, because that is the whole of what decides them:
#
#   n6  standby     exempt.
#   n7  "STANDBY "  exempt too: the role is compared normalised, lib/role.sh's
#                   own rule.
#   n8  "Active"    judged, and named. requirement 2.4 runs cycles on this
#                   node — it compares case-insensitively — so a raw
#                   capitalised value must not read as a standby here. Live
#                   until scripts/state-sync.sh began publishing the role
#                   normalised, and still live for a node running an older
#                   image.
#   n9  unknown     judged, and named: `unknown` is what a peer's row carries
#                   when its heartbeat has no role at all, and what a
#                   publisher with no role in its environment writes about
#                   itself. Neither is a node saying it is standing by, and
#                   an exemption wants positive evidence.
#   n10 (no field)  judged, and named, for the same reason.
#
# n11 to n13 are agent-ops#1412's own regression fixtures.
#
#   n11  a single unmatched cycle-start, six hours old — past the four-hour
#        lock-staleness bound, so nothing trusts it as still held: named,
#        the exact shape (a container-recreation orphan with nothing
#        since) the owner's 2026-10-15 follow-up found on three fleet
#        nodes.
#   n12  the ockham-2 2026-09-11 sequence itself: a long cycle's own
#        cycle-start 32 minutes old and still unmatched, plus a later
#        chained cycle (distinct `.cycle` id) whose own cycle-start,
#        cycle-skipped (naming the long cycle's pid as the lock holder)
#        and cycle-end become the node's three newest *events* a second or
#        so after the long cycle started. Never named: the long cycle's
#        own unmatched start — not merely the newest event — is what
#        proves the lock is still held.
#   n13  one real, cleanly completed cycle four days old, and a
#        lock-contention skip tick (cycle-start/cycle-skipped/cycle-end
#        under one `.cycle` id, a second apart) — a lock-contention skip
#        tick is never lock evidence, whatever its own age; its near-zero
#        duration is still excluded from the histogram. The node fires.
#   n14  one real, cleanly completed 20-minute cycle that outran a
#        schedule slot and so logged its own requirement 11a overrun-slot
#        `cycle-skipped` (`reason: "overlap"`, no lock-holding `detail`)
#        under its *own* `cycle` id, before its own cycle-end — the shape
#        agent-cycle.sh:1531 writes. The node fires (nothing since), and
#        its histogram still carries that cycle's 20 minutes: only a
#        lock-contention skip's `detail` excludes a group, because
#        excluding every group carrying any `cycle-skipped` would drop
#        precisely the long cycles this histogram exists to show.
#   n15  agent-ops#2441's own trace: a long cycle that outran a slot, its
#        chained continuation's lock-contention skip naming it as the lock
#        holder, then the long cycle's own clean cycle-end, then silence.
#        Both cycles are matched (no unmatched cycle-start survives), so
#        nothing trusts the skip as lock evidence and the node fires once
#        the silence passes 2x the interval — even though the skip itself
#        is well within the four-hour bound. The pre-#2441 code read the
#        skip as lock evidence and stayed silent instead.
fm_log="$WORKDIR/firing-missed.jsonl"
fm_events=(
  "$(cycle_ev "$(rel -300)" n1 c1 cycle-start)"
  "$(cycle_ev "$(rel -180)" n1 c1 cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -14400)" n2 c1 cycle-start)"
  "$(cycle_ev "$(rel -14300)" n2 c1 cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -7200)" n2 c2 cycle-start)"
  "$(cycle_ev "$(rel -7100)" n2 c2 cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -14400)" n3 c1 cycle-start)"
  "$(cycle_ev "$(rel -14300)" n3 c1 cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -5400)" n4 c1 cycle-start)"
  "$(cycle_ev "$(rel -2400)" n5 c1 cycle-start)"
  "$(cycle_ev "$(rel -1500)" n5 c2 cycle-skipped)"
  "$(cycle_ev "$(rel -600)" n5 c3 cycle-skipped)"
  "$(cycle_ev "$(rel -21600)" n11 c1 cycle-start)"
  "$(cycle_ev "$(rel -1928)" n12 cLong cycle-start)"
  "$(cycle_ev "$(rel -1911)" n12 cShort cycle-start)"
  "$(cycle_ev "$(rel -1901)" n12 cShort cycle-skipped '{"detail":"lock held by pid 2651, age 1917s"}')"
  "$(cycle_ev "$(rel -1900)" n12 cShort cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -345600)" n13 real1 cycle-start)"
  "$(cycle_ev "$(rel -345540)" n13 real1 cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -19800)" n13 skip1 cycle-start)"
  "$(cycle_ev "$(rel -19790)" n13 skip1 cycle-skipped '{"detail":"lock held by pid 1, age 10s"}')"
  "$(cycle_ev "$(rel -19789)" n13 skip1 cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -4000)" n14 cOverran cycle-start)"
  "$(cycle_ev "$(rel -3000)" n14 cOverran cycle-skipped \
      '{"reason":"overlap","slot_ts":"2026-10-15T09:15:00Z","held_by":"cOverran","elapsed_s":900}')"
  "$(cycle_ev "$(rel -2800)" n14 cOverran cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -7200)" n15 cLong cycle-start)"
  "$(cycle_ev "$(rel -7100)" n15 cShort cycle-start)"
  "$(cycle_ev "$(rel -7090)" n15 cShort cycle-skipped '{"detail":"lock held by pid 4242, age 110s"}')"
  "$(cycle_ev "$(rel -7085)" n15 cShort cycle-end '{"exit_code":0}')"
  "$(cycle_ev "$(rel -6000)" n15 cLong cycle-end '{"exit_code":0}')"
)
for demoted in n6 n7 n8 n9 n10; do
  fm_events+=(
    "$(cycle_ev "$(rel -432000)" "$demoted" c1 cycle-start)"
    "$(cycle_ev "$(rel -431900)" "$demoted" c1 cycle-end '{"exit_code":0}')"
  )
done
write_log "$fm_log" "${fm_events[@]}"
fm_nodes="$(fleet_rows "$(fm_row n1 false active)" "$(fm_row n2 false active)" \
  "$(fm_row n3 true active)" "$(fm_row n4 false active)" "$(fm_row n5 false active)" \
  "$(fm_row n6 false standby)" "$(fm_row n7 false "STANDBY ")" \
  "$(fm_row n8 false Active)" "$(fm_row n9 false unknown)" "$(fm_row n10 false "")" \
  "$(fm_row n11 false active)" "$(fm_row n12 false active)" "$(fm_row n13 false active)" \
  "$(fm_row n14 false active)" "$(fm_row n15 false active)")"

PAGER_EVAL_CYCLE_INTERVAL_MINUTES=15
verdict="$(pager_eval_firing_missed "$fm_nodes" "$fm_log")"
named() { jq -r --arg n "$1" '.nodes | index($n) != null' <<<"$verdict" | grep -c true; }
assert_eq "a cycling node past 2x the interval, no lock held: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... n1 (recently cycled) is not named" "0" "$(named n1)"
assert_eq "  ... n2 (stale cycle-start, no lock held) is named" "1" "$(named n2)"
assert_eq "  ... n3 (stale heartbeat) is excluded even though equally ancient" "0" "$(named n3)"
assert_eq "  ... n4 (unmatched cycle-start, within the lock-staleness bound) is never named" "0" "$(named n4)"
assert_eq "  ... n5 (long cycle, but a recent trailing skip proves the scheduler is alive) is never named" "0" \
  "$(named n5)"
assert_eq "  ... n6 (role standby, fresh heartbeat, cycle-start five days old) is never named" "0" "$(named n6)"
assert_eq "  ... n7 (the same role capitalised and padded) is never named either" "0" "$(named n7)"
assert_eq "  ... n8 (role \"Active\", which requirement 2.4 cycles on) is named" "1" "$(named n8)"
assert_eq "  ... n9 (role \"unknown\": no evidence of a standby) is named" "1" "$(named n9)"
assert_eq "  ... n10 (no role field at all) is named for the same reason" "1" "$(named n10)"
assert_eq "  ... evidence carries n2's own cycle-duration histogram" "1" \
  "$(grep -c 'cycle durations' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... n11 (a single unmatched cycle-start, past the lock-staleness bound) is named" "1" \
  "$(named n11)"
assert_eq "  ... n12 (agent-ops#1412's own chained-overlap sequence) is never named" "0" "$(named n12)"
assert_eq "  ... n13 (a lock-contention skip tick is never lock evidence) is named" "1" "$(named n13)"
n13_segment="$(grep -oE 'n13 \([^)]*\)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... n13's near-zero skip duration is still excluded from the histogram" \
  "n13 (329m since last cycle-start/cycle-skipped; recent cycle durations in minutes: 1)" "$n13_segment"
assert_eq "  ... n14 (a completed cycle that outran a slot, nothing since) is named" "1" "$(named n14)"
n14_segment="$(grep -oE 'n14 \([^)]*\)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... n14's own overrun-slot cycle-skipped does not drop its cycle from the histogram" \
  "n14 (50m since last cycle-start/cycle-skipped; recent cycle durations in minutes: 20)" "$n14_segment"
assert_eq "  ... n15 (long cycle ended cleanly after a chained lock-contention skip) is named" "1" \
  "$(named n15)"
n15_segment="$(grep -oE 'n15 \([^)]*\)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... n15's evidence carries the long cycle's duration, not the skip tick's" \
  "n15 (118m since last cycle-start/cycle-skipped; recent cycle durations in minutes: 20)" "$n15_segment"
assert_reduced_verdict_eq firing-missed "$fm_nodes" "$fm_log"

# The #1686/#1768 fleet as the evaluating node saw it: one standby whose
# newest cycle event is days old beside actives that cycled minutes ago.
# Nothing fires — the exemption is not merely "some other node was named
# instead", it is the whole verdict.
fm_nodes_standby_only="$(fleet_rows "$(fm_row n1 false active)" "$(fm_row n5 false active)" \
  "$(fm_row n6 false standby)")"
assert_eq "a standby alone past the threshold, actives cycling: the verdict is not firing" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_firing_missed "$fm_nodes_standby_only" "$fm_log")")"
# The same node with the same history, republished as active — a promotion
# whose first tick has not come round — does fire: the exemption is by role,
# not by name or history, and this node is one the fleet now expects to be
# cycling. What keeps a promotion from being *paged* for it is the filing
# window registered below, not this verdict.
fm_nodes_promoted="$(fleet_rows "$(fm_row n1 false active)" "$(fm_row n5 false active)" \
  "$(fm_row n6 false active)")"
verdict="$(pager_eval_firing_missed "$fm_nodes_promoted" "$fm_log")"
assert_eq "the same node republished as active: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... naming it" "n6" "$(jq -r '.nodes | join(",")' <<<"$verdict")"

# The filing window that makes the promotion above harmless: one whole
# scheduling interval, so the promoted node's first cycle-start clears the
# candidate, plus fifteen minutes for a peer's state-sync fetch to carry
# that cycle-start to whichever node evaluates the next window.
pager_register_builtin_invariants 180 15 >/dev/null 2>&1
assert_eq "firing-missed files only after one interval plus a replication margin" "30" \
  "${PAGER_MIN_FIRING_MINUTES_OVERRIDE[firing-missed]}"
pager_register_builtin_invariants 180 60 >/dev/null 2>&1
assert_eq "  ... measured from the configured interval, not a constant" "75" \
  "${PAGER_MIN_FIRING_MINUTES_OVERRIDE[firing-missed]}"
pager_register_builtin_invariants 180 >/dev/null 2>&1
assert_eq "  ... and with no interval to read, the framework's own hysteresis decides" "" \
  "${PAGER_MIN_FIRING_MINUTES_OVERRIDE[firing-missed]}"
assert_eq "  ... node-stale's own override is untouched by any of it" "180" \
  "${PAGER_MIN_FIRING_MINUTES_OVERRIDE[node-stale]}"
assert_contains "node-stale's remedy names deleting the branch of a node that has left for good" \
  "delete its \`nodes/<node>\` branch" "${PAGER_REMEDY_ARG[node-stale]}"

PAGER_EVAL_CYCLE_INTERVAL_MINUTES=""
assert_eq "no configured interval: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_firing_missed "$fm_nodes" "$fm_log")")"
PAGER_EVAL_CYCLE_INTERVAL_MINUTES=15

# --- node-stale (agent-ops#1282) -------------------------------------------------

ns_row() { jq -nc --arg n "$1" --argjson age "$2" '{node: $n, heartbeat_age_s: $age}'; }
ns_nodes="$(printf '%s\n%s\n' "$(ns_row n1 100)" "$(ns_row n2 10000)" | jq -sc '.')"
PAGER_EVAL_NODE_STALE_AFTER_MINUTES=30
verdict="$(pager_eval_node_stale "$ns_nodes" /dev/null)"
assert_eq "only the node past 2x node_stale_after_minutes fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... names exactly that node" "n2" "$(jq -r '.nodes | join(",")' <<<"$verdict")"
assert_reduced_verdict_eq node-stale "$ns_nodes" /dev/null

ns_nodes_fresh="$(printf '%s\n' "$(ns_row n1 100)" | jq -sc '.')"
assert_eq "every node under threshold: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_node_stale "$ns_nodes_fresh" /dev/null)")"

PAGER_EVAL_NODE_STALE_AFTER_MINUTES=""
assert_eq "no configured threshold: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_node_stale "$ns_nodes" /dev/null)")"
PAGER_EVAL_NODE_STALE_AFTER_MINUTES=30

# --- updater-stuck (agent-ops#1282) ----------------------------------------------

us_row() {  # us_row NAME STALE STATUS SECONDS
  jq -nc --arg n "$1" --argjson stale "$2" --arg st "$3" --argjson sec "$4" \
    '{node: $n, stale: $stale, updater: {status: $st, seconds: $sec}}'
}
us_nodes="$(printf '%s\n%s\n%s\n' "$(us_row n1 false stuck 100)" "$(us_row n2 false stuck 10000)" \
  "$(us_row n3 true stuck 10000)" | jq -sc '.')"
PAGER_EVAL_UPDATER_STUCK_AFTER_MINUTES=20
verdict="$(pager_eval_updater_stuck "$us_nodes" /dev/null)"
assert_eq "only the active node stuck past 2x updater_stuck_after_minutes fires" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... names exactly that node" "n2" "$(jq -r '.nodes | join(",")' <<<"$verdict")"
assert_eq "  ... a stale node's stuck streak is not trusted" "0" \
  "$(jq -r '.nodes | index("n3") != null' <<<"$verdict" | grep -c true)"
assert_reduced_verdict_eq updater-stuck "$us_nodes" /dev/null

PAGER_EVAL_UPDATER_STUCK_AFTER_MINUTES=""
assert_eq "no configured threshold: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_updater_stuck "$us_nodes" /dev/null)")"
PAGER_EVAL_UPDATER_STUCK_AFTER_MINUTES=20

# --- review-pipeline-failing (agent-ops#1282, agent-ops#3035) ---------------------
# Every fixture run below carries the shape review-cycle.sh actually writes
# for the `project-reviewer` stage: its `cleanup()` EXIT trap logs
# `review-end` on *every* run whatever happened, and both ordinary
# `review-attempt-failed` sites `return 0`, so a failed run's own
# `review-end` still reports `exit_code: 0`. A reader that reduced over raw
# events and reset on that would reset on the very run that just failed;
# these fixtures are what prove it does not. Each `review-stage-end`/
# `review-attempt-failed` pair also carries the fine-grained `cycle` id
# ("<review id>:<repo>" in production) the invariant now joins on instead of
# the bare `review` id, so one repository's own failure can never be read as
# another's.

review_ev() {  # review_ev TS NODE REVIEW EVENT [EXTRA_JSON]
  jq -nc --arg ts "$1" --arg n "$2" --arg r "$3" --arg e "$4" --argjson extra "${5:-{\}}" \
    '{ts: $ts, node: $n, review: $r, event: $e} + $extra'
}
rv_log="$WORKDIR/review-log.jsonl"
write_log "$rv_log" \
  "$(review_ev 2026-09-09T09:00:00Z n1 r1 review-stage-end '{"stage":"project-reviewer","cycle":"r1","exit_code":1}')" \
  "$(review_ev 2026-09-09T09:01:00Z n1 r1 review-attempt-failed '{"stage":"project-reviewer","cycle":"r1","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:02:00Z n1 r1 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T09:10:00Z n1 r2 review-stage-end '{"stage":"project-reviewer","cycle":"r2","exit_code":1}')" \
  "$(review_ev 2026-09-09T09:11:00Z n1 r2 review-attempt-failed '{"stage":"project-reviewer","cycle":"r2","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:12:00Z n1 r2 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T09:20:00Z n1 r3 review-stage-end '{"stage":"project-reviewer","cycle":"r3","exit_code":124}')" \
  "$(review_ev 2026-09-09T09:21:00Z n1 r3 review-attempt-failed '{"stage":"project-reviewer","cycle":"r3","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:22:00Z n1 r3 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T08:00:00Z n2 s1 review-stage-end '{"stage":"project-reviewer","cycle":"s1","exit_code":1}')" \
  "$(review_ev 2026-09-09T08:01:00Z n2 s1 review-attempt-failed '{"stage":"project-reviewer","cycle":"s1","stage_failure":true}')" \
  "$(review_ev 2026-09-09T08:02:00Z n2 s1 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T08:30:00Z n2 s2 review-stage-end '{"stage":"project-reviewer","cycle":"s2","exit_code":0}')" \
  "$(review_ev 2026-09-09T08:32:00Z n2 s2 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T09:00:00Z n2 s3 review-stage-end '{"stage":"project-reviewer","cycle":"s3","exit_code":1}')" \
  "$(review_ev 2026-09-09T09:01:00Z n2 s3 review-attempt-failed '{"stage":"project-reviewer","cycle":"s3","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:02:00Z n2 s3 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T09:30:00Z n2 s4 review-stage-end '{"stage":"project-reviewer","cycle":"s4","exit_code":1}')" \
  "$(review_ev 2026-09-09T09:31:00Z n2 s4 review-attempt-failed '{"stage":"project-reviewer","cycle":"s4","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:32:00Z n2 s4 review-end '{"exit_code":0}')"
PAGER_EVAL_REVIEW_UNION_LOG_FILE="$rv_log"
verdict="$(pager_eval_review_pipeline_failing "" "")"
assert_eq "three failed runs, each ending review-end exit_code 0, still fire" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... names exactly the node with the streak" "n1" "$(jq -r '.nodes | join(",")' <<<"$verdict")"
assert_eq "  ... the evidence counts attempts, not the events within them" "1" \
  "$(grep -c 'n1 (3 attempts)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... a run that completed a review resets: n2's own 2-run tail does not fire" "0" \
  "$(jq -r '.nodes | index("n2") != null' <<<"$verdict" | grep -c true)"
assert_eq "  ... names agent-ops#996's own project-reviewer verdict, the per-node reading this is the alarm for" "1" \
  "$(grep -c '#996' <<<"$(jq -r '.evidence' <<<"$verdict")")"
# Its declaration is empty: it reads the review union through
# PAGER_EVAL_REVIEW_UNION_LOG_FILE (set just above) and ignores the
# implementation union it is handed, so an empty file must change nothing.
assert_reduced_verdict_eq review-pipeline-failing "" /dev/null

# A run that stood down, was skipped, or had no repository due writes neither
# a `review-attempt-failed` nor a `review-stage-end`: it says nothing about
# whether the pipeline works, so it must neither raise the streak nor silence
# it — the very indistinguishability agent-ops#996 names, refused rather than
# guessed at here (R19's own heartbeat verdict is what answers it positively).
rv_log_idle="$WORKDIR/review-log-idle.jsonl"
write_log "$rv_log_idle" \
  "$(review_ev 2026-09-09T09:00:00Z n1 r1 review-stage-end '{"stage":"project-reviewer","cycle":"r1","exit_code":1}')" \
  "$(review_ev 2026-09-09T09:01:00Z n1 r1 review-attempt-failed '{"stage":"project-reviewer","cycle":"r1","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:02:00Z n1 r1 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T09:10:00Z n1 r2 review-stand-down '{"cause":"peer-pipeline-busy"}')" \
  "$(review_ev 2026-09-09T09:12:00Z n1 r2 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T09:20:00Z n1 r3 review-stage-end '{"stage":"project-reviewer","cycle":"r3","exit_code":1}')" \
  "$(review_ev 2026-09-09T09:21:00Z n1 r3 review-attempt-failed '{"stage":"project-reviewer","cycle":"r3","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:22:00Z n1 r3 review-end '{"exit_code":0}')" \
  "$(review_ev 2026-09-09T09:30:00Z n1 r4 review-stage-end '{"stage":"project-reviewer","cycle":"r4","exit_code":1}')" \
  "$(review_ev 2026-09-09T09:31:00Z n1 r4 review-attempt-failed '{"stage":"project-reviewer","cycle":"r4","stage_failure":true}')" \
  "$(review_ev 2026-09-09T09:32:00Z n1 r4 review-end '{"exit_code":0}')"
PAGER_EVAL_REVIEW_UNION_LOG_FILE="$rv_log_idle"
assert_eq "a stood-down run between failures neither resets nor counts" "true" \
  "$(jq -r '.firing' <<<"$(pager_eval_review_pipeline_failing "" "")")"

# agent-ops#3035/#3090: reproducing cycle 20261203T034101Z-poetic-1-3625328's
# own two `project-reviewer` attempts — Poetic-Poems/poetic-fiddle's own
# `review-stage-end` (`exit_code: 0`) at 04:20:30Z and Pullwright/agent-ops's
# rate-limit kill at 04:42:44Z — on top of the pre-existing streak of 2 the
# real #3031 page's own history carried into that run. Both attempts share one
# `review` id, so grouping by that id (the defect this invariant carried
# before #3035) read the whole run as failed, extended the streak to 3 and
# fired — which is what kept #3031 open eight days after the pipeline had
# recovered. Joined on the fine-grained `cycle` instead, poetic-fiddle's own
# success resets the streak to 0 and the agent-ops attempt leaves it at 1,
# below the threshold: the page clears with no usage-limit exclusion needed
# (agent-ops#3095).
rv_log_mixed="$WORKDIR/review-log-mixed.jsonl"
write_log "$rv_log_mixed" \
  "$(review_ev 2026-12-03T04:00:00Z poetic-1 p1 review-stage-end '{"stage":"project-reviewer","cycle":"p1","exit_code":1}')" \
  "$(review_ev 2026-12-03T04:00:05Z poetic-1 p1 review-attempt-failed '{"stage":"project-reviewer","cycle":"p1","stage_failure":true}')" \
  "$(review_ev 2026-12-03T04:10:00Z poetic-1 p2 review-stage-end '{"stage":"project-reviewer","cycle":"p2","exit_code":1}')" \
  "$(review_ev 2026-12-03T04:10:05Z poetic-1 p2 review-attempt-failed '{"stage":"project-reviewer","cycle":"p2","stage_failure":true}')" \
  "$(review_ev 2026-12-03T04:20:30Z poetic-1 20261203T034101Z-poetic-1-3625328 review-stage-end \
      '{"stage":"project-reviewer","cycle":"20261203T034101Z-poetic-1-3625328:poetic-fiddle","exit_code":0}')" \
  "$(review_ev 2026-12-03T04:42:44Z poetic-1 20261203T034101Z-poetic-1-3625328 review-stage-end \
      '{"stage":"project-reviewer","cycle":"20261203T034101Z-poetic-1-3625328:agent-ops","exit_code":1,"kill_reason":"rate-limit"}')" \
  "$(review_ev 2026-12-03T04:42:45Z poetic-1 20261203T034101Z-poetic-1-3625328 review-attempt-failed \
      '{"stage":"project-reviewer","cycle":"20261203T034101Z-poetic-1-3625328:agent-ops","stage_failure":true}')"
PAGER_EVAL_REVIEW_UNION_LOG_FILE="$rv_log_mixed"
assert_eq "a repo's own success resets the streak even when another repo in the same run failed" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_review_pipeline_failing "" "")")"

# A usage-limit kill counts toward the streak like any other failed attempt,
# exactly as lib/stage-health.sh's `stage_health_verdicts` counts it for the
# per-node verdict (agent-ops#996) this invariant is the fleet-vantage reader
# of — the two readers agree because neither excludes it. Whether such a kill
# should count at all is agent-ops#3095; this fixture pins today's answer so
# that question is settled deliberately rather than drifted into.
rv_log_rate_limited="$WORKDIR/review-log-rate-limited.jsonl"
write_log "$rv_log_rate_limited" \
  "$(review_ev 2026-12-03T04:00:00Z n3 g1 review-stage-end '{"stage":"project-reviewer","cycle":"g1:a","exit_code":1,"kill_reason":"rate-limit"}')" \
  "$(review_ev 2026-12-03T04:00:05Z n3 g1 review-attempt-failed '{"stage":"project-reviewer","cycle":"g1:a","stage_failure":true}')" \
  "$(review_ev 2026-12-03T04:10:00Z n3 g2 review-stage-end '{"stage":"project-reviewer","cycle":"g2:a","exit_code":1,"kill_reason":"rate-limit"}')" \
  "$(review_ev 2026-12-03T04:10:05Z n3 g2 review-attempt-failed '{"stage":"project-reviewer","cycle":"g2:a","stage_failure":true}')" \
  "$(review_ev 2026-12-03T04:30:00Z n3 g3 review-stage-end '{"stage":"project-reviewer","cycle":"g3:a","exit_code":1,"kill_reason":"rate-limit"}')" \
  "$(review_ev 2026-12-03T04:30:05Z n3 g3 review-attempt-failed '{"stage":"project-reviewer","cycle":"g3:a","stage_failure":true}')"
PAGER_EVAL_REVIEW_UNION_LOG_FILE="$rv_log_rate_limited"
assert_eq "three rate-limit kills in a row still fire, the same reading stage_health_verdicts gives" "true" \
  "$(jq -r '.firing' <<<"$(pager_eval_review_pipeline_failing "" "")")"

PAGER_EVAL_REVIEW_UNION_LOG_FILE=""
assert_eq "no review union log configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_review_pipeline_failing "" "")")"
PAGER_EVAL_REVIEW_UNION_LOG_FILE="$rv_log"

# --- dashboard-unreadable (agent-ops#1282) ---------------------------------------

df_row() {  # df_row NAME SECONDS_OR_EMPTY PARSED_OR_EMPTY
  jq -nc --arg n "$1" --arg sec "$2" --arg p "$3" \
    '{node: $n,
      dashboard_fetch: (if $sec == "" and $p == "" then null
                         else {seconds: ($sec | if . == "" then null else tonumber end),
                               parsed: ($p | if . == "" then true elif . == "true" then true else false end)}
                         end)}'
}
df_nodes="$(printf '%s\n%s\n%s\n' "$(df_row n1 "" "")" "$(df_row n2 45 "")" "$(df_row n3 5 false)" | jq -sc '.')"
PAGER_EVAL_DASHBOARD_FETCH_SECONDS=30
verdict="$(pager_eval_dashboard_unreadable "$df_nodes" /dev/null)"
assert_eq "a slow fetch and a failed parse both fire" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... names both, never the node with no probe result at all" "n2,n3" \
  "$(jq -r '.nodes | sort | join(",")' <<<"$verdict")"
assert_reduced_verdict_eq dashboard-unreadable "$df_nodes" /dev/null

df_nodes_ok="$(printf '%s\n' "$(df_row n1 5 true)" | jq -sc '.')"
assert_eq "a fast, parsed fetch does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_dashboard_unreadable "$df_nodes_ok" /dev/null)")"

PAGER_EVAL_DASHBOARD_FETCH_SECONDS=""
assert_eq "no configured threshold: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_dashboard_unreadable "$df_nodes" /dev/null)")"
PAGER_EVAL_DASHBOARD_FETCH_SECONDS=30

# --- memory-cgroup (agent-ops#2698) ----------------------------------------

mc_row() {  # mc_row NAME STALE MEMORY_CGROUP_OR_EMPTY [ACCEPTED]
  jq -nc --arg n "$1" --argjson stale "$2" --arg v "$3" --argjson accepted "${4:-false}" \
    '{node: $n, stale: $stale,
      doctor: (if $v == "" then {} else {memory_cgroup: $v, memory_cgroup_accepted: $accepted} end)}'
}
mc_nodes="$(printf '%s\n%s\n%s\n%s\n%s\n' \
  "$(mc_row n1 false unbounded)" "$(mc_row n2 false livelocked)" \
  "$(mc_row n3 false parented)" "$(mc_row n4 false unconfirmed)" \
  "$(mc_row n5 false "")" | jq -sc '.')"
verdict="$(pager_eval_memory_cgroup "$mc_nodes" /dev/null)"
assert_eq "unbounded and livelocked fire" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... naming exactly those two nodes" "n1,n2" \
  "$(jq -r '.nodes | sort | join(",")' <<<"$verdict")"
assert_contains "  ... evidence names each node's own verdict" "n1 (unbounded)" \
  "$(jq -r '.evidence' <<<"$verdict")"
assert_reduced_verdict_eq memory-cgroup "$mc_nodes" /dev/null

mc_nodes_ok="$(printf '%s\n%s\n%s\n' "$(mc_row n1 false bounded)" "$(mc_row n2 false unlimited)" \
  "$(mc_row n3 false "")" | jq -sc '.')"
assert_eq "bounded, unlimited and absent never fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_memory_cgroup "$mc_nodes_ok" /dev/null)")"

mc_nodes_stale="$(printf '%s\n' "$(mc_row n1 true unbounded)" | jq -sc '.')"
assert_eq "a stale node's own reading is not trusted" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_memory_cgroup "$mc_nodes_stale" /dev/null)")"

# --- memory-cgroup: owner acceptance of unbounded (agent-ops#2885) ---------

mc_nodes_accepted="$(printf '%s\n' "$(mc_row n1 false unbounded true)" | jq -sc '.')"
assert_eq "an unbounded node whose doctor.memory_cgroup_accepted is true does not fire" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_memory_cgroup "$mc_nodes_accepted" /dev/null)")"

mc_nodes_mixed="$(printf '%s\n%s\n' \
  "$(mc_row n1 false unbounded true)" "$(mc_row n2 false unbounded false)" | jq -sc '.')"
mc_mixed_verdict="$(pager_eval_memory_cgroup "$mc_nodes_mixed" /dev/null)"
assert_eq "...only the unaccepted sibling fires, never the accepted one" "true" \
  "$(jq -r '.firing' <<<"$mc_mixed_verdict")"
assert_eq "...naming only n2" "n2" "$(jq -r '.nodes | join(",")' <<<"$mc_mixed_verdict")"

mc_nodes_livelocked_flag="$(printf '%s\n' "$(mc_row n1 false livelocked true)" | jq -sc '.')"
assert_eq "a livelocked node still fires even if memory_cgroup_accepted somehow reads true" \
  "true" "$(jq -r '.firing' <<<"$(pager_eval_memory_cgroup "$mc_nodes_livelocked_flag" /dev/null)")"

# --- idle-with-demand (agent-ops#1281) -------------------------------------

ns_ev() {  # ns_ev TS NODE CYCLE STATE CAUSE
  jq -nc --arg ts "$1" --arg n "$2" --arg c "$3" --arg s "$4" --arg cause "$5" \
    '{ts: $ts, node: $n, cycle: $c, event: "node-state", state: $s, cause: $cause}'
}
idle_log="$WORKDIR/idle.jsonl"
# One cycle is several `node-state` events, not one, and this fixture says so:
# agent-cycle.sh logs `overhead` unconditionally at the top of every cycle
# that takes the lock and one more transition per stage-start, and only
# `finalize_node_state_for_cycle` — the last event of the cycle — says how the
# cycle *ended*. A fixture carrying terminal events alone would let an
# invariant that reads the last N *events* pass here while never firing on a
# real union log, which is exactly what this shape exists to prevent.
write_log "$idle_log" \
  "$(ns_ev "$(rel -920)" n1 c1 overhead "")" \
  "$(ns_ev "$(rel -910)" n1 c1 overhead "")" \
  "$(ns_ev "$(rel -900)" n1 c1 idle-with-demand awaiting-tick)" \
  "$(ns_ev "$(rel -620)" n1 c2 overhead "")" \
  "$(ns_ev "$(rel -610)" n1 c2 overhead "")" \
  "$(ns_ev "$(rel -600)" n1 c2 idle-with-demand peer-claimed)" \
  "$(ns_ev "$(rel -320)" n1 c3 overhead "")" \
  "$(ns_ev "$(rel -300)" n1 c3 idle-with-demand coordinator-declined)" \
  "$(cycle_ev "$(rel -650)" n1 c2 none-selected '{"reason":"nothing eligible clears the model'"'"'s own bar","eligible_total":4}')" \
  "$(cycle_ev "$(rel -910)" n1 c1 coordinator-input-fitted '{"detail":"trimmed to rung 3","rung":3}')" \
  "$(ns_ev "$(rel -920)" n2 c1 overhead "")" \
  "$(ns_ev "$(rel -900)" n2 c1 idle-with-demand back-pressure)" \
  "$(ns_ev "$(rel -620)" n2 c2 overhead "")" \
  "$(ns_ev "$(rel -600)" n2 c2 idle-with-demand back-pressure)" \
  "$(ns_ev "$(rel -320)" n2 c3 overhead "")" \
  "$(ns_ev "$(rel -300)" n2 c3 idle-with-demand back-pressure)" \
  "$(ns_ev "$(rel -920)" n3 c1 overhead "")" \
  "$(ns_ev "$(rel -900)" n3 c1 idle-with-demand awaiting-tick)" \
  "$(ns_ev "$(rel -620)" n3 c2 overhead "")" \
  "$(ns_ev "$(rel -610)" n3 c2 producing "")" \
  "$(ns_ev "$(rel -600)" n3 c2 idle-without-demand no-demand)" \
  "$(ns_ev "$(rel -320)" n3 c3 overhead "")" \
  "$(ns_ev "$(rel -300)" n3 c3 idle-with-demand awaiting-tick)"
idle_nodes="$(fleet_rows "$(node_row n1 false active "" "" "")" "$(node_row n2 false active "" "" "")" \
  "$(node_row n3 false active "" "" "")")"
PAGER_EVAL_IDLE_CYCLES=3
verdict="$(pager_eval_idle_with_demand "$idle_nodes" "$idle_log")"
assert_eq "last 3 cycles all ended idle-with-demand (excluding back-pressure): fires" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... names exactly n1" "n1" "$(jq -r '.nodes | join(",")' <<<"$verdict")"
assert_eq "  ... the per-cycle overhead transitions between them do not break the streak" "1" \
  "$(jq -r '.nodes | index("n1") != null' <<<"$verdict" | grep -c true)"
assert_eq "  ... n2's own back-pressure cycles are excluded" "0" \
  "$(jq -r '.nodes | index("n2") != null' <<<"$verdict" | grep -c true)"
assert_eq "  ... n3's one cycle that ended without demand breaks the streak" "0" \
  "$(jq -r '.nodes | index("n3") != null' <<<"$verdict" | grep -c true)"
assert_reduced_verdict_eq idle-with-demand "$idle_nodes" "$idle_log"

# The fault firing-missed had, one invariant along (agent-ops#1686): a node
# demoted mid-streak keeps publishing a fresh heartbeat while requirement
# 2.4 stops its ticks, so nothing can ever break the streak its last cycles
# left behind. n1's own history, unchanged; only its published role moves.
idle_nodes_demoted="$(fleet_rows "$(node_row n1 false standby "" "" "")" \
  "$(node_row n2 false active "" "" "")" "$(node_row n3 false active "" "" "")")"
assert_eq "the node whose streak fires, republished as standby: the verdict is not firing" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_idle_with_demand "$idle_nodes_demoted" "$idle_log")")"

idle_log_short="$WORKDIR/idle-short.jsonl"
write_log "$idle_log_short" \
  "$(ns_ev "$(rel -620)" n1 c1 overhead "")" \
  "$(ns_ev "$(rel -610)" n1 c1 overhead "")" \
  "$(ns_ev "$(rel -600)" n1 c1 idle-with-demand awaiting-tick)" \
  "$(ns_ev "$(rel -320)" n1 c2 overhead "")" \
  "$(ns_ev "$(rel -300)" n1 c2 idle-with-demand awaiting-tick)"
assert_eq "two idle cycles' worth of events, however many: an incomplete window decides nothing" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_idle_with_demand "$idle_nodes" "$idle_log_short")")"
assert_eq "  ... evidence carries the none-selected reason" "1" \
  "$(grep -c 'nothing eligible clears' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... evidence carries the fit report" "1" \
  "$(grep -c 'trimmed to rung 3' <<<"$(jq -r '.evidence' <<<"$verdict")")"

PAGER_EVAL_IDLE_CYCLES=""
assert_eq "no configured cycle count: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_idle_with_demand "$idle_nodes" "$idle_log")")"
PAGER_EVAL_IDLE_CYCLES=3

# --- coordinator-fit-ladder-pinned (agent-ops#1281) ------------------------

fit_ev() {  # fit_ev TS NODE CYCLE RUNG DROPPED
  jq -nc --arg ts "$1" --arg n "$2" --arg c "$3" --argjson rung "$4" --argjson dropped "$5" \
    '{ts: $ts, node: $n, cycle: $c, event: "coordinator-input-fitted", rung: $rung, entries_dropped: $dropped}'
}
fit_log="$WORKDIR/fit.jsonl"
# n1 sits at the ladder's very last notch (rung 20: ten prose tiers and ten
# entry caps, agent-ops#1379/agent-ops#2191); n2 sits at rung 11, the *first* of the entry
# caps — the notch agent-ops#1281's own evidence records (`poetic-1`, 48–68
# entries dropped in 149 of 150 fitted cycles from 2026-09-04, rung 9 of the
# eight-tier ladder of the day) — both are the ladder out of prose to shed and
# dropping whole entries, which is what this invariant is about. n3 comes back
# up to a prose rung, dropping nothing, within the window; n4 sits on the
# identity-only rung 10, the tightest *trim*, dropping nothing on every cycle,
# which is the ordinary shape agent-ops#1379 made of a ~300-entry backlog and
# must never read as pinned.
write_log "$fit_log" \
  "$(fit_ev "$(rel -7200)" n1 c1 20 12)" \
  "$(fit_ev "$(rel -3600)" n1 c2 20 30)" \
  "$(fit_ev "$(rel -7200)" n2 c1 11 48)" \
  "$(fit_ev "$(rel -3600)" n2 c2 11 68)" \
  "$(fit_ev "$(rel -900)" n3 c1 11 8)" \
  "$(fit_ev "$(rel -300)" n3 c2 6 0)" \
  "$(fit_ev "$(rel -7000)" n4 c1 10 0)" \
  "$(fit_ev "$(rel -3000)" n4 c2 10 0)"
verdict="$(pager_eval_fit_ladder_pinned "[]" "$fit_log")"
assert_eq "every fitted cycle in the entry-dropping segment: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... names n1, pinned at the ladder's last notch" "1" \
  "$(jq -r '.nodes | index("n1") != null' <<<"$verdict" | grep -c true)"
assert_eq "  ... names n2 too, pinned at rung 11 — agent-ops#1128's own shape, renumbered" "1" \
  "$(jq -r '.nodes | index("n2") != null' <<<"$verdict" | grep -c true)"
assert_eq "  ... evidence carries n2's own rung and drop range" "1" \
  "$(grep -c 'n2 (2 cycle(s) at rung 11-11, 48-68 entries dropped)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... n3 (one cycle back up to a prose rung, dropping nothing) is excluded" "0" \
  "$(jq -r '.nodes | index("n3") != null' <<<"$verdict" | grep -c true)"
assert_eq "  ... n4 (every cycle on the identity-only rung 10, dropping nothing) is excluded" "0" \
  "$(jq -r '.nodes | index("n4") != null' <<<"$verdict" | grep -c true)"
assert_reduced_verdict_eq coordinator-fit-ladder-pinned "[]" "$fit_log"

fit_log_none="$WORKDIR/fit-none.jsonl"
write_log "$fit_log_none" "$(fit_ev "$(rel -100000)" n1 c1 20 12)"
assert_eq "the only fitted cycle is outside the trailing 24h: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_fit_ladder_pinned "[]" "$fit_log_none")")"

# --- work-order-repaired-rate (agent-ops#1281) ------------------------------

sel_ev() { jq -nc --arg ts "$1" --arg n "$2" --arg c "$3" '{ts: $ts, node: $n, cycle: $c, event: "selection"}'; }
repaired_ev() { jq -nc --arg ts "$1" --arg n "$2" --arg c "$3" '{ts: $ts, node: $n, cycle: $c, event: "work-order-repaired"}'; }
rate_log="$WORKDIR/rate.jsonl"
write_log "$rate_log" \
  "$(sel_ev "$(rel -3600)" n1 c1)" "$(repaired_ev "$(rel -3550)" n1 c1)" \
  "$(sel_ev "$(rel -3000)" n1 c2)" \
  "$(sel_ev "$(rel -2000)" n1 c3)" \
  "$(sel_ev "$(rel -1000)" n1 c4)" "$(repaired_ev "$(rel -950)" n1 c4)"
PAGER_EVAL_REPAIR_RATE_PERCENT=20
verdict="$(pager_eval_work_order_repaired_rate "[]" "$rate_log")"
assert_eq "2 of 4 selections repaired (50%), above the 20% threshold: fires" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the rate" "1" "$(grep -c '50%' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq work-order-repaired-rate "[]" "$rate_log"

PAGER_EVAL_REPAIR_RATE_PERCENT=60
assert_eq "the same rate under a 60% threshold: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_work_order_repaired_rate "[]" "$rate_log")")"

rate_log_empty="$WORKDIR/rate-empty.jsonl"
: > "$rate_log_empty"
PAGER_EVAL_REPAIR_RATE_PERCENT=20
assert_eq "no selections in the window: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_work_order_repaired_rate "[]" "$rate_log_empty")")"

# --- blocked-label-orphaned (agent-ops#1281) --------------------------------

orph_log="$WORKDIR/orphaned.jsonl"
write_log "$orph_log" \
  "$(cycle_ev 2026-09-01T00:00:00Z n1 c1 attempt-failed '{"repo":"o/r","item":"5","kind":"needs-refinement","blocked_label":"blocked"}')" \
  "$(cycle_ev 2026-09-01T00:00:01Z n1 c1 own-label-action '{"repo":"o/r","item":"5","label":"blocked","action":"add"}')" \
  "$(cycle_ev 2026-09-02T00:00:00Z n1 c2 unblocked '{"repo":"o/r","item":"5"}')"
STUB_GH_LIST_BY_LABEL=()
STUB_GH_LIST_OPEN='[]'
verdict="$(pager_eval_blocked_label_orphaned "[]" "$orph_log")"
assert_eq "an own-label-action add with no later remove, and the block cleared: fires" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the issue" "1" "$(grep -c 'o/r#5' <<<"$(jq -r '.evidence' <<<"$verdict")")"
# The four helpers this reads through (`blocked_items`,
# `refinement_blocked_label_stale`, `_pager_blocked_label_candidate_repos`,
# `refinement_blocked_label_orphaned`) are what the declaration must cover;
# test/union-stream.test.sh's program check sees their bodies only because
# its `pager_program_of` appends them by hand, and this comparison is the
# net under that one.
assert_reduced_verdict_eq blocked-label-orphaned "[]" "$orph_log"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_UNION_LOG_FILE="$orph_log"
PAGER_REMEDY_LOG_FILE="$WORKDIR/orph-remedy.jsonl"; : > "$PAGER_REMEDY_LOG_FILE"
PAGER_REMEDY_NODE="n1"; PAGER_REMEDY_CYCLE="c9"
STUB_GH_EDIT_OK=1
outcome="$(pager_remedy_blocked_label_orphaned blocked-label-orphaned "irrelevant, re-derived live")"
assert_eq "the remedy removes the orphaned label" "removed 1 orphaned label(s); 0 removal(s) failed" "$outcome"
assert_eq "  ... via issue edit --remove-label" "1" "$(grep -c '^issue edit' "$GH_CALLS_FILE")"

STUB_GH_EDIT_OK=0
outcome="$(pager_remedy_blocked_label_orphaned blocked-label-orphaned "irrelevant, re-derived live")"
assert_eq "a failing removal is reported, not silently dropped" "removed 0 orphaned label(s); 1 removal(s) failed" "$outcome"
failed_event="$(jq -c 'select(.event == "label-remove-failed")' "$PAGER_REMEDY_LOG_FILE" | tail -1)"
assert_eq "  ... the failure logs a label-remove-failed event, not just a counter" "1" \
  "$(jq -r '. != null' <<<"$failed_event" | grep -c true)"
assert_eq "  ... carrying gh's own exit code" "1" \
  "$(jq -r '.exit_code == 1' <<<"$failed_event" | grep -c true)"
assert_eq "  ... and gh's own stderr text, not discarded" "1" \
  "$(jq -r '.stderr' <<<"$failed_event" | grep -c "the-label' not found")"
STUB_GH_EDIT_OK=1

orph_log_clear="$WORKDIR/orphaned-clear.jsonl"
write_log "$orph_log_clear" \
  "$(cycle_ev 2026-09-01T00:00:00Z n1 c1 warning '{"detail":"unrelated"}')"
assert_eq "no blocked-label history at all: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_blocked_label_orphaned "[]" "$orph_log_clear")")"

# agent-ops#2466: a repo renamed since the block was recorded
# (`previous_slugs`, `config_repo_slug_aliases`) must have its old-slug
# history read, and written, against its current slug — never the one a
# repo transfer left behind, which a live `gh` write does not follow even
# though a read does. An `attempt-failed`/`unblocked` pair (rather than an
# `own-label-action`) isolates the live-read half
# (`refinement_blocked_label_orphaned`) from `refinement_blocked_label_
# stale`'s own history-only half, which never consults the live stub at all
# — the two are covered separately below and by the pre-existing fixture
# above.
PAGER_EVAL_REPOS_JSON='[{"slug":"new/r","previous_slugs":["old/r"]}]'
orph_log_aliased="$WORKDIR/orphaned-aliased.jsonl"
write_log "$orph_log_aliased" \
  "$(cycle_ev 2026-09-01T00:00:00Z n1 c1 attempt-failed '{"repo":"old/r","item":"6","kind":"needs-refinement","blocked_label":"blocked"}')" \
  "$(cycle_ev 2026-09-02T00:00:00Z n1 c2 unblocked '{"repo":"old/r","item":"6"}')"

: > "$GH_CALLS_FILE"
STUB_GH_LIST_BY_LABEL=(["blocked:needs-refinement"]="[]")
verdict="$(pager_eval_blocked_label_orphaned "[]" "$orph_log_aliased")"
assert_eq "an old-slug cleared block, the live read under the current slug shows the label already absent: does not fire" "false" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... the live read queried the current slug" "1" \
  "$(grep -c '^issue list -R new/r ' "$GH_CALLS_FILE")"
assert_eq "  ... never the old one" "0" \
  "$(grep -c '^issue list -R old/r ' "$GH_CALLS_FILE")"

STUB_GH_LIST_BY_LABEL=(["blocked:needs-refinement"]='[{"number":6,"labels":[{"name":"blocked:needs-refinement"}]}]')
verdict="$(pager_eval_blocked_label_orphaned "[]" "$orph_log_aliased")"
assert_eq "the same history, with the label genuinely still live: fires" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the issue under the current slug" "1" \
  "$(grep -c 'new/r#6' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq blocked-label-orphaned "[]" "$orph_log_aliased"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_UNION_LOG_FILE="$orph_log_aliased"
PAGER_REMEDY_LOG_FILE="$WORKDIR/orph-alias-remedy.jsonl"; : > "$PAGER_REMEDY_LOG_FILE"
PAGER_REMEDY_NODE="n1"; PAGER_REMEDY_CYCLE="c9"
STUB_GH_EDIT_OK=1
outcome="$(pager_remedy_blocked_label_orphaned blocked-label-orphaned "irrelevant, re-derived live")"
assert_eq "the remedy removes the still-live label" "removed 1 orphaned label(s); 0 removal(s) failed" "$outcome"
assert_eq "  ... the gh issue edit call names the current slug" "1" \
  "$(grep -c '^issue edit 6 -R new/r' "$GH_CALLS_FILE")"
assert_eq "  ... never the old one" "0" \
  "$(grep -c '^issue edit 6 -R old/r' "$GH_CALLS_FILE")"

STUB_GH_LIST_BY_LABEL=()

# agent-ops#2466's other half: `refinement_blocked_label_stale`'s own
# history-only hits (an `own-label-action add` with no later `remove`, the
# live-removal retry requirement 38b's own reconciliation sweep also reads)
# carry whatever `.repo` the triggering event recorded — resolved here too,
# so the retry's own `gh issue edit --remove-label` lands on the current
# slug.
PAGER_EVAL_REPOS_JSON='[{"slug":"new/r","previous_slugs":["old/r"]}]'
orph_log_stale_aliased="$WORKDIR/orphaned-stale-aliased.jsonl"
write_log "$orph_log_stale_aliased" \
  "$(cycle_ev 2026-09-01T00:00:00Z n1 c1 own-label-action '{"repo":"old/r","item":"7","label":"blocked:needs-refinement","action":"add"}')"
STUB_GH_LIST_OPEN='[]'
verdict="$(pager_eval_blocked_label_orphaned "[]" "$orph_log_stale_aliased")"
assert_eq "an old-slug own-label-action add with no later remove: fires (the stale-retry half, independent of live state)" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the issue under the current slug" "1" \
  "$(grep -c 'new/r#7' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq blocked-label-orphaned "[]" "$orph_log_stale_aliased"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_UNION_LOG_FILE="$orph_log_stale_aliased"
PAGER_REMEDY_LOG_FILE="$WORKDIR/orph-stale-alias-remedy.jsonl"; : > "$PAGER_REMEDY_LOG_FILE"
PAGER_REMEDY_NODE="n1"; PAGER_REMEDY_CYCLE="c9"
STUB_GH_EDIT_OK=1
outcome="$(pager_remedy_blocked_label_orphaned blocked-label-orphaned "irrelevant, re-derived live")"
assert_eq "the remedy retries the stale removal" "removed 1 orphaned label(s); 0 removal(s) failed" "$outcome"
assert_eq "  ... the gh issue edit call names the current slug" "1" \
  "$(grep -c '^issue edit 7 -R new/r' "$GH_CALLS_FILE")"
assert_eq "  ... never the old one" "0" \
  "$(grep -c '^issue edit 7 -R old/r' "$GH_CALLS_FILE")"

# And it converges: the removal the remedy just made is logged
# `own-label-action remove` under the *canonical* slug, which the resolved
# grouping pairs with the old-slug `add` — so the next evaluation window
# clears instead of re-firing for ever. This is the half of #2466's own
# acceptance that the already-paired fixture below cannot show, because
# there the first pass finds nothing to remove and folds an empty remedy log
# back in; here a real write had to happen first, which is the shape of
# #1156 if its own removals never succeeded under the old slug at all.
assert_eq "  ... and the remedy's own remove event is logged under the current slug" "new/r" \
  "$(jq -r 'select(.event == "own-label-action") | .repo' "$PAGER_REMEDY_LOG_FILE")"
orph_stale_alias_pass2="$WORKDIR/orphaned-stale-aliased-pass2.jsonl"
cat "$orph_log_stale_aliased" "$PAGER_REMEDY_LOG_FILE" > "$orph_stale_alias_pass2"
assert_eq "  ... so a second pass with that remedy event folded back in stops firing" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_blocked_label_orphaned "[]" "$orph_stale_alias_pass2")")"

# Resolution collapses two slugs onto one, so a renamed repo whose history
# names both its old and its current slug — the case this whole resolution
# exists for — reaches the candidate list twice and must be acted on once.
# Both halves are covered: the live-read loop (two identical `gh issue list`
# reads, two identical hits) and `refinement_blocked_label_stale`'s own
# grouping, which keys on each event's literal `repo` and so offers the same
# label twice when it was added under both slugs with no successful removal
# under either.
: > "$GH_CALLS_FILE"
orph_log_both_slugs="$WORKDIR/orphaned-both-slugs.jsonl"
write_log "$orph_log_both_slugs" \
  "$(cycle_ev 2026-09-01T00:00:00Z n1 c1 attempt-failed '{"repo":"old/r","item":"8","kind":"needs-refinement","blocked_label":"blocked"}')" \
  "$(cycle_ev 2026-09-02T00:00:00Z n1 c2 unblocked '{"repo":"old/r","item":"8"}')" \
  "$(cycle_ev 2026-09-03T00:00:00Z n1 c3 own-label-action '{"repo":"old/r","item":"9","label":"blocked:needs-refinement","action":"add"}')" \
  "$(cycle_ev 2026-09-04T00:00:00Z n1 c4 own-label-action '{"repo":"new/r","item":"9","label":"blocked:needs-refinement","action":"add"}')"
STUB_GH_LIST_BY_LABEL=(["blocked:needs-refinement"]='[{"number":8,"labels":[{"name":"blocked:needs-refinement"}]}]')
verdict="$(pager_eval_blocked_label_orphaned "[]" "$orph_log_both_slugs")"
assert_eq "both slugs in the history, each resolving to the same repo: the live read is made once" "1" \
  "$(grep -c '^issue list -R new/r ' "$GH_CALLS_FILE")"
assert_eq "  ... the live-read hit is counted once, not once per slug" "1" \
  "$(grep -c 'new/r#8' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... and so is the stale-retry hit added under both slugs" "1" \
  "$(grep -c 'new/r#9' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... two issues, two orphaned labels — never four" "1" \
  "$(grep -c '^2 orphaned blocked-label issue(s)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq blocked-label-orphaned "[]" "$orph_log_both_slugs"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_UNION_LOG_FILE="$orph_log_both_slugs"
PAGER_REMEDY_LOG_FILE="$WORKDIR/orph-both-slugs-remedy.jsonl"; : > "$PAGER_REMEDY_LOG_FILE"
PAGER_REMEDY_NODE="n1"; PAGER_REMEDY_CYCLE="c9"
STUB_GH_EDIT_OK=1
outcome="$(pager_remedy_blocked_label_orphaned blocked-label-orphaned "irrelevant, re-derived live")"
assert_eq "the remedy removes each label once" "removed 2 orphaned label(s); 0 removal(s) failed" "$outcome"
assert_eq "  ... one gh issue edit per issue, not one per recorded slug" "1" \
  "$(grep -c '^issue edit 8 -R new/r' "$GH_CALLS_FILE")"
assert_eq "  ... for the stale-retry hit too" "1" \
  "$(grep -c '^issue edit 9 -R new/r' "$GH_CALLS_FILE")"
assert_eq "  ... and one own-label-action event per removal, never a duplicate pair" "2" \
  "$(grep -c '"event":"own-label-action"' "$PAGER_REMEDY_LOG_FILE")"

# agent-ops#2140's refinement.sh half: an `add` logged under the repo's
# pre-rename slug and a `remove` logged under its current one — the #1156
# shape exactly, where resolving only the *output* slug (the fix above)
# leaves the two events in separate groups forever, so the pairing itself
# must resolve through the same aliases map before grouping.
PAGER_EVAL_REPOS_JSON='[{"slug":"Pullwright/agent-ops","previous_slugs":["Poetic-Poems/agent-ops"]}]'
rename_pair_log="$WORKDIR/orphaned-rename-pair.jsonl"
write_log "$rename_pair_log" \
  "$(cycle_ev 2026-09-01T00:00:00Z n1 c1 own-label-action '{"repo":"Poetic-Poems/agent-ops","item":"1156","label":"blocked","action":"add"}')" \
  "$(cycle_ev 2026-10-01T00:00:00Z n1 c2 own-label-action '{"repo":"Pullwright/agent-ops","item":"1156","label":"blocked","action":"remove"}')"
STUB_GH_LIST_BY_LABEL=()
STUB_GH_LIST_OPEN='[]'
verdict="$(pager_eval_blocked_label_orphaned "[]" "$rename_pair_log")"
assert_eq "an add logged under the old slug paired with a remove logged under the current one clears — never re-firing because the removal already succeeded" \
  "false" "$(jq -r '.firing' <<<"$verdict")"
assert_reduced_verdict_eq blocked-label-orphaned "[]" "$rename_pair_log"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_UNION_LOG_FILE="$rename_pair_log"
PAGER_REMEDY_LOG_FILE="$WORKDIR/orph-rename-pair-remedy.jsonl"; : > "$PAGER_REMEDY_LOG_FILE"
PAGER_REMEDY_NODE="n1"; PAGER_REMEDY_CYCLE="c9"
outcome="$(pager_remedy_blocked_label_orphaned blocked-label-orphaned "irrelevant, re-derived live")"
assert_eq "the remedy finds nothing to remove — the pairing cleared it before any write was needed" \
  "removed 0 orphaned label(s); 0 removal(s) failed" "$outcome"

# A second pass with the (empty) remedy log folded back in must stay
# non-firing too — #1156's own defect was a phantom hit that never cleared
# no matter how many remedy passes ran against it.
rename_pair_pass2_log="$WORKDIR/orphaned-rename-pair-pass2.jsonl"
cat "$rename_pair_log" "$PAGER_REMEDY_LOG_FILE" > "$rename_pair_pass2_log"
assert_eq "a second pass, with the first pass's own (empty) remedy log folded back in, stays non-firing" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_blocked_label_orphaned "[]" "$rename_pair_pass2_log")")"

STUB_GH_LIST_BY_LABEL=()
PAGER_EVAL_REPOS_JSON=""

# --- claim-unreconciled (agent-ops#1281) ------------------------------------

claim_log="$WORKDIR/claim.jsonl"
write_log "$claim_log" \
  "$(cycle_ev "$(rel -100)" n1 c1 enabler-examined '{"repo":"o/r","item":"9","outcome":"escalate"}')"
verdict="$(pager_eval_claim_unreconciled "[]" "$claim_log")"
assert_eq "an escalate verdict with no matching escalated event in the same cycle: fires" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the item and cycle" "1" \
  "$(grep -c 'o/r#9 (cycle c1)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq claim-unreconciled "[]" "$claim_log"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_UNION_LOG_FILE="$claim_log"
PAGER_REMEDY_NODE="n1"; PAGER_REMEDY_CYCLE="c9"
STUB_GH_COMMENT_OK=1
outcome="$(pager_remedy_claim_unreconciled claim-unreconciled "irrelevant, re-derived live")"
assert_eq "the remedy posts one correction comment" "posted 1 correction comment(s)" "$outcome"
assert_eq "  ... on the claimed item's own thread" "1" "$(grep -c '^issue comment 9 ' "$GH_CALLS_FILE")"

claim_log_reconciled="$WORKDIR/claim-reconciled.jsonl"
write_log "$claim_log_reconciled" \
  "$(cycle_ev "$(rel -100)" n1 c1 escalated '{"repo":"o/r","item":"9","issue_number":11}')" \
  "$(cycle_ev "$(rel -99)" n1 c1 enabler-examined '{"repo":"o/r","item":"9","outcome":"escalate"}')"
assert_eq "a matching escalated event in the same cycle: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_claim_unreconciled "[]" "$claim_log_reconciled")")"
# The reconciling `escalated` is a second declared type: dropped from the
# declaration, the reduction would fire where the whole fixture does not.
assert_reduced_verdict_eq claim-unreconciled "[]" "$claim_log_reconciled"

claim_log_failed="$WORKDIR/claim-failed.jsonl"
write_log "$claim_log_failed" \
  "$(cycle_ev "$(rel -100)" n1 c1 enabler-examined '{"repo":"o/r","item":"9","outcome":"escalation-failed"}')"
assert_eq "an escalation-failed outcome (never claimed escalate): does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_claim_unreconciled "[]" "$claim_log_failed")")"

# The union log is never rotated (scripts/rotate-logs.sh), so an unwindowed
# reading would fire on agent-ops#815's own original incident for ever and
# could never clear — and the remedy would comment on items settled months
# ago. Both the eval and its remedy are bound to the trailing 24h.
claim_log_old="$WORKDIR/claim-old.jsonl"
write_log "$claim_log_old" \
  "$(cycle_ev "$(rel -172800)" n1 c1 enabler-examined '{"repo":"o/r","item":"9","outcome":"escalate"}')"
assert_eq "an unreconciled claim older than the trailing 24h: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_claim_unreconciled "[]" "$claim_log_old")")"
: > "$GH_CALLS_FILE"
PAGER_REMEDY_UNION_LOG_FILE="$claim_log_old"
assert_eq "  ... and its remedy comments on nothing" \
  "no unreconciled claim found on re-check — nothing to correct" \
  "$(pager_remedy_claim_unreconciled claim-unreconciled "irrelevant, re-derived live")"
assert_eq "  ... posting no comment at all" "0" "$(grep -c '^issue comment' "$GH_CALLS_FILE")"

# --- gather-claimed-degraded (agent-ops#2277) -------------------------------

guard_degraded_ev() {  # guard_degraded_ev TS SITE DETAIL
  cycle_ev "$1" n1 c1 guard-degraded "$(jq -nc --arg s "$2" --arg d "$3" '{site: $s, detail: $d, n: 1}')"
}

gcd_log="$WORKDIR/gather-claimed-degraded.jsonl"
write_log "$gcd_log" \
  "$(guard_degraded_ev "$(rel -100)" "gather_claimed:Poetic-Poems/poetic" \
      "jq: error (at <unknown>): startswith() requires string inputs")"
verdict="$(pager_eval_gather_claimed_degraded "[]" "$gcd_log")"
assert_eq "a guard-degraded gather_claimed startswith() type error: fires" "true" \
  "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the repo" "1" \
  "$(grep -c 'Poetic-Poems/poetic' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq gather-claimed-degraded "[]" "$gcd_log"

gcd_log_other_site="$WORKDIR/gather-claimed-degraded-other-site.jsonl"
write_log "$gcd_log_other_site" \
  "$(guard_degraded_ev "$(rel -100)" "updater:n1" "some other failure")"
assert_eq "a guard-degraded event at a different site: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_gather_claimed_degraded "[]" "$gcd_log_other_site")")"

gcd_log_other_detail="$WORKDIR/gather-claimed-degraded-other-detail.jsonl"
write_log "$gcd_log_other_detail" \
  "$(guard_degraded_ev "$(rel -100)" "gather_claimed:o/r" "jq: error: some unrelated failure")"
assert_eq "a gather_claimed guard-degraded event whose detail lacks the signature: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_gather_claimed_degraded "[]" "$gcd_log_other_detail")")"

gcd_log_empty="$WORKDIR/gather-claimed-degraded-empty.jsonl"
write_log "$gcd_log_empty" "$(cycle_ev "$(rel -100)" n1 c1 warning '{"detail":"unrelated"}')"
assert_eq "an empty/irrelevant log: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_gather_claimed_degraded "[]" "$gcd_log_empty")")"

gcd_log_old="$WORKDIR/gather-claimed-degraded-old.jsonl"
write_log "$gcd_log_old" \
  "$(guard_degraded_ev "$(rel -172800)" "gather_claimed:Poetic-Poems/poetic" \
      "jq: error (at <unknown>): startswith() requires string inputs")"
assert_eq "the same signature outside the trailing 24h: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_gather_claimed_degraded "[]" "$gcd_log_old")")"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_REPO="reader/repo"
outcome="$(pager_remedy_gather_claimed_degraded gather-claimed-degraded \
  "1 guard-degraded gather_claimed event(s) in the trailing 24h (jq startswith() type error) — repo(s): Poetic-Poems/poetic")"
assert_eq "the remedy reports what it filed" "1" "$(grep -c 'reader/repo#701' <<<"$outcome")"
assert_eq "  ... labelled pw::type:tech-debt" "1" \
  "$(grep '^issue create' "$GH_CALLS_FILE" | grep -c 'pw::type:tech-debt')"
assert_eq "  ... filed in the reader's own repo (PAGER_REMEDY_REPO), unassigned" "0" \
  "$(grep '^issue create' "$GH_CALLS_FILE" | grep -c -- '--assignee')"

PAGER_REMEDY_REPO=""
if pager_remedy_gather_claimed_degraded gather-claimed-degraded "x" >/dev/null 2>&1; then
  printf 'FAIL - no PAGER_REMEDY_REPO should return failure\n'; failures=$(( failures + 1 ))
else
  printf 'ok   - no PAGER_REMEDY_REPO returns failure rather than filing nowhere\n'
fi

# --- escalation-burst (agent-ops#1281) --------------------------------------

esc_ev() { jq -nc --arg ts "$1" --arg n "$2" --arg c "$3" --arg r "$4" --arg i "$5" \
  '{ts: $ts, node: $n, cycle: $c, event: "escalated", repo: $r, item: $i}'; }
burst_log="$WORKDIR/burst.jsonl"
write_log "$burst_log" \
  "$(esc_ev "$(rel -300)" n1 c1 o/r 1)" "$(esc_ev "$(rel -200)" n1 c2 o/r 2)" "$(esc_ev "$(rel -100)" n1 c3 o/r 3)"
PAGER_EVAL_ESCALATION_BURST=2
verdict="$(pager_eval_escalation_burst "[]" "$burst_log")"
assert_eq "3 escalations in 24h, above a burst threshold of 2: fires" "true" "$(jq -r '.firing' <<<"$verdict")"

PAGER_EVAL_ESCALATION_BURST=10
assert_eq "the same 3 escalations under a burst threshold of 10: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_escalation_burst "[]" "$burst_log")")"

reflag_log="$WORKDIR/reflag.jsonl"
write_log "$reflag_log" \
  "$(cycle_ev "$(rel -500)" n1 c1 attempt-failed '{"repo":"o/r","item":"9","detail":"cannot tell what done means","unblock_condition":"a human clarifies scope"}')" \
  "$(esc_ev "$(rel -400)" n1 c1 o/r 9)" \
  "$(cycle_ev "$(rel -300)" n1 c2 attempt-failed '{"repo":"o/r","item":"9","detail":"cannot tell what done means","unblock_condition":"a human clarifies scope"}')" \
  "$(esc_ev "$(rel -200)" n1 c2 o/r 9)"
PAGER_EVAL_ESCALATION_BURST=10
verdict="$(pager_eval_escalation_burst "[]" "$reflag_log")"
assert_eq "the same re-flag reason paged the same item twice: fires despite a high burst threshold" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the reflagged item" "1" "$(grep -c 'o/r#9 reflagged 2x' <<<"$(jq -r '.evidence' <<<"$verdict")")"
# Both halves of the declaration are load-bearing here: the burst count reads
# `escalated`, the re-flag fingerprint reads the `attempt-failed` behind it.
assert_reduced_verdict_eq escalation-burst "[]" "$reflag_log"

reflag_log_old="$WORKDIR/reflag-old.jsonl"
write_log "$reflag_log_old" \
  "$(cycle_ev "$(rel -176400)" n1 c1 attempt-failed '{"repo":"o/r","item":"9","detail":"cannot tell what done means","unblock_condition":"a human clarifies scope"}')" \
  "$(esc_ev "$(rel -176000)" n1 c1 o/r 9)" \
  "$(cycle_ev "$(rel -175000)" n1 c2 attempt-failed '{"repo":"o/r","item":"9","detail":"cannot tell what done means","unblock_condition":"a human clarifies scope"}')" \
  "$(esc_ev "$(rel -174000)" n1 c2 o/r 9)"
PAGER_EVAL_ESCALATION_BURST=10
assert_eq "the same re-flag reason, but outside the trailing 24h: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_escalation_burst "[]" "$reflag_log_old")")"

PAGER_EVAL_ESCALATION_BURST=""
assert_eq "no configured burst threshold: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_escalation_burst "[]" "$burst_log")")"

# --- digest-truncated (agent-ops#1281, ts-bound live query per agent-ops#1348) --

digest_ev() { jq -nc --arg ts "$1" --arg r "$2" --argjson ok "$3" --argjson ic "$4" --argjson pc "$5" \
  '{ts: $ts, node: "n1", cycle: "c1", event: "source-state-digest", repo: $r, ok: $ok, issues_count: $ic, open_prs_count: $pc}'; }
digest_ts="2026-01-01T00:00:00Z"
digest_log="$WORKDIR/digest.jsonl"
write_log "$digest_log" "$(digest_ev "$digest_ts" o/r true 50 2)"
STUB_GH_API_MAP=(["search/issues?q=repo:o/r+type:issue+state:open+created:<=$digest_ts"]="150"
                 ["search/issues?q=repo:o/r+type:pr+state:open+created:<=$digest_ts"]="2")
verdict="$(pager_eval_digest_truncated "[]" "$digest_log")"
assert_eq "the digest undercounts a live total as of the digest's own ts: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the repo and both counts" "1" \
  "$(grep -c 'o/r (digest issues=50/live=150, digest open_prs=2/live=2)' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq digest-truncated "[]" "$digest_log"

: > "$GH_CALLS_FILE"
: > "$WORKDIR/pager-remedy.jsonl"
PAGER_REMEDY_LOG_FILE="$WORKDIR/pager-remedy.jsonl"
PAGER_REMEDY_NODE="n1"
PAGER_REMEDY_CYCLE="c9"
outcome="$(pager_remedy_digest_truncated digest-truncated "$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "the remedy vetoes the affected repo" "vetoed this cycle's work-gone clearances for 1 repo(s) pending a healthy digest" "$outcome"
assert_eq "  ... logging a digest-truncation-veto event" "1" \
  "$(grep -c '"event":"digest-truncation-veto"' "$WORKDIR/pager-remedy.jsonl")"
assert_eq "  ... naming the affected repo" "1" \
  "$(grep -c '"repo":"o/r"' "$WORKDIR/pager-remedy.jsonl")"

STUB_GH_API_MAP=(["search/issues?q=repo:o/r+type:issue+state:open+created:<=$digest_ts"]="50"
                 ["search/issues?q=repo:o/r+type:pr+state:open+created:<=$digest_ts"]="2")
assert_eq "a digest that matches the live count as of its own ts: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_digest_truncated "[]" "$digest_log")")"

# The #1348 false positive this bound exists to prevent: the digest matches
# the live total as of its own ts (the case just above), but ordinary
# traffic since then has created more issues/PRs — an unbounded "right now"
# query would see those and fire; the ts-bound query must not.
STUB_GH_API_MAP=(["search/issues?q=repo:o/r+type:issue+state:open+created:<=$digest_ts"]="50"
                 ["search/issues?q=repo:o/r+type:pr+state:open+created:<=$digest_ts"]="2"
                 ["search/issues?q=repo:o/r+type:issue+state:open"]="217"
                 ["search/issues?q=repo:o/r+type:pr+state:open"]="3")
assert_eq "more issues/PRs exist by evaluation time than as of the digest's own ts: does not fire (the #1348 signature)" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_digest_truncated "[]" "$digest_log")")"

digest_log_empty="$WORKDIR/digest-empty.jsonl"
: > "$digest_log_empty"
assert_eq "no source-state-digest events at all: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_digest_truncated "[]" "$digest_log_empty")")"

# --- landing-never-armed (agent-ops#1280) -----------------------------------

landing_ev() {  # landing_ev TS EVENT REPO [REASON [CLASS]]
  # CLASS defaults to REASON's own text before its first colon — the real
  # `_landing_refuse` class for every fixture below whose REASON happens to
  # carry one (issue #1992's actual bug only ever showed for a class, like
  # `autonomy-level`, whose REASON carries none) — but a caller can always
  # pass CLASS explicitly, which is what proves the fix: the event's own
  # `class` field groups correctly even when REASON has no colon to split.
  local reason="${4:-}" class="${5:-}"
  [[ -n "$class" || -z "$reason" ]] || class="${reason%%:*}"
  jq -nc --arg ts "$1" --arg ev "$2" --arg r "$3" --arg reason "$reason" --arg class "$class" \
    '{ts: $ts, node: "n1", cycle: "c1", event: $ev, repo: $r}
     + (if $reason == "" then {} else {reason: $reason} end)
     + (if $class == "" then {} else {class: $class} end)'
}

lna_log="$WORKDIR/landing-never-armed.jsonl"
write_log "$lna_log" \
  "$(landing_ev "$(rel -500000)" landing-refused o/r "unknown:could not establish o/r#1's changed-file list")" \
  "$(landing_ev "$(rel -400000)" landing-refused o/r "ineligible:complexity high")" \
  "$(landing_ev "$(rel -300000)" landing-refused human/repo "ineligible:complexity high")"

PAGER_EVAL_REPOS_JSON='[{"slug":"o/r","merge_autonomy":"agent-merges-routine"},
  {"slug":"human/repo","merge_autonomy":"human"},
  {"slug":"idle/repo","merge_autonomy":"agent-merges-all"}]'
PAGER_EVAL_LANDING_ARMED_WITHIN_DAYS=7
verdict="$(pager_eval_landing_never_armed "[]" "$lna_log")"
assert_eq "a repo at agent-merges-routine with refusals and zero armings in the window: fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the repo and its refusal count" "1" \
  "$(grep -c 'o/r (2 refusal' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... a repo at human is excluded despite the same refusal pattern" "0" \
  "$(grep -c 'human/repo' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... a repo with no landing-refused activity in the window never fires" "0" \
  "$(grep -c 'idle/repo' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq landing-never-armed "[]" "$lna_log"
# agent-ops#3004: the verdict's own `repos` field names exactly the firing
# repo(s), sorted — `_pager_evaluate_one`'s opt-in convention for folding a
# repo-scoped invariant's firing repo(s) into its dedup item, so a later fire
# naming a disjoint repo set never reuses this one's own tracking issue.
assert_eq "  ... the verdict's own repos field names the one firing repo" \
  '["o/r"]' "$(jq -c '.repos' <<<"$verdict")"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_REPO="reader/repo"
PAGER_REMEDY_REPO_SCOPE="o/r"  # agent-ops#3004: what pager_file would derive from the verdict's own `repos` field
outcome="$(pager_remedy_landing_never_armed landing-never-armed "$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "the remedy reports what it filed" "1" "$(grep -c 'reader/repo#701' <<<"$outcome")"
assert_eq "  ... labelled pw::type:tech-debt" "1" \
  "$(grep '^issue create' "$GH_CALLS_FILE" | grep -c 'pw::type:tech-debt')"
assert_eq "  ... the histogram carries 'unknown', so the body names the #718 signature" "1" \
  "$(grep -c 'This is the #718 signature' "$WORKDIR/last-issue-body")"

# agent-ops#3004: the remedy's own item reference folds in
# PAGER_REMEDY_REPO_SCOPE exactly as pager_file's does, so a later fire
# naming a different repo never dedups onto this repo's tech-debt issue.
assert_eq "  ... the filed issue's own ref names the repo-scoped item" "1" \
  "$(grep -cF 'ref: pager-reader:landing-never-armed:o/r' "$WORKDIR/last-issue-body")"

# A dedup hit (the same repo scope, already open) refreshes the existing
# issue's title/body to the newer evidence instead of leaving it stale.
: > "$GH_CALLS_FILE"
STUB_GH_LIST_BY_LABEL=(["pw::type:tech-debt"]='[{"number": 701,
  "url": "https://github.com/reader/repo/issues/701",
  "body": "ref: pager-reader:landing-never-armed:o/r", "stateReason": null}]')
STUB_GH_VIEW_TITLE="Pager: landing-never-armed fired (an older evidence string)"
outcome="$(pager_remedy_landing_never_armed landing-never-armed "$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... a same-repo-scope dedup hit reuses the issue (no new create)" "0" \
  "$(grep -c '^issue create' "$GH_CALLS_FILE")"
# ... found by a search narrowed to the bare `pager-reader:<key>` prefix, the
# full reference staying the body-contains needle: a query carrying a second
# colon matches nothing on GitHub at all (`_pager_search_term`, lib/pager.sh).
assert_eq "  ... searched on the bare key prefix, never the scoped reference" "1" \
  "$(grep -cF -- '--search pager-reader:landing-never-armed --limit' "$GH_CALLS_FILE")"
assert_eq "  ... and refreshes its title to the current evidence" "1" \
  "$(grep -cF "issue edit 701 -R reader/repo --title Pager: landing-never-armed fired ($(jq -r '.evidence' <<<"$verdict"))" "$GH_CALLS_FILE")"
STUB_GH_LIST_BY_LABEL=()
STUB_GH_VIEW_TITLE=""

lna_log_armed="$WORKDIR/landing-never-armed-armed.jsonl"
write_log "$lna_log_armed" \
  "$(landing_ev "$(rel -500000)" landing-refused o/r "unknown:could not establish o/r#1's changed-file list")" \
  "$(landing_ev "$(rel -300000)" landing-armed o/r)"
assert_eq "a landing-armed event inside the window: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_never_armed "[]" "$lna_log_armed")")"
# The arming is the second declared type: dropped from the declaration, the
# reduction would fire where the whole fixture does not.
assert_reduced_verdict_eq landing-never-armed "[]" "$lna_log_armed"

PAGER_EVAL_REPOS_JSON_SAVE="$PAGER_EVAL_REPOS_JSON"
PAGER_EVAL_REPOS_JSON=""
assert_eq "no PAGER_EVAL_REPOS_JSON configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_never_armed "[]" "$lna_log")")"
PAGER_EVAL_REPOS_JSON="$PAGER_EVAL_REPOS_JSON_SAVE"
PAGER_EVAL_LANDING_ARMED_WITHIN_DAYS=""
assert_eq "no PAGER_EVAL_LANDING_ARMED_WITHIN_DAYS configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_never_armed "[]" "$lna_log")")"
PAGER_EVAL_LANDING_ARMED_WITHIN_DAYS=7

# issue #1992: histogram and the "#718 signature" attribution both read each
# event's own `class` field, never a `(.reason | split(":")[0])` parse — the
# TD-PPagop-26082502 defect this was mis-replicating. A `class` of
# `autonomy-level` carries a REASON with no colon at all
# (`landing_autonomy_refusal_reason`'s own plain sentence), which the old
# reason-parse would have grouped as the entire sentence rather than the
# real class.
lna_log_class="$WORKDIR/landing-never-armed-class.jsonl"
write_log "$lna_log_class" \
  "$(landing_ev "$(rel -500000)" landing-refused o/r \
      "merge_autonomy effective level is agent-approves, not agent-merges-routine or agent-merges-all" \
      "autonomy-level")"
verdict="$(pager_eval_landing_never_armed "[]" "$lna_log_class")"
assert_eq "a colon-less reason still groups under its own class field" "1" \
  "$(grep -c 'autonomy-level: 1' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... never as the raw sentence (the pre-#1992 bug)" "0" \
  "$(grep -c 'merge_autonomy effective level' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... and a deterministic class alone still fires (no blanket exclusion — issue #1992 rejected #1352's broader proposal)" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... without the #718 attribution, since the histogram carries no 'unknown'" "0" \
  "$(grep -c '#718 signature' <<<"$(jq -r '.evidence' <<<"$verdict")")"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_REPO="reader/repo"
pager_remedy_landing_never_armed landing-never-armed "$(jq -r '.evidence' <<<"$verdict")" >/dev/null
assert_eq "  ... so the remedy's own issue body drops the #718 sentence too (the #1352 complaint)" "0" \
  "$(grep -c 'This is the #718 signature' "$WORKDIR/last-issue-body")"

# issue #1992: a protected-path-cooloff refusal (lib/landing.sh gate 4.5)
# still inside its own cool-off window is discounted — the Landing Gate is
# waiting exactly as configured, not stuck.
cooloff_reason() {  # cooloff_reason APPROVED_REL_SECONDS HOURS
  printf 'ineligible:protected-path cool-off has %sh remaining (approved %s, landing_cool_off_hours=%s)' \
    "0.1" "$(rel "$1")" "$2"
}
lna_log_cooloff_open="$WORKDIR/landing-never-armed-cooloff-open.jsonl"
write_log "$lna_log_cooloff_open" \
  "$(landing_ev "$(rel -300)" landing-refused o/r "$(cooloff_reason -3600 24)" "protected-path-cooloff")"
assert_eq "a live cool-off refusal, still inside its own window: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_never_armed "[]" "$lna_log_cooloff_open")")"

lna_log_cooloff_elapsed="$WORKDIR/landing-never-armed-cooloff-elapsed.jsonl"
write_log "$lna_log_cooloff_elapsed" \
  "$(landing_ev "$(rel -300)" landing-refused o/r "$(cooloff_reason -100000 24)" "protected-path-cooloff")"
assert_eq "the same class, but its own window has since elapsed (refusals outlasted it): fires" "true" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_never_armed "[]" "$lna_log_cooloff_elapsed")")"

# issue #1992 (the owner's 2026-10-15 amendment): a cool-off refusal logged
# shortly after approval, while its own window was still open, must not fire
# merely because that window has long since elapsed by the time some later
# evaluation runs — the merged-early signature (a PR queued well inside its
# cool-off, with nothing logged since). approved -100000s, a 24h (86400s)
# window ending at -13600s; the refusal itself is logged at -99000s, 1000s
# after approval and well before the window's own end — so it was logged
# while open — even though that window elapsed over three hours before this
# evaluation's own "now" (0s).
lna_log_cooloff_merged_early="$WORKDIR/landing-never-armed-cooloff-merged-early.jsonl"
write_log "$lna_log_cooloff_merged_early" \
  "$(landing_ev "$(rel -99000)" landing-refused o/r "$(cooloff_reason -100000 24)" "protected-path-cooloff")"
assert_eq "logged inside its own window, even though that window has since elapsed by evaluation time: does not fire" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_landing_never_armed "[]" "$lna_log_cooloff_merged_early")")"

lna_log_cooloff_mixed="$WORKDIR/landing-never-armed-cooloff-mixed.jsonl"
write_log "$lna_log_cooloff_mixed" \
  "$(landing_ev "$(rel -300)" landing-refused o/r "$(cooloff_reason -3600 24)" "protected-path-cooloff")" \
  "$(landing_ev "$(rel -300)" landing-refused o/r \
      "touches a protected path at agent-merges-all but the approving engagement did not run at the critical tier (tier: empty)" \
      "protected-path-tier")"
assert_eq "an open cool-off alongside a different (non-cooloff) refusal: fires — 'or another gate refuses'" \
  "true" "$(jq -r '.firing' <<<"$(pager_eval_landing_never_armed "[]" "$lna_log_cooloff_mixed")")"

# --- landing-refused-unknown (agent-ops#1280) -------------------------------

refused_ev() {  # refused_ev TS REASON [CLASS]
  # CLASS defaults to REASON's own text before its first colon, same
  # fallback as landing_ev above — pass it explicitly for a REASON with no
  # colon (issue #1992).
  local reason="$2" class="${3:-}"
  [[ -n "$class" ]] || class="${reason%%:*}"
  jq -nc --arg ts "$1" --arg reason "$reason" --arg class "$class" \
    '{ts: $ts, node: "n1", cycle: "c1", event: "landing-refused", repo: "o/r", reason: $reason, class: $class}'
}

lru_log="$WORKDIR/landing-refused-unknown.jsonl"
{
  for i in 1 2 3 4 5 6; do refused_ev "$(rel -300)" "unknown:could not establish o/r#$i's changed-file list"; done
  for i in 1 2 3 4; do refused_ev "$(rel -300)" "ineligible:complexity high"; done
} > "$lru_log"
verdict="$(pager_eval_landing_refused_unknown "[]" "$lru_log")"
assert_eq "6 of 10 landing-refused events are class unknown (>= half, >= 5): fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the count" "1" "$(grep -c '6 of 10' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq landing-refused-unknown "[]" "$lru_log"

# issue #1992: the "unknown" count reads each event's own `class` field —
# a REASON with no colon (so a `split(":")[0]` parse would read the whole
# sentence, never matching the literal string "unknown") still counts
# correctly when `class` says so explicitly.
lru_log_colonless="$WORKDIR/landing-refused-unknown-colonless.jsonl"
{
  for i in 1 2 3 4 5 6; do refused_ev "$(rel -300)" "could not even attempt the live read for o/r#$i" "unknown"; done
  for i in 1 2 3 4; do refused_ev "$(rel -300)" "ineligible:complexity high"; done
} > "$lru_log_colonless"
assert_eq "a colon-less reason with class \"unknown\" still counts as unknown" "true" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_refused_unknown "[]" "$lru_log_colonless")")"

: > "$GH_CALLS_FILE"
PAGER_REMEDY_REPO="reader/repo"
outcome="$(pager_remedy_landing_refused_unknown landing-refused-unknown "$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "the remedy reports what it filed" "1" "$(grep -c 'reader/repo#701' <<<"$outcome")"
assert_eq "  ... labelled pw::type:tech-debt" "1" \
  "$(grep '^issue create' "$GH_CALLS_FILE" | grep -c 'pw::type:tech-debt')"

lru_log_below_floor="$WORKDIR/landing-refused-unknown-floor.jsonl"
{
  for i in 1 2 3 4; do refused_ev "$(rel -300)" "unknown:could not establish o/r#$i's changed-file list"; done
  for i in 1 2; do refused_ev "$(rel -300)" "ineligible:complexity high"; done
} > "$lru_log_below_floor"
assert_eq "4 of 6 are unknown (>= half, but below the 5-event floor): does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_refused_unknown "[]" "$lru_log_below_floor")")"

lru_log_below_half="$WORKDIR/landing-refused-unknown-half.jsonl"
{
  for i in 1 2 3 4 5; do refused_ev "$(rel -300)" "unknown:could not establish o/r#$i's changed-file list"; done
  for i in 1 2 3 4 5 6; do refused_ev "$(rel -300)" "ineligible:complexity high"; done
} > "$lru_log_below_half"
assert_eq "5 of 11 are unknown (above the floor, but below half): does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_refused_unknown "[]" "$lru_log_below_half")")"

lru_log_old="$WORKDIR/landing-refused-unknown-old.jsonl"
{
  for i in 1 2 3 4 5 6; do refused_ev "$(rel -176000)" "unknown:could not establish o/r#$i's changed-file list"; done
} > "$lru_log_old"
assert_eq "the same shape, but outside the trailing 24h: does not fire" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_landing_refused_unknown "[]" "$lru_log_old")")"

# --- pr-unreviewed (agent-ops#1280) -----------------------------------------

pr_row() {  # pr_row NUMBER URL IS_DRAFT REVIEW_DECISION CREATED_AT HEAD
  jq -nc --argjson n "$1" --arg u "$2" --argjson d "$3" --arg rd "$4" --arg c "$5" --arg h "$6" \
    '{number: $n, url: $u, isDraft: $d, reviewDecision: $rd, createdAt: $c, headRefOid: $h}'
}
pr_created_old="2020-01-01T00:00:00Z"
pr_created_recent="$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)"

# #10 ready, no standing review, never touched: a candidate. #11 is a
# draft. #12 already carries a standing (APPROVED) decision. #13 is younger
# than the engage cutoff. #14 carries an approver-unreviewed-engaged event
# shaped exactly like this invariant's own pipeline-act remedy's write
# (`result: "unavailable-no-engage"`) — agent-ops#1351: that result never
# reached a verdict, is never a real review, so it does NOT disqualify #14;
# #14 is a candidate too, right alongside #10. #15/#16/#17 are each
# excluded by one of the three disqualifying union-log events below, one
# apiece — #17's is a real sweep engagement that reached a verdict it could
# not post (`result: "unposted"`, lib/approver.sh:2166/agent-ops#988), the
# scoped case the review on this pull request added.
STUB_GH_PR_LIST_BY_REPO=(
  [o/r]="$(jq -sc '.' <<PR_ROWS
$(pr_row 10 "https://github.com/o/r/pull/10" false ""         "$pr_created_old"    "sha10")
$(pr_row 11 "https://github.com/o/r/pull/11" true  ""         "$pr_created_old"    "sha11")
$(pr_row 12 "https://github.com/o/r/pull/12" false "APPROVED" "$pr_created_old"    "sha12")
$(pr_row 13 "https://github.com/o/r/pull/13" false ""         "$pr_created_recent" "sha13")
$(pr_row 14 "https://github.com/o/r/pull/14" false ""         "$pr_created_old"    "sha14")
$(pr_row 15 "https://github.com/o/r/pull/15" false ""         "$pr_created_old"    "sha15")
$(pr_row 16 "https://github.com/o/r/pull/16" false ""         "$pr_created_old"    "sha16")
$(pr_row 17 "https://github.com/o/r/pull/17" false ""         "$pr_created_old"    "sha17")
PR_ROWS
)"
)

pru_log="$WORKDIR/pr-unreviewed.jsonl"
write_log "$pru_log" \
  "$(jq -nc '{ts:"2026-01-01T00:00:00Z", node:"n1", cycle:"c1", event:"approver-unreviewed-engaged",
    pr_url:"https://github.com/o/r/pull/14", repo:"o/r", head:"sha14", result:"unavailable-no-engage"}')" \
  "$(jq -nc '{ts:"2026-01-01T00:00:00Z", node:"n1", cycle:"c1", event:"approver-verdict",
    pr_url:"https://github.com/o/r/pull/15", repo:"o/r", verdict:"changes-requested"}')" \
  "$(jq -nc '{ts:"2026-01-01T00:00:00Z", node:"n1", cycle:"c1", event:"warning",
    pr_url:"https://github.com/o/r/pull/16",
    detail:"could not read the Approver App'\''s own login — no App review was posted"}')" \
  "$(jq -nc '{ts:"2026-01-01T00:00:00Z", node:"n2", cycle:"c2", event:"approver-unreviewed-engaged",
    pr_url:"https://github.com/o/r/pull/17", repo:"o/r", head:"sha17", result:"unposted"}')"

PAGER_EVAL_REPOS_JSON='[{"slug":"o/r"}]'
PAGER_EVAL_PR_LABEL="autonomous-agent"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS=2
verdict="$(pager_eval_pr_unreviewed "[]" "$pru_log")"
assert_eq "a ready pull request with no standing review and no engagement history at all: fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names #10" "1" "$(grep -c 'o/r#10' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... the draft (#11) is excluded" "0" "$(grep -c 'o/r#11' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... the already-decided review (#12) is excluded" "0" "$(grep -c 'o/r#12' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... the too-young pull request (#13) is excluded" "0" "$(grep -c 'o/r#13' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... agent-ops#1351: the already-engaged pull request (#14) is NOT excluded — its own old approver-unreviewed-engaged event (unavailable-no-engage) is not a real review" "1" \
  "$(grep -c 'o/r#14' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... the already-verdicted pull request (#15) is excluded" "0" "$(grep -c 'o/r#15' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... the already-warned pull request (#16) is excluded" "0" "$(grep -c 'o/r#16' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... the pull request whose real engagement reached a verdict it could not post (#17, result unposted) is excluded" "0" \
  "$(grep -c 'o/r#17' <<<"$(jq -r '.evidence' <<<"$verdict")")"
# All three declared types are what exclude #15, #16 and #17: one dropped
# from the declaration, and the reduction would name a pull request the
# whole fixture does not.
assert_reduced_verdict_eq pr-unreviewed "[]" "$pru_log"

pager_remedy_pr="$WORKDIR/pager-remedy-pr.jsonl"
: > "$pager_remedy_pr"
PAGER_REMEDY_LOG_FILE="$pager_remedy_pr"
PAGER_REMEDY_UNION_LOG_FILE="$pru_log"
PAGER_REMEDY_NODE="n1"
PAGER_REMEDY_CYCLE="c9"
outcome="$(pager_remedy_pr_unreviewed pr-unreviewed "irrelevant, re-derived live")"
# agent-ops#1351: #14 is enqueued too, right alongside #10 — its own old
# approver-unreviewed-engaged event in $pru_log did not disqualify it as a
# candidate, so the remedy re-derives and re-engages it exactly like #10.
assert_eq "the remedy enqueues both remaining candidates (#10 and #14)" \
  "enqueued 2 ready pull request(s) into requirement 46's own retry/escalate memory (approver-unreviewed-engaged, result: unavailable-no-engage)" \
  "$outcome"
assert_eq "  ... logging a fresh approver-unreviewed-engaged event for #10" "1" \
  "$(grep -c '\"pr_url\":\"https://github.com/o/r/pull/10\"' "$pager_remedy_pr")"
assert_eq "  ... and a fresh one for #14" "1" \
  "$(grep -c '\"pr_url\":\"https://github.com/o/r/pull/14\"' "$pager_remedy_pr")"
assert_eq "  ... but none for #17 (agent-ops#988: already disqualified, never re-engaged from here)" "0" \
  "$(grep -c '\"pr_url\":\"https://github.com/o/r/pull/17\"' "$pager_remedy_pr")"
# agent-ops#3019: this framework can never attempt a real engagement (no
# clone, no model credential), so it is always unavailable-no-engage, never
# the unavailable-killed a model process that actually started could be.
assert_eq "  ... both results unavailable-no-engage, never claiming a real review was posted" "2" \
  "$(grep -c '\"result\":\"unavailable-no-engage\"' "$pager_remedy_pr")"

# agent-ops#1351's own fixture: the page must survive its own remedy. Feed
# the remedy's freshly-logged approver-unreviewed-engaged event for #10
# back in as if it were the next cycle's union log, and confirm #10 still
# fires — the self-clearing bug this invariant exists to fix would instead
# have this event erase #10 from the very next evaluation's candidate set,
# auto-retiring the page while #10 stayed exactly as unreviewed.
pru_log_after_remedy="$WORKDIR/pr-unreviewed-after-remedy.jsonl"
cat "$pru_log" "$pager_remedy_pr" > "$pru_log_after_remedy"
verdict="$(pager_eval_pr_unreviewed "[]" "$pru_log_after_remedy")"
assert_eq "agent-ops#1351: #10 still fires after the remedy logs its own approver-unreviewed-engaged event for it" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence still names #10" "1" "$(grep -c 'o/r#10' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... and still names #14" "1" "$(grep -c 'o/r#14' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq pr-unreviewed "[]" "$pru_log_after_remedy"

# issue #1366: an empty cutoff here disables the *entire* pr-unreviewed
# invariant just as silently. _pager_pr_unreviewed_candidates's own upstream
# regex (`^[0-9]+([.][0-9]+)?$`) already turns away a non-numeric value like
# "2h" before it ever reaches this guard, so a value big enough to overflow
# jq's own strftime is used instead — schema-legal (digits only, no
# `maximum` in config.schema.json), but still empties the cutoff the same
# way.
pr_unreviewed_warn_log="$WORKDIR/pr-unreviewed-warn.jsonl"
: > "$pr_unreviewed_warn_log"
PAGER_REMEDY_LOG_FILE="$pr_unreviewed_warn_log"
PAGER_REMEDY_NODE="n1"
PAGER_REMEDY_CYCLE="c9"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS="99999999999999999999"
verdict="$(pager_eval_pr_unreviewed "[]" "$pru_log")"
assert_eq "a cutoff so large jq's own strftime overflows still fails safe: never fires" \
  "false" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... but logs a warning naming the actual config key" "1" \
  "$(grep -c '\"key\":\"approver_unreviewed_engage_after_hours\"' "$pr_unreviewed_warn_log")"
assert_eq "  ... and the raw value that failed to produce a cutoff" "1" \
  "$(grep -c '\"value\":\"99999999999999999999\"' "$pr_unreviewed_warn_log")"
assert_eq "  ... and the function it fired from" "1" \
  "$(grep -c '\"fn\":\"_pager_ready_pr_candidates\"' "$pr_unreviewed_warn_log")"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS=2

# issue #1403: a schema-illegal cutoff ("2h") never reaches
# _pager_ready_pr_candidates's own strftime-overflow warning above at all —
# _pager_pr_unreviewed_candidates's own regex guard turns it away first. That
# guard must warn for itself, in the same payload shape, naming its own fn.
pr_unreviewed_illegal_warn_log="$WORKDIR/pr-unreviewed-illegal-warn.jsonl"
: > "$pr_unreviewed_illegal_warn_log"
PAGER_REMEDY_LOG_FILE="$pr_unreviewed_illegal_warn_log"
PAGER_REMEDY_NODE="n1"
PAGER_REMEDY_CYCLE="c9"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS="2h"
verdict="$(pager_eval_pr_unreviewed "[]" "$pru_log")"
assert_eq "a schema-illegal cutoff (2h) still fails safe: never fires" \
  "false" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... but logs a warning naming the actual config key" "1" \
  "$(grep -c '\"key\":\"approver_unreviewed_engage_after_hours\"' "$pr_unreviewed_illegal_warn_log")"
assert_eq "  ... and the raw value that failed the regex" "1" \
  "$(grep -c '\"value\":\"2h\"' "$pr_unreviewed_illegal_warn_log")"
assert_eq "  ... and the function it fired from" "1" \
  "$(grep -c '\"fn\":\"_pager_pr_unreviewed_candidates\"' "$pr_unreviewed_illegal_warn_log")"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS=2

PAGER_EVAL_REPOS_JSON=""
assert_eq "no PAGER_EVAL_REPOS_JSON configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_pr_unreviewed "[]" "$pru_log")")"
PAGER_EVAL_REPOS_JSON='[{"slug":"o/r"}]'
PAGER_EVAL_PR_LABEL=""
assert_eq "no PAGER_EVAL_PR_LABEL configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_pr_unreviewed "[]" "$pru_log")")"
PAGER_EVAL_PR_LABEL="autonomous-agent"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS=""
assert_eq "no PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_pr_unreviewed "[]" "$pru_log")")"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS=2

# issue #1353: a fractional engage cutoff is schema-legal (type: number), but
# GNU date's relative parser this used to rely on rejects "1.5 hours ago"
# outright, which failed the cutoff closed and would have made this
# invariant a silent no-op right alongside the sweep it exists to watch.
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS="1.5"
verdict="$(pager_eval_pr_unreviewed "[]" "$pru_log")"
assert_eq "a fractional engage cutoff (1.5h) still fires for the same stale candidate" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... naming #10" "1" "$(grep -c 'o/r#10' <<<"$(jq -r '.evidence' <<<"$verdict")")"
PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS=2

# --- approver-liveness-stale (issue #3138 rule 5) ---------------------------
# Complementary to pr-unreviewed immediately above: a pull request whose
# Approver engagement history is stale, not absent, while the Approver is
# demonstrably still alive elsewhere — the gap that kept pr-unreviewed from
# ever firing for agent-ops#3137/#3034's own six pull requests, each
# carrying an old approver-unreviewed-engaged event rather than none at all.

STUB_GH_PR_LIST_BY_REPO=(
  [o/r]="$(jq -sc '.' <<PR_ROWS
$(pr_row 30 "https://github.com/o/r/pull/30" false "" "$pr_created_old" "sha30")
$(pr_row 31 "https://github.com/o/r/pull/31" false "" "$pr_created_old" "sha31")
$(pr_row 32 "https://github.com/o/r/pull/32" false "" "$pr_created_old" "sha32")
$(pr_row 33 "https://github.com/o/r/pull/33" false "" "$pr_created_old" "sha33")
PR_ROWS
)"
)

als_stale_ts="$(date -u -d '10 days ago' +%Y-%m-%dT%H:%M:%SZ)"
als_recent_ts="$(date -u -d '1 day ago' +%Y-%m-%dT%H:%M:%SZ)"

# #30: stale (10d-old engagement, past a 3-day window) while #31's own fresh
# verdict proves the Approver alive elsewhere — fires, naming #30 alone.
# #32: never engaged at all — pr-unreviewed's own candidate, not this one.
# #33: engaged, but recently — not stale yet.
als_log="$WORKDIR/approver-liveness-stale.jsonl"
write_log "$als_log" \
  "$(jq -nc --arg ts "$als_stale_ts" '{ts: $ts, node:"n1", cycle:"c1", event:"approver-unreviewed-engaged",
    pr_url:"https://github.com/o/r/pull/30", repo:"o/r", head:"sha30", result:"unavailable-killed"}')" \
  "$(jq -nc --arg ts "$als_recent_ts" '{ts: $ts, node:"n1", cycle:"c1", event:"approver-verdict",
    pr_url:"https://github.com/o/r/pull/31", repo:"o/r", verdict:"changes-requested"}')" \
  "$(jq -nc --arg ts "$als_recent_ts" '{ts: $ts, node:"n1", cycle:"c1", event:"approver-unreviewed-engaged",
    pr_url:"https://github.com/o/r/pull/33", repo:"o/r", head:"sha33", result:"unavailable-killed"}')"

PAGER_EVAL_REPOS_JSON='[{"slug":"o/r"}]'
PAGER_EVAL_PR_LABEL="autonomous-agent"
PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS=3
verdict="$(pager_eval_approver_liveness_stale "[]" "$als_log")"
assert_eq "a stale engagement while the Approver engaged elsewhere: fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names exactly #30" "1" "$(grep -c 'o/r#30' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... never the untouched pull request (#32, pr-unreviewed's own)" "0" \
  "$(grep -c 'o/r#32' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... never the recently-engaged one (#33)" "0" \
  "$(grep -c 'o/r#33' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_reduced_verdict_eq approver-liveness-stale "[]" "$als_log"

als_remedy_log="$WORKDIR/approver-liveness-stale-remedy.jsonl"
: > "$als_remedy_log"
PAGER_REMEDY_LOG_FILE="$als_remedy_log"
PAGER_REMEDY_UNION_LOG_FILE="$als_log"
PAGER_REMEDY_NODE="n1"
PAGER_REMEDY_CYCLE="c9"
outcome="$(pager_remedy_approver_liveness_stale approver-liveness-stale "irrelevant, re-derived live")"
assert_eq "the remedy enqueues exactly the one stale candidate" \
  "enqueued 1 stale pull request(s) into requirement 46's own retry/escalate memory (approver-unreviewed-engaged, result: unavailable-no-engage)" \
  "$outcome"
assert_eq "  ... logging a fresh approver-unreviewed-engaged event for #30, carrying its head" "1" \
  "$(grep -c '\"pr_url\":\"https://github.com/o/r/pull/30\".*\"head\":\"sha30\"' "$als_remedy_log")"
assert_eq "  ... result unavailable-no-engage" "1" \
  "$(grep -c '\"result\":\"unavailable-no-engage\"' "$als_remedy_log")"

# No pull request shows any matching event inside the window at all: a total
# outage reads as "say nothing new", never as proof that any one pull
# request in particular is the stale one.
als_dark_log="$WORKDIR/approver-liveness-stale-dark.jsonl"
write_log "$als_dark_log" \
  "$(jq -nc --arg ts "$als_stale_ts" '{ts: $ts, node:"n1", cycle:"c1", event:"approver-unreviewed-engaged",
    pr_url:"https://github.com/o/r/pull/30", repo:"o/r", head:"sha30", result:"unavailable-killed"}')"
assert_eq "no Approver activity inside the window anywhere: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_approver_liveness_stale "[]" "$als_dark_log")")"

PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS=0
als_warn_log="$WORKDIR/approver-liveness-stale-warn.jsonl"
: > "$als_warn_log"
PAGER_REMEDY_LOG_FILE="$als_warn_log"
PAGER_REMEDY_NODE="n1"
PAGER_REMEDY_CYCLE="c9"
assert_eq "a non-positive staleness window (0, the documented disable) never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_approver_liveness_stale "[]" "$als_log")")"
assert_eq "  ... and logs a warning naming the actual config key" "1" \
  "$(grep -c '\"key\":\"pager_approver_liveness_stale_days\"' "$als_warn_log")"
PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS="2h"
assert_eq "a schema-illegal staleness window (2h) never fires either" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_approver_liveness_stale "[]" "$als_log")")"
PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS=3

PAGER_EVAL_REPOS_JSON=""
assert_eq "no PAGER_EVAL_REPOS_JSON configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_approver_liveness_stale "[]" "$als_log")")"
PAGER_EVAL_REPOS_JSON='[{"slug":"o/r"}]'
PAGER_EVAL_PR_LABEL=""
assert_eq "no PAGER_EVAL_PR_LABEL configured: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_approver_liveness_stale "[]" "$als_log")")"
PAGER_EVAL_PR_LABEL="autonomous-agent"

# --- void-extract-nearing-arg-max-cap (agent-ops#1641, agent-ops#1647) -----

voidcap_log="$WORKDIR/void-extract-nearing-arg-max-cap.jsonl"
write_log "$voidcap_log" \
  "$(jq -nc --arg ts "$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, node: "n1", cycle: "c1", event: "warning",
     detail: "void extract is 102907 bytes across 135 entries after retirement — approaching the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days and whether requirements 34k/34l are actioning items"}')"
verdict="$(pager_eval_void_extract_nearing_arg_max_cap "[]" "$voidcap_log")"
assert_eq "a void-extract warning within the trailing 24h: fires" "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence is the warning's own detail verbatim" \
  "void extract is 102907 bytes across 135 entries after retirement — approaching the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days and whether requirements 34k/34l are actioning items" \
  "$(jq -r '.evidence' <<<"$verdict")"
assert_eq "  ... nodes names the node that logged it, for the dashboard's node-card badge" \
  '["n1"]' "$(jq -c '.nodes' <<<"$verdict")"
assert_reduced_verdict_eq void-extract-nearing-arg-max-cap "[]" "$voidcap_log"

voidcap_old_log="$WORKDIR/void-extract-nearing-arg-max-cap-old.jsonl"
write_log "$voidcap_old_log" \
  "$(jq -nc --arg ts "$(date -u -d '30 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, node: "n1", cycle: "c0", event: "warning",
     detail: "void extract is 103000 bytes across 136 entries after retirement — approaching the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days and whether requirements 34k/34l are actioning items"}')"
assert_eq "a void-extract warning past the trailing 24h window: does not fire (self-clears)" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_void_extract_nearing_arg_max_cap "[]" "$voidcap_old_log")")"

voidcap_other_log="$WORKDIR/void-extract-nearing-arg-max-cap-other.jsonl"
write_log "$voidcap_other_log" \
  "$(jq -nc --arg ts "$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, node: "n1", cycle: "c1", event: "warning", detail: "an unrelated warning"}')"
assert_eq "an unrelated warning never fires this invariant" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_void_extract_nearing_arg_max_cap "[]" "$voidcap_other_log")")"

voidcap_empty_log="$WORKDIR/void-extract-nearing-arg-max-cap-empty.jsonl"
: > "$voidcap_empty_log"
assert_eq "no warnings at all: never fires" "false" \
  "$(jq -r '.firing' <<<"$(pager_eval_void_extract_nearing_arg_max_cap "[]" "$voidcap_empty_log")")"

# agent-ops#3089: the warning escalates from "approaching" to "exceeded"
# once the extract is actually past the 131072-byte cap, not merely nearing
# it — the invariant above must still match (and still fire on) that wording.
voidcap_exceeded_log="$WORKDIR/void-extract-nearing-arg-max-cap-exceeded.jsonl"
write_log "$voidcap_exceeded_log" \
  "$(jq -nc --arg ts "$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, node: "n1", cycle: "c1", event: "warning",
     detail: "void extract is 144213 bytes across 160 entries after retirement — exceeded the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days and whether requirements 34k/34l are actioning items"}')"
verdict="$(pager_eval_void_extract_nearing_arg_max_cap "[]" "$voidcap_exceeded_log")"
assert_eq "a void-extract warning past the cap itself (not just nearing it): still fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence reports the escalated \"exceeded\" wording verbatim" \
  "void extract is 144213 bytes across 160 entries after retirement — exceeded the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days and whether requirements 34k/34l are actioning items" \
  "$(jq -r '.evidence' <<<"$verdict")"

# --- void-retirement-stalled (agent-ops#3047) -------------------------------
#
# The size invariant above watches the symptom alone; this one watches the
# mechanism (void-retired events) *while* the symptom is visible, so every
# fixture here carries a recent size warning too — exactly the shape #3047's
# own incident had (the warning kept firing unchanged while void-retired fell
# silent for roughly eight weeks). Spanning timestamps days apart, rather
# than a single tick's state, is deliberate: the fact this invariant reads is
# a trailing-window silence, which a single-moment fixture cannot exercise
# (the Refiner's own pitfall, agent-ops#3047's refinement comment).

PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS=48

voidstall_log="$WORKDIR/void-retirement-stalled.jsonl"
write_log "$voidstall_log" \
  "$(jq -nc --arg ts "$(date -u -d '20 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, node: "n1", cycle: "c1", event: "warning",
     detail: "void extract is 120000 bytes across 140 entries after retirement — approaching the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days"}')" \
  "$(jq -nc --arg ts "$(date -u -d '100 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, repo: "o/r", item: "42", event: "void-retired"}')"
verdict="$(pager_eval_void_retirement_stalled "[]" "$voidstall_log")"
assert_eq "a recent size warning with the last void-retired 100h old (> 48h stall): fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence names the stall threshold and the size warning's own detail" \
  "1" "$(grep -c 'pager_void_retirement_stall_hours' <<<"$(jq -r '.evidence' <<<"$verdict")")"
assert_eq "  ... nodes names the node that logged the size warning" \
  '["n1"]' "$(jq -c '.nodes' <<<"$verdict")"
assert_reduced_verdict_eq void-retirement-stalled "[]" "$voidstall_log"

voidstall_never_log="$WORKDIR/void-retirement-stalled-never.jsonl"
write_log "$voidstall_never_log" \
  "$(jq -nc --arg ts "$(date -u -d '20 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, node: "n1", cycle: "c1", event: "warning",
     detail: "void extract is 120000 bytes across 140 entries after retirement — approaching the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days"}')"
verdict="$(pager_eval_void_retirement_stalled "[]" "$voidstall_never_log")"
assert_eq "a recent size warning with no void-retired event ever logged: fires" \
  "true" "$(jq -r '.firing' <<<"$verdict")"
assert_eq "  ... evidence says so explicitly" \
  "1" "$(grep -c 'ever been logged' <<<"$(jq -r '.evidence' <<<"$verdict")")"

voidstall_healthy_log="$WORKDIR/void-retirement-stalled-healthy.jsonl"
write_log "$voidstall_healthy_log" \
  "$(jq -nc --arg ts "$(date -u -d '20 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, node: "n1", cycle: "c1", event: "warning",
     detail: "void extract is 120000 bytes across 140 entries after retirement — approaching the 131072-byte MAX_ARG_STRLEN cap; check void_retire_after_days"}')" \
  "$(jq -nc --arg ts "$(date -u -d '10 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, repo: "o/r", item: "42", event: "void-retired"}')"
assert_eq "a recent size warning with a recent void-retired (< 48h): does not fire — retirement is keeping up" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_void_retirement_stalled "[]" "$voidstall_healthy_log")")"

voidstall_nowarning_log="$WORKDIR/void-retirement-stalled-nowarning.jsonl"
write_log "$voidstall_nowarning_log" \
  "$(jq -nc --arg ts "$(date -u -d '100 hours ago' +%Y-%m-%dT%H:%M:%SZ)" '
    {ts: $ts, repo: "o/r", item: "42", event: "void-retired"}')"
assert_eq "no size warning at all, even with a stale void-retired: never fires — nothing to watch" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_void_retirement_stalled "[]" "$voidstall_nowarning_log")")"

PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS=""
assert_eq "an unconfigured stall threshold: never fires, even on the stalled fixture above" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_void_retirement_stalled "[]" "$voidstall_log")")"

# `0` and a non-numeric value are the other two spellings of "not configured"
# the invariant's own header and `config.schema.json` both promise, and they
# take different code paths from the empty one above: `0` passes the numeric
# shape test and is rejected by the `> 0` comparison after it, while a
# non-numeric value is rejected by the shape test itself. Pinned separately
# because an installation that has deliberately switched this invariant off
# with `pager_void_retirement_stall_hours: 0` must not be paged by it, and
# because `0` is the one value the arithmetic below it could otherwise read
# as "a threshold of no hours at all", which every stalled fixture would
# exceed.
PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS=0
assert_eq "a stall threshold of 0: never fires — that is how an operator switches this invariant off" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_void_retirement_stalled "[]" "$voidstall_log")")"

PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS="forty-eight"
assert_eq "a non-numeric stall threshold: never fires" \
  "false" "$(jq -r '.firing' <<<"$(pager_eval_void_retirement_stalled "[]" "$voidstall_log")")"
PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS=""

printf '\n'
if (( failures )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
