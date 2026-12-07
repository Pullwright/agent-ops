#!/usr/bin/env bash
#
# test/void-close-sweep.test.sh — regression test for agent-ops#3047's own
# zero-actions warning: the act-on-void sweep call site in
# lib/candidate-gather.sh (requirement 34k) wraps `scripts/close-void-
# github-items.sh` in `timeout 120 ... || true`, deliberately, per
# requirement 4g's own reasoning (the void extract travels on stdin, never
# argv, because an --argjson delivery of it once silently failed closed on
# 2026-08-12). That same `|| true` means a sweep that crashes outright and
# one that genuinely had nothing to do for N candidates both read back as
# zero output lines — indistinguishable, which is exactly how the sweep's
# 2026-10-12 stall went eight weeks unnoticed (issue #3047). This test
# covers the warning this block now logs instead, naming the candidate count,
# whenever a repo is handed one or more candidates and the sweep produces no
# `void-object-closed`/`warning` action for any of them.
#
# The block is lifted verbatim out of lib/candidate-gather.sh, the way
# test/void-retire-wiring.test.sh and test/backpressure-wiring.test.sh lift
# theirs, so the assertions are about the shipped code rather than a copy of
# its logic. `scripts/close-void-github-items.sh` itself is stubbed out
# (STUB_MODE below) — this test is about the call site's own bookkeeping,
# never about that script's own GitHub-closing logic, which
# test/close-void-github-items.test.sh already covers.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/void-close-sweep.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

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

extract_block() {
  local start_re="$1" end_re="$2" file="$3"
  BLOCK_START_RE="$start_re" BLOCK_END_RE="$end_re" awk '
    $0 ~ ENVIRON["BLOCK_START_RE"] { on = 1 }
    on                             { print }
    on && $0 ~ ENVIRON["BLOCK_END_RE"] { exit }
  ' "$file"
}

sweep_block="$(extract_block '^  while IFS= read -r vslug; do' \
  "^  done < <\\(jq -r '\\[\\.\\[\\]\\.repo\\]" "$SCRIPT_DIR/lib/candidate-gather.sh")"
if [[ -z "$sweep_block" ]]; then
  echo "FAIL - could not extract the act-on-void sweep block from lib/candidate-gather.sh — has it moved?" >&2
  exit 1
fi
if ! grep -q 'close-void-github-items.sh' <<<"$sweep_block"; then
  echo "FAIL - extracted block does not reference close-void-github-items.sh — the anchors matched the wrong text" >&2
  exit 1
fi

# A stub standing in for scripts/close-void-github-items.sh: never the real
# script, which does its own GitHub calls and has its own dedicated test.
# STUB_MODE picks its behaviour; the real script's own contract (one JSON
# action per line on stdout) is all this cares about reproducing.
stub_bin="$tmp_dir/scripts"
mkdir -p "$stub_bin"
cat > "$stub_bin/close-void-github-items.sh" <<'STUB'
#!/usr/bin/env bash
case "${STUB_MODE:-echo}" in
  silent)
    # Candidates arrived, nothing came back — the exact shape a crash with
    # no output, or a `|| true`-swallowed non-zero exit, leaves behind.
    cat >/dev/null
    exit 0
    ;;
  crash)
    cat >/dev/null
    exit 1
    ;;
  echo)
    cat | jq -c '.[] | {action: "closed", item, number: null}'
    ;;
  ineligible)
    # Every candidate is one the real sweep will never action on any cycle —
    # an unrecognised `stage`, or a `-conflict-`/`-dequeued-`/
    # `-landing-refusal-` shape. The real script reports each as `ineligible`
    # (agent-ops#3047) precisely so this case does not read as a stall.
    cat | jq -c '.[] | {action: "ineligible", item, reason: "not-a-closable-shape"}'
    ;;
esac
STUB
chmod +x "$stub_bin/close-void-github-items.sh"

