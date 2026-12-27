#!/usr/bin/env bash
#
# lib/lane.sh — lane_effective_open: the one open/closed rule D4/D30 define
# for a credit-mix lane, shared by `stage_lane_draw` (lib/stage-run.sh, issue
# #2241) and `lib/mix.sh`'s own status report (issue #2244), so the
# launcher's actual draw and what an operator is told is open can never
# drift apart from one another (requirement 34a) — two readings of the same
# lanes object that disagreed would mean `--status` describing a lane as
# closed that the next launch draws from, or the reverse.
#
# A standalone file, not folded into either caller, because neither may
# assume the other has already been sourced in this process:
# `lib/stage-run.sh` self-sources this exactly as it already self-sources
# `lib/substrate-claude-code.sh`/`lib/substrate-grok-build.sh` (so a caller
# that sources only lib/stage-run.sh — every test in test/stage-run.test.sh
# that predates model-id.sh being loaded included — still resolves a draw),
# and `lib/mix.sh` self-sources it too (so `scripts/node-health.sh`, which
# stays free of lib/stage-run.sh's heavier dependencies by design, still
# resolves a lane's state for its own `--metrics` field).

set -uo pipefail

# lane_effective_open LANES_JSON LANE PRESENT_API PRESENT_SUBSCRIPTION [SUBSTRATE]
# True (exit 0) iff LANE ("api" or "subscription") is open under D4/D30's
# rule: present, and either explicitly `enabled: true` in LANES_JSON, or
# `enabled` unset/null and LANE is the one SUBSTRATE's own CLI would use
# unaided. That "one the CLI would use unaided" lane is substrate-specific,
# not universal (issue #2246's review): Claude Code prefers a key over a
# login (`api` whenever it is present, `subscription` only when it is
# present and `api` is not — `substrate_claude_code_exec`'s own precedence),
# and Grok's is the mirror image (`subscription` whenever it is present,
# `api` only when it is present and `subscription` is not —
# `substrate_grok_build_exec`'s own header). SUBSTRATE omitted or unrecognized
# (every caller that predates #2246, and any future substrate this file does
# not yet know) falls back to the Claude Code reading, D4's own original
# rule from before any second substrate existed. `enabled: false` always
# closes a lane outright, present or not, regardless of substrate.
lane_effective_open() {
  local lanes_json="$1" lane="$2" present_api="${3:-0}" present_sub="${4:-0}" substrate="${5:-}"
  local enabled present preferred
  enabled="$(jq -r --arg l "$lane" '.[$l].enabled' <<<"$lanes_json" 2>/dev/null)"
  case "$lane" in
    api) present="$present_api" ;;
    subscription) present="$present_sub" ;;
    *) return 1 ;;
  esac
  case "$enabled" in
    true) (( present )) ;;
    false) return 1 ;;
    *)
      case "$substrate" in
        grok-build) preferred=subscription ;;
        *) preferred=api ;;
      esac
      if [[ "$lane" == "$preferred" ]]; then
        (( present ))
      else
        case "$lane" in
          api) (( present_api && ! present_sub )) ;;
          subscription) (( present_sub && ! present_api )) ;;
        esac
      fi
      ;;
  esac
}