run_sweep_block() {  # run_sweep_block CANDIDATES_JSON STUB_MODE -> this cycle's own log.jsonl, printed
  local candidates_json="$1" stub_mode="$2" cycle_dir="$tmp_dir/cycle-$RANDOM" log_file harness="$tmp_dir/sweep-harness.sh"
  mkdir -p "$cycle_dir"
  log_file="$cycle_dir/log.jsonl"
  : > "$log_file"
  {
    printf '%s\n' 'set -uo pipefail'
    printf '. %q\n' "$SCRIPT_DIR/lib/log-event.sh"
    printf 'log_event() { log_event_append %q cycle test-cycle test-node "$@"; }\n' "$log_file"
    printf 'guard_warn() { :; }\n'
    printf 'SCRIPT_DIR=%q\n' "$tmp_dir"
    printf 'node_name=test-node\n'
    printf 'cycle_id=test-cycle\n'
    printf 'cycle_dir=%q\n' "$cycle_dir"
    printf 'void_close_candidates_json=%q\n' "$candidates_json"
    printf 'export STUB_MODE=%q\n' "$stub_mode"
    printf '%s\n' "$sweep_block"
  } > "$harness"
  bash "$harness" 2>/dev/null
  cat "$log_file"
}

one_candidate='[{"repo":"o/r","item":"42","detail":"d","evidence":"e","stage":"item-void"}]'
two_candidates='[{"repo":"o/r","item":"42","detail":"d","evidence":"e","stage":"item-void"},
                 {"repo":"o/r","item":"43","detail":"d2","evidence":"e2","stage":"item-void"}]'

# --- The healthy path: candidates in, actions out — no new warning. ---------

out="$(run_sweep_block "$one_candidate" echo)"
assert_eq "a sweep that closes its one candidate: logs void-object-closed" \
  "1" "$(jq -s '[.[] | select(.event == "void-object-closed")] | length' <<<"$out")"
assert_eq "  ... and never the new zero-actions warning" \
  "0" "$(jq -s '[.[] | select(.event == "warning" and (.detail // "" | contains("produced zero actions")))] | length' <<<"$out")"

# --- The exact #3047 shape: candidates in, nothing comes back. --------------

out="$(run_sweep_block "$one_candidate" silent)"
assert_eq "a sweep that produces no output for its one candidate: logs the new warning" \
  "1" "$(jq -s '[.[] | select(.event == "warning" and (.detail // "" | contains("produced zero actions")))] | length' <<<"$out")"
assert_eq "  ... naming the repo" \
  "1" "$(grep -c 'act-on-void sweep (o/r)' <<<"$(jq -r 'select(.event == "warning") | .detail' <<<"$out")")"
assert_eq "  ... and the candidate count" \
  "1" "$(grep -c 'received 1 candidate' <<<"$(jq -r 'select(.event == "warning") | .detail' <<<"$out")")"
assert_eq "  ... and no void-object-closed, since nothing was actually closed" \
  "0" "$(jq -s '[.[] | select(.event == "void-object-closed")] | length' <<<"$out")"

out="$(run_sweep_block "$two_candidates" silent)"
assert_eq "two candidates, zero actions: the warning names the count 2" \
  "1" "$(grep -c 'received 2 candidate' <<<"$(jq -r 'select(.event == "warning") | .detail' <<<"$out")")"

# --- A hard crash (non-zero exit, no output) reads identically: ------------
# the whole point of this block, since `|| true` discards the exit code
# either way (requirement 4g) — the warning fires on the output alone.

out="$(run_sweep_block "$one_candidate" crash)"
assert_eq "a sweep that crashes outright (non-zero exit, no output): logs the same warning" \
  "1" "$(jq -s '[.[] | select(.event == "warning" and (.detail // "" | contains("produced zero actions")))] | length' <<<"$out")"

# --- The false positive this must not produce: candidates the sweep will ---
# never action on any cycle. A `-conflict-`/`-dequeued-`/`-landing-refusal-`
# shape, or a void written by a stage the sweep does not recognise, stays in
# the candidate set for as long as it stays unretired — requirement 34n only
# retires the first two on a liveness signal plus `void_retire_after_days`,
# and the third never — so a repo whose residue is entirely such shapes is a
# *healthy* sweep with nothing to do, on every cycle for weeks. Warning about
# it would make the #3047 signal fire in the ordinary steady state, which is
# exactly what it exists to distinguish from.

out="$(run_sweep_block "$two_candidates" ineligible)"
assert_eq "candidates the sweep reports as ineligible: no zero-actions warning" \
  "0" "$(jq -s '[.[] | select(.event == "warning" and (.detail // "" | contains("produced zero actions")))] | length' <<<"$out")"
assert_eq "  ... and nothing is logged for an ineligible action either" "" "$out"

# --- No candidates at all: the repo never appears in the outer loop, so ----
# there is nothing to warn about — this is "nothing to do", not a stall.

out="$(run_sweep_block '[]' silent)"
assert_eq "no candidates at all: no warning, and no void-object-closed" \
  "" "$out"

printf '\n'
if (( failures )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
