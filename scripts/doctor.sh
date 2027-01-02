#!/usr/bin/env bash
#
# doctor.sh — check an installation end to end, before it runs a cycle.
#
# Everything this system needs to work sits in three places: the
# configuration, the toolchain around it, and the GitHub access it is granted.
# Each fails differently and none of them fails clearly. A misconfigured key is
# silent by construction — an unread key is a default nobody chose; a missing
# tool surfaces an hour later as a stage that died mid-cycle, after the work
# was already claimed; a token missing a scope shows up as an empty work
# source, which looks exactly like a repository with no work in it. The checks
# below are chosen for that: each one is a failure that otherwise costs a
# cycle, or a night, to notice.
#
# Read-only, with two exceptions it declares: it creates the state and
# workspace directories the configuration already names, because being able to
# create them is the thing being checked, and it renders a trial crontab into
# a `mktemp -d` it removes afterwards, to prove the template and the schedule
# in the config actually produce one. Every GitHub call is a GET. Safe to run
# against a live node at any time, including while a cycle holds the lock.
#
# Three verdicts, and a fourth for what it could not reach:
#
#   fail — the pipeline will not work, or will work on something other than
#          what the configuration says. Exit status 1.
#   warn — it will work, but something here will surprise the operator later.
#   skip — the check needs something unavailable right now (the network, an
#          authenticated `gh`, a usable `claude` credential), so it is
#          neither passed nor failed.
#
# Run it after editing config.json, on a new node before its first cycle, and
# whenever a cycle does something the configuration does not explain:
#
#   scripts/doctor.sh                 # this installation
#   scripts/doctor.sh --offline       # everything but GitHub access and the two Claude checks
#   scripts/doctor.sh --unattended    # the full GitHub section, none of the model spend
#   scripts/doctor.sh --config PATH   # a config not yet deployed
#
# --unattended is what deploy/docker/crontab.tmpl's own hourly line runs,
# unprompted: the GitHub section (issue_priority_options_complete above all —
# agent-ops#543) is the one place configuration drift shows up only against a
# live repository, so an operator who never happens to run this by hand would
# otherwise never see it. Skips only the two checks --offline also skips for
# being network-gated, but for a different reason (see usage()); the GitHub
# section itself stays in full, since every call there is a GET. When it
# reaches the end of a run it writes state_dir/.doctor-status.json for
# scripts/publish-dashboard.sh to surface — the one write this mode adds to
# the "read-only, with two exceptions" rule above.
#
# Exit: 0 clean (warnings and skips included) · 1 at least one failure ·
#       2 the arguments or the config file itself were unusable.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/scratch.sh
source "$SCRIPT_DIR/lib/scratch.sh"
# This run's scratch directory (lib/scratch.sh, implementation-pipeline-spec
# requirement 2.5), entered before any other library is sourced so that
# lib/issue-priority.sh's cache directory, made as that file is sourced, and
# every later `mktemp` lie inside it. The trap below is replaced once that
# library is sourced, by one that releases both.
SCRATCH_DIR=""
trap scratch_release EXIT
scratch_enter doctor || exit 1

# shellcheck source=lib/config-schema.sh
source "$SCRIPT_DIR/lib/config-schema.sh"
# shellcheck source=lib/review-context.sh
source "$SCRIPT_DIR/lib/review-context.sh"
# shellcheck source=lib/model-id.sh
source "$SCRIPT_DIR/lib/model-id.sh"
# shellcheck source=lib/substrate-claude-code.sh
source "$SCRIPT_DIR/lib/substrate-claude-code.sh"
# shellcheck source=lib/labels.sh
source "$SCRIPT_DIR/lib/labels.sh"
# shellcheck source=lib/fleet.sh
source "$SCRIPT_DIR/lib/fleet.sh"
# shellcheck source=lib/version.sh
source "$SCRIPT_DIR/lib/version.sh"
# shellcheck source=lib/stage-budget.sh
source "$SCRIPT_DIR/lib/stage-budget.sh"
# shellcheck source=lib/toggle.sh
source "$SCRIPT_DIR/lib/toggle.sh"
# shellcheck source=lib/merge-budget.sh
source "$SCRIPT_DIR/lib/merge-budget.sh"
# shellcheck source=lib/merge-autonomy.sh
source "$SCRIPT_DIR/lib/merge-autonomy.sh"
# shellcheck source=lib/escalation-autonomy.sh
source "$SCRIPT_DIR/lib/escalation-autonomy.sh"
# shellcheck source=lib/preview-config.sh
source "$SCRIPT_DIR/lib/preview-config.sh"
# shellcheck source=lib/merge-queue.sh
source "$SCRIPT_DIR/lib/merge-queue.sh"
# shellcheck source=lib/approver-token.sh
source "$SCRIPT_DIR/lib/approver-token.sh"
# shellcheck source=lib/author-token.sh
source "$SCRIPT_DIR/lib/author-token.sh"
# shellcheck source=lib/issue-priority.sh
source "$SCRIPT_DIR/lib/issue-priority.sh"
# shellcheck source=lib/disk-space.sh
source "$SCRIPT_DIR/lib/disk-space.sh"
# shellcheck source=lib/memory.sh
source "$SCRIPT_DIR/lib/memory.sh"
# shellcheck source=lib/token-expiry.sh
source "$SCRIPT_DIR/lib/token-expiry.sh"
# shellcheck source=lib/stage-boundary.sh
source "$SCRIPT_DIR/lib/stage-boundary.sh"
# shellcheck source=lib/subscription-login-expiry.sh
source "$SCRIPT_DIR/lib/subscription-login-expiry.sh"
# shellcheck source=lib/host-facts.sh
source "$SCRIPT_DIR/lib/host-facts.sh"
# shellcheck source=lib/host-budget.sh
source "$SCRIPT_DIR/lib/host-budget.sh"
# shellcheck source=lib/resource-usage.sh
source "$SCRIPT_DIR/lib/resource-usage.sh"
# shellcheck source=lib/notify.sh
# `notify_resolve_webhook_url` and `notify_webhook_url_env_or_empty`, to
# resolve notify_webhook_url the same way agent-cycle.sh and
# scripts/publish-dashboard.sh do (issue #1279, issue #991), for this file's
# own alias warning and egress reachability check below.
source "$SCRIPT_DIR/lib/notify.sh"
# doctor.sh has no other trap and exits from several points below (bad
# arguments, an unusable config, the ordinary end of a clean pass) — a single
# EXIT trap, armed as soon as the library that owns the cache directory is
# sourced, is what makes every one of those paths remove it (issue #510) and,
# after it, release the scratch directory entered above.
trap 'issue_priority_cache_cleanup; scratch_release' EXIT

usage() {
  cat >&2 <<'USAGE'
usage: doctor.sh [--config PATH] [--offline] [--unattended] [--quiet]

Check this installation end to end: the configuration against
config.schema.json, the toolchain the pipelines need, the directories they
write to, the rendered crontab, the GitHub access they are granted, the
Claude credentials the stages run as, and whether a stage's event stream
really flushes as it runs on this node.

  --config PATH  Check this file instead of the repository's config.json.
  --offline      Skip every check that needs the network (GitHub access, the
                 Claude credentials, the stream-flushing probe); report them
                 skipped. The probe is the one check here that spends: a
                 single call to the cheapest configured model.
  --unattended   For a scheduled, unprompted pass (deploy/docker/crontab.tmpl's
                 hourly line): run the Configuration section and the whole
                 GitHub section — every call there is a GET, so none of it
                 costs anything a schedule shouldn't spend — but skip the two
                 checks that do spend: the Claude-credentials check and the
                 stream-flushing probe (a model call). Each is reported
                 skipped with its own reason, distinct from --offline's.
                 Also writes state_dir/.doctor-status.json, which
                 scripts/publish-dashboard.sh reads to surface this run's
                 warnings and failures. --offline already implies these two
                 skips; combining the flags adds nothing.
  --quiet        Print only warnings, failures and the summary.

Exit 0 clean, 1 at least one failure, 2 unusable arguments or config.
USAGE
}

config_file="$SCRIPT_DIR/config.json"
schema_file="$SCRIPT_DIR/config.schema.json"
offline=0
unattended=0
quiet=0
while (($#)); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --config)
      [[ $# -ge 2 ]] || { echo "doctor: --config needs a path" >&2; exit 2; }
      config_file="$2"; shift 2 ;;
    --offline) offline=1; shift ;;
    --unattended) unattended=1; shift ;;
    --quiet) quiet=1; shift ;;
    *) echo "doctor: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

fails=0
warns=0
skips=0
pending_section=""
# Every warn()/fail() message, in the order printed — kept only so
# --unattended's end-of-run write (write_unattended_status, defined beside
# the Summary section below) can hand scripts/publish-dashboard.sh something
# structured rather than reparsing this script's own text output.
fail_msgs=()
warn_msgs=()
# Set by the GitHub section's PAT-expiry check (agent-ops#694)
# when the header is present and parseable; read by write_unattended_status
# below. Declared here, ahead of that check, so a run that never reaches or
# never sets them (--offline, gh unauthenticated, an installation token or
# other credential GitHub states no expiry for) still has both bound under
# `set -u`.
token_expiry_expires_at=""
token_expiry_days_remaining=""
# Set by the Claude section's subscription-login-expiry check (agent-ops#2943)
# when the credential file is readable and carries a parseable deadline; read
# by write_unattended_status below. Declared here for the same reason as the
# pair above: a run that never reaches or never sets them (--offline, the
# subscription lane absent, a credential file this node cannot cross the
# stage boundary to read) still has both bound under `set -u`.
subscription_login_expires_at=""
subscription_login_days_remaining=""

# A section heading is held back until something under it prints, so --quiet
# never leaves a heading with nothing beneath it.
section() { pending_section="$1"; }
show_section() {
  [[ -n "$pending_section" ]] || return 0
  printf '\n%s\n' "$pending_section"
  pending_section=""
}
ok()   { ((quiet)) || { show_section; printf '  [ ok ] %s\n' "$1"; }; }
warn() { warns=$((warns + 1)); warn_msgs+=("$1"); show_section; printf '  [warn] %s\n' "$1"; }
fail() { fails=$((fails + 1)); fail_msgs+=("$1"); show_section; printf '  [fail] %s\n' "$1"; }
skip() { skips=$((skips + 1)); ((quiet)) || { show_section; printf '  [skip] %s\n' "$1"; }; }

# --- Configuration ---

section "Configuration ($config_file)"

if [[ ! -r "$config_file" ]]; then
  show_section
  printf '  [fail] cannot read %s\n' "$config_file"
  printf '\nUnusable configuration — nothing further can be checked.\n'
  exit 2
fi
if ! jq -e . "$config_file" >/dev/null 2>&1; then
  show_section
  printf '  [fail] %s is not valid JSON\n' "$config_file"
  jq . "$config_file" 2>&1 | sed 's/^/         /'
  printf '\nUnusable configuration — nothing further can be checked.\n'
  exit 2
fi

# config_defaults (issue #197) is the only place a default is written: every
# key config.schema.json declares a `default` for reads as fully populated
# below. It performs no validation of its own — a config that fails the
# schema gate below still merges cleanly, which is what lets every check past
# that point keep running against something rather than stopping at the first
# fault. Its stderr is discarded because the one thing that silences it is an
# unreadable schema, and that is the very condition the schema check below
# reports as a `warn` in this command's own vocabulary; letting jq's raw
# diagnostic out here would print it ahead of the report and outside it.
DEFAULTED_CONFIG="$(config_defaults "$config_file" "$schema_file" 2>/dev/null)"
cfg() { jq -r "$1" <<<"$DEFAULTED_CONFIG"; }
cfg_json() { jq -c "$1" <<<"$DEFAULTED_CONFIG"; }

# The provider seam (requirement 1a, issue #2131): loaded here, ahead of
# every other check below, since the "Models" section's own resolution
# checks need to see any provider config.json's `providers` configures
# beyond the implicit `anthropic` — the same startup position agent-cycle.sh
# and review-cycle.sh both load it at.
providers_load "$(cfg_json '.providers')"

# The model-tier override seam (issue #2465): config's own `model_tiers`
# merges over lib/model-id.sh's shipped MODEL_TIER_RANK, the same startup
# position providers_load is loaded at above — ahead of the "Models"
# section's own tier-ladder and floor checks below, which must see the
# merged table. Its own stderr is discarded: the "Model tiers" report
# inside that section (below) resolves and reports each key again for this
# command's own fail/ok vocabulary, and would otherwise duplicate the same
# message raw.
model_tiers_load "$(cfg_json '.model_tiers')" 2>/dev/null || true

# repository_review.repos, each resolved against repository_review.defaults
# (issue #342) — the same lib/config-schema.sh helper review-cycle.sh
# uses, so the two scripts cannot resolve the same repository two different
# ways. `[]` when repository_review is absent or malformed.
repository_review_repos_json="$(config_repository_review_repos "$DEFAULTED_CONFIG")"

schema_errors="$(config_schema_errors "$config_file" "$schema_file")"
case "$?" in
  0) ok "matches config.schema.json" ;;
  1) while IFS= read -r line; do fail "$line"; done <<<"$schema_errors" ;;
  *) warn "$schema_errors — the schema check did not run" ;;
esac

# agent-ops#592 (D7): project_review is accepted as a deprecated alias for
# repository_review while the fleet rolls onto an image containing the
# rename — a `warn`, not a `fail`, since the alias still works (config_defaults
# folds it into repository_review). Read against the raw file, not
# DEFAULTED_CONFIG: config_defaults's own fold would make repository_review
# non-null even when the operator never wrote it, which is exactly the
# ambiguity this check exists to resolve. Both-set is not reported again here
# — the schema check above already fails it, naming both keys.
repository_review_raw_has="$(jq -e '.repository_review != null' "$config_file" >/dev/null 2>&1 && echo 1 || echo 0)"
project_review_raw_has="$(jq -e '.project_review != null' "$config_file" >/dev/null 2>&1 && echo 1 || echo 0)"
if [[ "$project_review_raw_has" == "1" && "$repository_review_raw_has" == "0" ]]; then
  warn "project_review is set — it is accepted as a deprecated alias for repository_review while any node in the fleet still runs an image without this rename; rename it once every node reports an image containing repository_review (config.schema.json's repository_review key states the removal condition)"
elif [[ "$repository_review_raw_has" == "1" && "$project_review_raw_has" == "0" ]]; then
  ok "repository_review is set (no deprecated project_review alias in use)"
fi

# issue #567: a key whose `x-docs.value` documents a specific installation's
# choice — differing from that key's own schema `default` — is itself a claim
# nothing had ever checked against the live config. `refiner_model` documented
# as `claude-haiku-4-5-20251001` while the key had never once been set in
# config.json (it silently ran the empty-string default — the stage off — for
# eight days) is exactly this failure, and it looked like a healthy install:
# every unrefined item still fell through to the ordinary Enabler path.
doc_value_mismatches="$(config_documented_value_mismatches "$DEFAULTED_CONFIG" "$schema_file")"
if [[ -n "$doc_value_mismatches" ]]; then
  while IFS=$'\t' read -r dvm_key dvm_doc dvm_resolved; do
    [[ -n "$dvm_key" ]] || continue
    warn "$dvm_key is documented (docs/reference/configuration.md/docs/spec/implementation/README.md) as $dvm_doc but resolves to $dvm_resolved from $config_file — the documentation describes an installation that does not exist"
  done <<<"$doc_value_mismatches"
else
  ok "every documented installation value (x-docs.value differing from its own default) matches config.json"
fi

# issue #1279: escalation_webhook_url is accepted as an alias for
# notify_webhook_url for one release — a `warn`, not a `fail`, since the
# alias still works; it exists so the rename is visible rather than silently
# indefinite. notify_webhook_url_resolved is used again below, by the Egress
# section's own reachability probe.
notify_webhook_url_raw="$(cfg '.notify_webhook_url')"
escalation_webhook_url_raw="$(cfg '.escalation_webhook_url')"
if [[ -n "$escalation_webhook_url_raw" ]]; then
  if [[ -n "$notify_webhook_url_raw" ]]; then
    warn "escalation_webhook_url is set but ignored — notify_webhook_url is also set and always wins; remove the old key"
  else
    warn "escalation_webhook_url is set — it is accepted as a deprecated alias for notify_webhook_url this release; rename it before the alias is removed"
  fi
elif [[ -n "$notify_webhook_url_raw" ]]; then
  ok "notify_webhook_url is set (no deprecated escalation_webhook_url alias in use)"
fi

# issue #991 (TD-PPagop-26082516): NOTIFY_WEBHOOK_URL is this channel's
# non-public, per-node source, read from the environment the same way
# PULLWRIGHT_APPROVER_APP_ID is above — but here the config-file value is not
# wrong to differ from it (that is the whole point: config.json can stay
# empty while the environment carries the secret), so a mismatch is a `warn`
# about the still-public copy, never a `fail` about divergence. A malformed
# value is the one thing worth failing on: agent-cycle.sh and
# scripts/publish-dashboard.sh both reject it at read time and fall back as
# if it were unset, but a node that never runs a cycle before this check
# would otherwise not learn that until an escalation needed the channel.
notify_webhook_url_env="${NOTIFY_WEBHOOK_URL:-}"
if [[ -n "$notify_webhook_url_env" && ! "$notify_webhook_url_env" =~ ^https:// ]]; then
  fail "NOTIFY_WEBHOOK_URL is set but is not an https:// URL — agent-cycle.sh and scripts/publish-dashboard.sh both reject it and fall back to config.json's own notify_webhook_url/escalation_webhook_url, exactly as config.schema.json's pattern rejects a non-https value there"
elif [[ -n "$notify_webhook_url_env" && ( -n "$notify_webhook_url_raw" || -n "$escalation_webhook_url_raw" ) ]]; then
  # Either tracked key counts, not just the current one: the exposure this
  # warns about is a live URL sitting in a public file, and the deprecated
  # alias is exactly as public as its replacement. Naming the key(s) actually
  # set is what makes the advice actionable.
  if [[ -n "$notify_webhook_url_raw" && -n "$escalation_webhook_url_raw" ]]; then
    notify_webhook_url_tracked="notify_webhook_url and escalation_webhook_url are"
  elif [[ -n "$notify_webhook_url_raw" ]]; then
    notify_webhook_url_tracked="notify_webhook_url is"
  else
    notify_webhook_url_tracked="escalation_webhook_url is"
  fi
  warn "NOTIFY_WEBHOOK_URL is set and wins, but $notify_webhook_url_tracked also set in config.json — config.json is tracked in this public repository, so the value there is still exposed even though it is never used; clear it in config.json and keep the secret in .env only"
elif [[ -n "$notify_webhook_url_env" ]]; then
  ok "NOTIFY_WEBHOOK_URL is set in the environment (config.json's own notify_webhook_url/escalation_webhook_url stay empty, as intended)"
fi
notify_webhook_url_resolved="$(notify_resolve_webhook_url "$notify_webhook_url_raw" "$escalation_webhook_url_raw" \
  "$(notify_webhook_url_env_or_empty "$notify_webhook_url_env")")"

# STATE_SYNC_STREAMS_RETAINED (agent-ops#1826): the per-node form of
# `state_local_streams_retained`, forwarded from `.env` by
# deploy/docker/compose.yaml and read ahead of the key by scripts/state-sync.sh.
# Reported whenever it is set, because config.json is built into the image
# every node runs and a later fleet-wide change to the key silently misses
# every node whose .env overrides it. A value state-sync.sh would ignore is a
# `warn` — the node then keeps the configured count and says so nowhere but a
# push's own output — and so is a value set where no push ever runs.
state_sync_streams_retained_env="${STATE_SYNC_STREAMS_RETAINED:-}"
if [[ -n "$state_sync_streams_retained_env" ]]; then
  state_local_streams_retained_cfg="$(cfg '.state_local_streams_retained')"
  if [[ ! "$state_sync_streams_retained_env" =~ ^[1-9][0-9]{0,8}$ ]]; then
    warn "STATE_SYNC_STREAMS_RETAINED='$state_sync_streams_retained_env' is not a positive integer — scripts/state-sync.sh ignores it and config.json's state_local_streams_retained ($state_local_streams_retained_cfg) governs this node"
  elif [[ -z "$(cfg '.state_repo')" ]]; then
    warn "STATE_SYNC_STREAMS_RETAINED=$state_sync_streams_retained_env is set but state_repo is unset, so no push runs and neither it nor state_local_streams_retained prunes anything on this node (agent-ops#1936)"
  else
    ok "STATE_SYNC_STREAMS_RETAINED=$state_sync_streams_retained_env overrides config.json's state_local_streams_retained ($state_local_streams_retained_cfg) on this node — the derived files of the newest $state_sync_streams_retained_env cycles and the newest $state_sync_streams_retained_env reviews are kept"
  fi
fi

# The rules below are the ones the schema cannot state, because each holds
# between two keys rather than about one. A `fail` here mirrors a startup guard
# in agent-cycle.sh — the cycle would refuse to run; a `warn` is a combination
# that works and then surprises someone.

enabler_model="$(cfg '.enabler_model')"
enabler_assignee="$(cfg '.enabler_assignee')"
if ! config_enabler_assignee_ok "$enabler_model" "$enabler_assignee"; then
  fail "enabler_model is set but enabler_assignee is not — agent-cycle.sh refuses to start rather than raise an escalation that, being unassigned, the pipeline could then select as its own work"
elif [[ -n "$enabler_model" ]]; then
  ok "the Enabler is enabled; its escalations are assigned to @$enabler_assignee"
else
  ok "the Enabler is disabled (enabler_model is empty)"
fi

# Requirement 1c (agent-ops#822, extended by agent-ops#924's decision on
# TD-PPagop-26082704/agent-ops#1003): a source whose refinement_policy
# resolves to "required" is never selected unrefined (prompts/coordinator.md's
# "Per-source refinement policy"), so a source nothing can ever refine leaves
# its items waiting forever — a configuration nobody can act on, the same
# shape as the enabler_assignee pairing just above. Three spellings reach that
# state: an empty refiner_model (refuse), a "required" failed-runs — the one
# source with no candidate array at all (refuse, whatever refiner_model or the
# cap are) — and refiner_max_per_engagement: 0 with refiner_model set, which
# is instead an operator's deliberate, temporary pause of a stage that still
# exists (warn, never refuse; #924's own wording).
refiner_model="$(cfg '.refiner_model')"
refiner_max_per_engagement="$(cfg_int '.refiner_max_per_engagement')"
[[ "$refiner_max_per_engagement" =~ ^[0-9]+$ ]] || refiner_max_per_engagement=5
refinement_policy_json="$(cfg_json '.refinement_policy')"
required_sources_without_refiner="$(config_required_refinement_sources_without_refiner \
  "$refinement_policy_json" "$refiner_model")"
required_failed_runs_source="$(config_required_failed_runs_source "$refinement_policy_json")"
refinement_paused_sources="$(config_refinement_sources_paused_by_cap \
  "$refinement_policy_json" "$refiner_model" "$refiner_max_per_engagement")"
if [[ -n "$required_sources_without_refiner" ]]; then
  fail "refinement_policy requires [$required_sources_without_refiner] but refiner_model is empty — agent-cycle.sh refuses to start rather than let a source's unrefined items wait forever with nothing ever refining one"
fi
if [[ -n "$required_failed_runs_source" ]]; then
  fail "refinement_policy requires failed-runs but that source has no candidate array for the Refiner's own candidate gathering to ever reach — agent-cycle.sh refuses to start rather than let its items wait forever with nothing ever refining one"
fi
if [[ -n "$refinement_paused_sources" ]]; then
  warn "refinement_policy requires [$refinement_paused_sources] but refiner_max_per_engagement is 0 — refiner_engagement_set slices every engagement's candidates to none, so nothing is ever refined; these sources' unrefined items wait, unlabelled, until the cap is raised above 0"
fi
if [[ -z "$required_sources_without_refiner" && -z "$required_failed_runs_source" && -z "$refinement_paused_sources" ]]; then
  ok "every source whose refinement_policy is \"required\" has a Refiner configured to refine it"
fi

# D18 (agent-ops#627, agent-ops#936, PR #1389): `escalation_autonomy`'s
# `adjudicate-first`, `decide-tactical` and `decide-with-veto` each run one
# extra Enabler engagement per escalation —
# a refinement disagreement only for the first, any `escalate` verdict for the
# other two — so each is a configuration nobody can act on with the Enabler
# itself disabled, the same pairing check merge_autonomy's own block runs
# against approver_app_id above. Checked against every configured *source* of
# a level, on the same terms as merge_autonomy_sources below: the top-level key
# and each repo's own override, not the level each repo is effectively
# governed by.
escalation_autonomy_sources="$(jq -r '
  [{label: "escalation_autonomy", level: (.escalation_autonomy // "always-escalate")}]
  + [(.repos // [])[] | select(has("escalation_autonomy"))
     | {label: (.slug + "'"'"'s escalation_autonomy override"), level: .escalation_autonomy}]
  | .[] | [.label, .level] | @tsv' <<<"$DEFAULTED_CONFIG" 2>/dev/null || true)"
if [[ -n "$escalation_autonomy_sources" ]]; then
  while IFS=$'\t' read -r ea_label ea_level; do
    [[ -n "$ea_label" ]] || continue
    if [[ ( "$ea_level" == "adjudicate-first" || "$ea_level" == "decide-tactical" \
            || "$ea_level" == "decide-with-veto" ) && -z "$enabler_model" ]]; then
      warn "$ea_label is \"$ea_level\" but enabler_model is empty — the Enabler is disabled, so no escalation is ever raised for that pass to run before"
    else
      ok "$ea_label is \"$ea_level\""
    fi
  done <<<"$escalation_autonomy_sources"
else
  warn "escalation_autonomy could not be resolved from $config_file — the schema check above should already have failed this"
fi

missing_plan_path="$(config_missing_plan_path_repos "$(cfg_json '.repos // []')")"
if [[ -n "$missing_plan_path" ]]; then
  fail "repo(s) [$missing_plan_path] list the implementation-plan source with no implementation_plan_path — agent-cycle.sh refuses to start, since that source has no path of its own outside the config"
else
  ok "every repo listing implementation-plan names its plan document"
fi

# config.schema.json states no uniqueness constraint on repos at all, and a
# uniqueItems there would reject only byte-identical whole entries, so two
# entries sharing a slug but differing elsewhere pass the schema gate —
# and the per-repo resolvers then disagree silently about which entry governs
# (lib/config-schema.sh's config_duplicate_repos_slugs, issue #1570), which is
# why agent-cycle.sh refuses to start on one (issue #1576) — named here so the
# operator reads the same consequence from doctor that the cycle will enforce,
# the way the two guards either side of this one already do.
duplicate_repos_slugs="$(config_duplicate_repos_slugs "$(cfg_json '.repos // []')")"
if [[ -n "$duplicate_repos_slugs" ]]; then
  fail "repos lists [$duplicate_repos_slugs] more than once — agent-cycle.sh refuses to start, since the per-repo resolvers (lib/prompt-overrides.sh, lib/escalation-autonomy.sh, lib/preview-config.sh, agent-cycle.sh's merge_autonomy lookup) cannot tell which entry governs a duplicated slug"
else
  ok "every repos entry names a distinct repository"
fi

# Issue #342's resolution rule assumes exactly one repository_review.repos
# entry per repository; two entries for the same slug leave no way to say
# which one's overrides apply, so review-cycle.sh refuses to start rather
# than silently letting the later entry win (lib/config-schema.sh's
# config_duplicate_repository_review_slugs, docs/spec/review/requirements.md
# requirement R1b).
duplicate_review_slugs="$(config_duplicate_repository_review_slugs "$repository_review_repos_json")"
if [[ -n "$duplicate_review_slugs" ]]; then
  fail "repository_review.repos lists [$duplicate_review_slugs] more than once — review-cycle.sh refuses to start, since issue #342's resolution rule cannot tell which entry's overrides should apply"
else
  ok "every repository_review.repos entry names a distinct repository"
fi

# D18 (docs/reviews/2026-08-14-autonomy-investigation.md §5.3, requirement
# 2.3b): any merge_autonomy level above `human` needs a non-author identity —
# the Approver GitHub App — able to hold review and merge rights, since
# GitHub refuses self-approval and this pipeline authors as its own
# configured owner. At this stage (WI-2) the App itself does not exist yet
# (WI-3/WI-4), so the only fact worth failing on now is the pairing: a level
# configured above human with no approver_app_id recorded is a configuration
# nobody can act on. Checked against every configured *source* of a level —
# the top-level key and each repo's own override — not the level each repo
# is effectively governed by, so an override that quietly inherits an invalid
# top-level value is still caught even where every repo happens to override
# it away today.
approver_app_id="$(cfg '.approver_app_id // ""')"
# D18 WI-5 (agent-ops#408): the Approver stage itself reads `approver_model_default`
# empty as "disabled" and simply skips (no App review, no blocked pull
# request — see lib/approver.sh's own header) rather than failing anything at
# runtime, the same graceful-degrade `enabler_model` empty already gets. But a
# level above `human` configured with no Approver model at all is the same
# nobody-can-act-on-it configuration `approver_app_id`'s own check exists to
# catch, so it is checked here too, at startup, where an operator will
# actually see it — not discovered later as a run of silent warnings.
approver_model_default_cfg="$(cfg '.approver_model_default // ""')"
merge_autonomy_sources="$(jq -r '
  [{label: "merge_autonomy", level: (.merge_autonomy // "human")}]
  + [(.repos // [])[] | select(has("merge_autonomy"))
     | {label: (.slug + "'"'"'s merge_autonomy override"), level: .merge_autonomy}]
  | .[] | [.label, .level] | @tsv' <<<"$DEFAULTED_CONFIG" 2>/dev/null || true)"
ma_above_human=0
if [[ -n "$merge_autonomy_sources" ]]; then
  while IFS=$'\t' read -r ma_label ma_level; do
    [[ -n "$ma_label" ]] || continue
    if [[ "$ma_level" != "human" ]]; then
      ma_above_human=1
    fi
    if [[ "$ma_level" != "human" && -z "$approver_app_id" ]]; then
      fail "$ma_label is \"$ma_level\" with no approver_app_id configured — every level above human needs the Approver identity to hold review and merge rights (D18)"
    elif [[ "$ma_level" != "human" && -z "$approver_model_default_cfg" ]]; then
      fail "$ma_label is \"$ma_level\" with no approver_model_default configured — the Approver stage disables itself when it is empty, so no level above human would ever gain an App review (D18 WI-5)"
    else
      ok "$ma_label is \"$ma_level\""
    fi
  done <<<"$merge_autonomy_sources"
fi

# The token wrapper (lib/approver-token.sh, component 14b) reads
# PULLWRIGHT_APPROVER_APP_ID from the environment; approver_app_id above is
# the operator's declaration in config.json. Nothing else reconciles the two,
# so doctor does. A set env id differing from a set config id is a fail, not
# a warn: the wrapper would mint against an App the configuration does not
# name and this run did not bless, every consumer of the mismatch is silent,
# and "works, minting as the wrong identity" is the outcome D18 exists to
# prevent. A credential absent from this environment is a warn, and only
# while some configured level is above human: the wrapper fails closed (exit
# 2, gate unreadable) and the Approver stage (D18 WI-5, lib/approver.sh)
# simply skips this pull request's App review rather than blocking it — the
# human still merges regardless, so the pipeline still works exactly as it
# did at `human` — but the operator who raised the level is waiting on
# approvals that will never come, which is exactly the surprise-later shape
# a warn is for.
env_app_id="${PULLWRIGHT_APPROVER_APP_ID:-}"
if [[ -n "$env_app_id" && -n "$approver_app_id" && "$env_app_id" != "$approver_app_id" ]]; then
  fail "PULLWRIGHT_APPROVER_APP_ID is \"$env_app_id\" but approver_app_id is \"$approver_app_id\" — the token wrapper mints against the environment's App, not the configured one, and nothing else reports the divergence (D18, component 14b)"
elif [[ -n "$env_app_id" && -z "$approver_app_id" ]]; then
  warn "PULLWRIGHT_APPROVER_APP_ID is set but approver_app_id is empty — the Approver credential is wired into this environment without being declared in config.json, so nothing validates the identity it mints as"
elif [[ -n "$env_app_id" ]]; then
  ok "PULLWRIGHT_APPROVER_APP_ID matches approver_app_id"
fi
if (( ma_above_human )); then
  # shellcheck disable=SC2119 # fleet-wide check, deliberately no owner argument
  if approver_token_credential_present; then
    ok "the Approver's runtime credential is present and its key is readable"
  else
    warn "merge_autonomy is above human but the Approver's runtime credential is not present in this environment — PULLWRIGHT_APPROVER_APP_ID, an installation id (PULLWRIGHT_APPROVER_INSTALLATION_ID, or PULLWRIGHT_APPROVER_INSTALLATION_IDS naming at least one owner) and PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH (readable) must all be set where the cycle runs, or approver_token_get reports the gate unreadable and no approval is ever minted"
  fi
fi

# The forge authoring App's own identity (D18 decision 1, agent-ops#607 Phase
# 2) — unlike the Approver above, it has no config.json declaration to
# reconcile against: nothing in config.json gates on knowing its id ahead of
# time, the same reason GH_TOKEN itself has none. Presence is reported here
# purely so an operator sees which credential this node actually authors
# with; absence never warns or fails — landing this identity with its values
# unset (an owner act, out of this item's scope) is the expected steady
# state until it is provisioned, and the credential seam's degrade path
# (lib/forge-auth.sh's PW_GH_DEGRADE_TOKEN, or GH_TOKEN itself where the
# entrypoint's stash never ran) means the node works exactly as it always has
# either way. The one live
# check — a mint attempt, which does cost a network call — is below, in the
# GitHub section.
author_app_id_env="${PULLWRIGHT_AUTHOR_APP_ID:-}"
author_installation_id_env="${PULLWRIGHT_AUTHOR_INSTALLATION_ID:-}"
author_installation_ids_env="${PULLWRIGHT_AUTHOR_INSTALLATION_IDS:-}"
author_key_path_env="${PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH:-}"
author_any_set=0
[[ -n "$author_app_id_env" || -n "$author_installation_id_env" \
   || -n "$author_installation_ids_env" || -n "$author_key_path_env" ]] \
  && author_any_set=1
# shellcheck disable=SC2119 # "is this identity configured at all", deliberately no owner
if author_token_credential_present; then
  ok "the forge authoring App's runtime credential is present and its key is readable — this node prefers it over GH_TOKEN for authoring (D18 decision 1)"
elif (( author_any_set )); then
  warn "only some of PULLWRIGHT_AUTHOR_APP_ID, an installation id (PULLWRIGHT_AUTHOR_INSTALLATION_ID, or PULLWRIGHT_AUTHOR_INSTALLATION_IDS naming at least one owner) and PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH are set (and/or the key file is unreadable) — a forge authoring App credential needs all of them or none; this node degrades to GH_TOKEN until they are set correctly"
else
  ok "no forge authoring App configured — this node authors via GH_TOKEN (D18 decision 1's degrade path, agent-ops#607)"
fi

# Every distinct owner this node authors into, in one list the per-owner
# checks below both read: `repos[]` (the cycles' own targets), `state_repo`
# (scripts/state-sync.sh's pushes — the reason this check exists at all,
# since re-homing left it on a different organisation from `repos[]`'s
# newest member), `crash_loop_repo` and `pager_repo`. Distinct
# case-insensitively, because the map is matched that way.
author_owner_list="$(jq -r '
  [ (.repos // [])[]?.slug, .state_repo, .crash_loop_repo, .pager_repo ]
  | map(select(type == "string" and . != "") | split("/")[0])
  | map(select(. != ""))
  | unique_by(ascii_downcase)
  | .[]' <<<"$DEFAULTED_CONFIG" 2>/dev/null || true)"

# One App, several installations (the same shape agent-ops#913 gave the
# Approver): a GitHub App installation is per account, so an owner named by
# neither PULLWRIGHT_AUTHOR_INSTALLATION_IDS nor the scalar default resolves
# nowhere, and every authoring call into it degrades to GH_TOKEN — silently,
# at write time, wherever the owner happened to differ. That is a `fail`
# naming the owner and both variables, never a silent skip, and it is made
# here rather than in the GitHub section below because it costs nothing and
# is true offline. Only when a credential is configured at all: absence is
# the expected steady state until an owner provisions the App
# (agent-ops#1083), and is already reported above.
# shellcheck disable=SC2119 # the gate, not a per-owner question — each owner is asked below
if author_token_credential_present && [[ -n "$author_owner_list" ]]; then
  author_owner_gap=0
  while IFS= read -r author_owner; do
    [[ -n "$author_owner" ]] || continue
    if ! author_token_installation_for_owner "$author_owner" >/dev/null 2>&1; then
      fail "no forge authoring App installation is configured for $author_owner — set PULLWRIGHT_AUTHOR_INSTALLATION_IDS (a JSON map naming $author_owner) or PULLWRIGHT_AUTHOR_INSTALLATION_ID as the fleet-wide default (D18 decision 1, agent-ops#913's shape)"
      author_owner_gap=1
    fi
  done <<<"$author_owner_list"
  if (( ! author_owner_gap )); then
    ok "every repository owner this node authors into ($(tr '\n' ' ' <<<"$author_owner_list" | sed 's/ $//')) resolves to a forge authoring App installation"
  fi
fi

# D18 §5.4 (requirement 2.3c): merge_budget_per_day, reported per configured
# source the same way merge_autonomy is above — the top-level key and each
# repo's own override — since the schema alone cannot say whether a value
# looks sane relative to a repository's own trust level.
merge_budget_sources="$(jq -r '
  [{label: "merge_budget_per_day", cap: (.merge_budget_per_day // 8)}]
  + [(.repos // [])[] | select(has("merge_budget_per_day"))
     | {label: (.slug + "'"'"'s merge_budget_per_day override"), cap: .merge_budget_per_day}]
  | .[] | [.label, (.cap | tostring)] | @tsv' <<<"$DEFAULTED_CONFIG" 2>/dev/null || true)"
if [[ -n "$merge_budget_sources" ]]; then
  while IFS=$'\t' read -r mb_label mb_cap; do
    [[ -n "$mb_label" ]] || continue
    ok "$mb_label is $mb_cap$([[ "$mb_cap" == "0" ]] && printf ' (unlimited)')"
  done <<<"$merge_budget_sources"
fi
# A repository whose effective landing rate would be unbounded (cap 0) while
# also trusted at agent-merges-routine or above is worth surfacing: at that
# level the arming step (requirement 8d) may land pull requests itself, and
# an operator is better told the budget will not bound that before it
# happens than after. Judged against the *configured* level, not the
# kill-switch/freeze-adjusted effective one, for the same reason the
# merge_autonomy pairing check above is.
while IFS= read -r mb_slug; do
  [[ -n "$mb_slug" ]] || continue
  mb_level="$(merge_autonomy_configured_level "$DEFAULTED_CONFIG" "$mb_slug")"
  mb_rank="$(merge_autonomy_rank "$mb_level" 2>/dev/null || printf 0)"
  mb_routine_rank="$(merge_autonomy_rank agent-merges-routine)"
  mb_cap="$(merge_budget_effective_cap "$DEFAULTED_CONFIG" "$mb_slug")"
  if (( mb_rank >= mb_routine_rank )) && [[ "$mb_cap" == "0" ]]; then
    warn "$mb_slug's merge_autonomy is \"$mb_level\" with merge_budget_per_day unlimited (0) — no cap will bound its landing rate"
  fi
done < <(cfg '.repos[]?.slug // empty')

# D18 WI-12 (Stage 4, agent-ops#415): landing_cool_off_hours, reported per
# configured source the same way merge_budget_per_day is above — the
# top-level key and each repo's own override.
landing_cool_off_sources="$(jq -r '
  [{label: "landing_cool_off_hours", hours: (.landing_cool_off_hours // 24)}]
  + [(.repos // [])[] | select(has("landing_cool_off_hours"))
     | {label: (.slug + "'"'"'s landing_cool_off_hours override"), hours: .landing_cool_off_hours}]
  | .[] | [.label, (.hours | tostring)] | @tsv' <<<"$DEFAULTED_CONFIG" 2>/dev/null || true)"
if [[ -n "$landing_cool_off_sources" ]]; then
  while IFS=$'\t' read -r lc_label lc_hours; do
    [[ -n "$lc_label" ]] || continue
    ok "$lc_label is ${lc_hours}h$([[ "$lc_hours" == "0" ]] && printf ' (no wait)')"
  done <<<"$landing_cool_off_sources"
fi
# A repository trusted at agent-merges-all with landing_cool_off_hours
# resolved to 0 disables D18 WI-12's own cool-off control entirely — worth
# surfacing before a protected-path pull request lands on the strength of
# the critical-tier control alone, since §7 risk 1's residual risk is
# accepted only with both compensating controls in force. Judged against the
# *configured* level, not the kill-switch/freeze-adjusted effective one, the
# same reason the merge_autonomy pairing check above is.
while IFS= read -r lc_slug; do
  [[ -n "$lc_slug" ]] || continue
  lc_level="$(merge_autonomy_configured_level "$DEFAULTED_CONFIG" "$lc_slug")"
  lc_rank="$(merge_autonomy_rank "$lc_level" 2>/dev/null || printf 0)"
  lc_all_rank="$(merge_autonomy_rank agent-merges-all)"
  lc_hours="$(jq -r --arg slug "$lc_slug" \
    '(.repos // [])[] | select(.slug == $slug) | .landing_cool_off_hours // empty' \
    <<<"$DEFAULTED_CONFIG" 2>/dev/null | head -1)"
  [[ -n "$lc_hours" ]] || lc_hours="$(jq -r '.landing_cool_off_hours // 24' <<<"$DEFAULTED_CONFIG" 2>/dev/null)"
  if (( lc_rank >= lc_all_rank )) && [[ "$lc_hours" == "0" ]]; then
    warn "$lc_slug's merge_autonomy is \"$lc_level\" with landing_cool_off_hours 0 — a protected-path pull request lands the moment its critical-tier Approver review stands, with no fleet-day observation window (D18 WI-12)"
  fi
done < <(cfg '.repos[]?.slug // empty')

# _doctor_protected_paths CONFIG_JSON SLUG
# Resolve merge_autonomy_protected_paths for SLUG the same way
# _landing_protected_paths (lib/landing.sh) resolves it — a repo's own
# repos[] override when it is an array, else the top-level key — but
# reimplemented here rather than sourced, the same isolation
# scripts/detect-classifier-escapes.sh's own reimplementation already
# documents. Unlike lib/landing.sh's own fallback (a hardcoded schema-default
# literal, reachable only when handed a raw, undefaulted config), this one
# falls back to `// []`: CONFIG_JSON is always $DEFAULTED_CONFIG here, which
# config_defaults has already schema-defaulted to agent-ops's own nine paths
# when the operator set neither, so `[]` here would only mean config_defaults
# itself failed to default it. test/detect-classifier-escapes.test.sh pins
# this against _landing_protected_paths over a shared config battery, each
# run through config_defaults first so both sides see the same already-
# defaulted input this function is always actually handed.
_doctor_protected_paths() {
  local config_json="$1" slug="$2" pp_list
  pp_list="$(jq -c --arg slug "$slug" \
    '(.repos // [])[] | select(.slug == $slug) | .merge_autonomy_protected_paths // empty' \
    <<<"$config_json" 2>/dev/null | head -1)"
  if [[ -z "$pp_list" ]] || ! jq -e 'type == "array"' <<<"$pp_list" >/dev/null 2>&1; then
    pp_list="$(jq -c '.merge_autonomy_protected_paths // []' <<<"$config_json" 2>/dev/null)"
  fi
  printf '%s' "$pp_list"
}

# D18 Stage 3 (agent-ops#724, TD-PPagop-26082403): merge_autonomy_protected_paths
# resolved to an empty list disables gate 4 (the protected-path refusal)
# entirely for that repository — _landing_is_protected's any(.[]; …) over []
# is false for every path, so it is the same shape of configured-off
# compensating control as landing_cool_off_hours 0 above, and worth the same
# warning. Judged against the *configured* level, not the kill-switch/
# freeze-adjusted effective one, the same reason the merge_autonomy pairing
# checks above are.
while IFS= read -r pp_slug; do
  [[ -n "$pp_slug" ]] || continue
  pp_level="$(merge_autonomy_configured_level "$DEFAULTED_CONFIG" "$pp_slug")"
  pp_rank="$(merge_autonomy_rank "$pp_level" 2>/dev/null || printf 0)"
  pp_routine_rank="$(merge_autonomy_rank agent-merges-routine)"
  pp_list="$(_doctor_protected_paths "$DEFAULTED_CONFIG" "$pp_slug")"
  pp_count="$(jq 'length' <<<"$pp_list" 2>/dev/null || printf 1)"
  if (( pp_rank >= pp_routine_rank )) && [[ "$pp_count" == "0" ]]; then
    warn "$pp_slug's merge_autonomy is \"$pp_level\" with merge_autonomy_protected_paths empty ([]) — no path can refuse a routine landing there (D18 Stage 3)"
  fi
done < <(cfg '.repos[]?.slug // empty')

# D18 WI-7 (requirement 8d): merge_autonomy_routine_sources names which work
# sources the arming step may land automatically at agent-merges-routine and
# above. An entry naming a source this repository's own `sources` list never
# gathers can never be selected, let alone armed — dead configuration nobody
# would notice until they went looking for why nothing autonomous ever lands
# from it. Checked per repository, against that repository's own effective
# list (its own override, else the top-level key, else the shipped default),
# never fleet-wide: a source missing from one repository's `sources` may be
# present in another's.
#
# The two lists speak deliberately different vocabularies (agent-ops#558):
# `sources` is banded (`issues:high`), the routine list is not (`issues`),
# because a work order's own `source` has lost its band by the time landing
# compares it. A naive set difference would therefore report a correctly
# configured bare `issues` as ungathered — the fix reported as the fault —
# so the routine side is normalised first: `issues` counts as gathered when
# the repository's `sources` carry any `issues:<band>` at all. Every other
# token is identical in both vocabularies and compares unchanged.
while IFS= read -r rs_slug; do
  [[ -n "$rs_slug" ]] || continue
  rs_missing="$(jq -r --arg slug "$rs_slug" '
    ((.repos // [])[] | select(.slug == $slug)) as $r
    | ($r.merge_autonomy_routine_sources // .merge_autonomy_routine_sources
       // ["tech-debt"]) as $routine
    | ($r.sources // []) as $have
    | (if ($have | any(startswith("issues"))) then $have + ["issues"] else $have end) as $have
    | ($routine - $have) | .[]
  ' <<<"$DEFAULTED_CONFIG" 2>/dev/null | paste -sd, - || true)"
  if [[ -n "$rs_missing" ]]; then
    warn "$rs_slug's merge_autonomy_routine_sources names [$rs_missing], which its own sources list never gathers — a routine source this repository never produces can never be selected, let alone armed (D18 WI-7)"
  else
    ok "$rs_slug's merge_autonomy_routine_sources are all sources it actually gathers"
  fi
  # A banded `issues:<band>` token validates clean against the check above —
  # it is typically present in the repository's own `sources` list too — but
  # can still never match a work order: every `issues:<band>` candidate's own
  # `source` collapses to the plain word "issues" the moment it becomes a
  # work order (scripts/gather-issues.sh), before landing_eligible's exact
  # string comparison ever runs (lib/landing.sh's own header). Left
  # unreported, that reads as a clean doctor run and a silent, permanent
  # never-match (#519).
  rs_banded="$(jq -r --arg slug "$rs_slug" '
    ((.repos // [])[] | select(.slug == $slug)) as $r
    | ($r.merge_autonomy_routine_sources // .merge_autonomy_routine_sources
       // ["tech-debt"])
    | map(select(startswith("issues:"))) | .[]
  ' <<<"$DEFAULTED_CONFIG" 2>/dev/null | paste -sd, - || true)"
  if [[ -n "$rs_banded" ]]; then
    warn "$rs_slug's merge_autonomy_routine_sources names [$rs_banded], a banded issues:<band> token — every issues:<band> work order's own source collapses to the plain word \"issues\" before landing_eligible's comparison ever runs (lib/landing.sh's own header), so this entry can never match a work order; list \"issues\" itself if this repository should land issues work routinely (D18 WI-7)"
  fi
done < <(cfg '.repos[]?.slug // empty')

# `preview` (D19 Phase 1, requirement 24a): shape is already schema-enforced
# (config_schema_errors, run ahead of this point), so what is left to check
# here is the one thing the schema cannot — whether the credential a
# "vercel" repo names is actually present on *this* node. Absent is not a
# `fail`: prompts/implementer.md step 4a and prompts/reviewer.md's own check
# both treat a missing bypass secret as this node's own configuration, not a
# defect in any pull request, and never block on it (requirement 24a).
while IFS= read -r pv_slug; do
  [[ -n "$pv_slug" ]] || continue
  pv_json="$(jq -c --arg slug "$pv_slug" \
    '(.repos // [])[] | select(.slug == $slug) | .preview // {"provider":"none"}' \
    <<<"$DEFAULTED_CONFIG" 2>/dev/null)"
  pv_provider="$(jq -r '.provider // "none"' <<<"$pv_json" 2>/dev/null)"
  case "$pv_provider" in
    none)
      ok "$pv_slug has no preview deployment configured — the Implementer's and Reviewer's preview-check step is skipped for it"
      ;;
    vercel)
      pv_bypass_name="$(jq -r '.vercel.bypass_secret_env // "VERCEL_AUTOMATION_BYPASS_SECRET"' <<<"$pv_json" 2>/dev/null)"
      pv_token_name="$(jq -r '.vercel.token_env // "VERCEL_TOKEN"' <<<"$pv_json" 2>/dev/null)"
      # Guarded the same way preview_config_export_vercel_credentials guards its
      # own indirection: the schema `pattern` already rejects a name that isn't a
      # bare shell identifier (reported above by config_schema_errors as a
      # `[fail]`), but that check does not stop this script early, so a bad name
      # can still reach here — `${!name}` on one throws "invalid variable name",
      # a raw shell error that would otherwise escape doctor's [ok]/[warn]/[fail]
      # report instead of degrading into one of its own lines.
      if [[ ! "$pv_bypass_name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        warn "$pv_slug's preview.vercel.bypass_secret_env (\"$pv_bypass_name\") is not a valid environment variable name — see the [fail] above"
      elif [[ -n "${!pv_bypass_name:-}" ]]; then
        ok "$pv_slug's preview.vercel.bypass_secret_env ($pv_bypass_name) is set on this node"
      else
        warn "$pv_slug is configured preview.provider \"vercel\" but $pv_bypass_name is not set on this node — every preview will read as behind Vercel Authentication (exit 2, \"could not check\"); this is a fact about this node, never a reason to block a pull request (requirement 24a)"
      fi
      if [[ "$pv_token_name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [[ -z "${!pv_token_name:-}" ]]; then
        ok "$pv_slug's preview.vercel.token_env ($pv_token_name) is not set — a failed build's log falls back to its inspector URL"
      fi
      ;;
  esac
done < <(cfg '.repos[]?.slug // empty')

# `blocked` excludes an issue from the issues source, so projecting it onto an
# item would leave that item permanently unselectable — a value no issue-side
# label key may take. `blocked:*` is reserved the same way (issue #714): it is
# the reason-label namespace requirement 38b's own `blocked:needs-refinement`
# lives in, so a configured label claiming a name in it would be
# indistinguishable, to anything reading labels for that reason, from the
# Script's own projection.
for key in enabler_escalation_label needs_refinement_label refined_label unvoid_label; do
  key_value="$(cfg ".$key")"
  if [[ "${key_value,,}" == "blocked" || "${key_value,,}" == "blocked:"* ]]; then
    fail "$key is \"$key_value\", which collides with \"blocked\" or the \"blocked:*\" reason-label namespace (requirement 38b) — an item carrying it could never be selected again, or would read as a reason the Script never gave"
  fi
done

# `obsolete` is the other reserved name: lib/void-guard.sh reads it as a
# human's own corroboration for closing a still-open, still-diff-carrying
# draft pull request (requirement 34k), so a configured label carrying that
# name would have a pipeline stage apply the corroboration itself — pr_label
# alone is projected onto every draft the Implementer raises. Case-insensitive,
# as the guard reads labels.
#
# `pw::type:tech-debt` is reserved the same way, for a third reason
# (lib/labels.sh's catalogue header): it is D24's trust anchor for tech debt
# filed as a GitHub issue rather than an in-repo register record — only a
# collaborator with triage rights can apply a label, so an issue's membership
# of the `tech-debt` work band is trustable even though its body stays
# untrusted data. A configured label key pointed at that exact name would
# have the pipeline itself apply the anchor, defeating it.
for key in pr_label enabler_escalation_label needs_refinement_label refined_label unvoid_label; do
  label_name="$(cfg ".$key // \"\"")"
  if [[ "${label_name,,}" == "obsolete" ]]; then
    fail "$key is \"$label_name\" — the obsolete label is a human's own corroboration for closing a draft pull request (requirement 34k), and a stage projecting it as a configured label would corroborate the pipeline's own voids"
  fi
  if [[ "${label_name,,}" == "pw::type:tech-debt" ]]; then
    fail "$key is \"$label_name\" — pw::type:tech-debt is D24's trust anchor for tech debt filed as a GitHub issue, and a stage projecting it as a configured label would apply that anchor itself"
  fi
done

# repository_review's pr_label is resolved per repository (issue #342), so
# every distinct value in force — repository_review.defaults.pr_label, plus any
# repository's own override — is checked here rather than one global key.
while IFS= read -r review_label; do
  [[ -n "$review_label" ]] || continue
  if [[ "${review_label,,}" == "obsolete" ]]; then
    fail "repository_review pr_label is \"$review_label\" — the obsolete label is a human's own corroboration for closing a draft pull request (requirement 34k), and a stage projecting it as a configured label would corroborate the pipeline's own voids"
  fi
  if [[ "${review_label,,}" == "pw::type:tech-debt" ]]; then
    fail "repository_review pr_label is \"$review_label\" — pw::type:tech-debt is D24's trust anchor for tech debt filed as a GitHub issue, and a stage projecting it as a configured label would apply that anchor itself"
  fi
done < <(jq -r '[(.repository_review.defaults.pr_label // ""),
                 ((.repository_review.repos // [])[] | .pr_label // empty)]
                | unique | .[]' <<<"$DEFAULTED_CONFIG" 2>/dev/null)

excluded_count="$(cfg_json '.schedule.excluded_minutes' \
  | jq 'map(select(type == "number" and . >= 0 and . <= 59)) | unique | length')"
if ((excluded_count >= 60)); then
  fail "schedule.excluded_minutes excludes every minute of the hour — deploy/docker/render-crontab.sh has no minute left to choose"
elif ((excluded_count > 0)); then
  ok "schedule.excluded_minutes leaves $((60 - excluded_count)) minute(s) for this node's cycle"
fi

# Checked per configured repository, since repository_review's pr_label is
# resolved per repository (issue #342) and may no longer be the same
# value everywhere.
while IFS=$'\t' read -r review_slug review_label; do
  [[ -n "$review_slug" ]] || continue
  if [[ "$review_label" == "$(cfg '.pr_label // ""')" ]]; then
    warn "$review_slug's repository_review pr_label ($review_label) equals pr_label — its review pull requests would count against max_open_agent_prs and be indistinguishable from implementation ones"
  fi
done < <(jq -r '.[] | [.slug, (.pr_label // "")] | @tsv' <<<"$repository_review_repos_json")

# cycles_retained and state_local_cycles_retained are both resolved by
# config_defaults — derived from the cadence when absent, floored by whatever
# the config sets (requirement 1d) — so both are numbers here whether or not
# config.json mentions them; the `0` is pure arithmetic safety against a
# config that failed validation above and reached here with a non-numeric
# value, not a restatement of either resolved value.
read -r cycles_retained local_retained < <(jq -r '
  def num($v): if ($v | type) == "number" then ($v | floor) else 0 end;
  [num(.cycles_retained), num(.state_local_cycles_retained)] | @tsv' <<<"$DEFAULTED_CONFIG")
if ((local_retained < cycles_retained)); then
  warn "state_local_cycles_retained ($local_retained) is below cycles_retained ($cycles_retained) — the replicated mirror would hold a longer history than the node that writes it"
fi

if [[ "$(cfg '.crash_loop_after')" != "0" && -z "$(cfg '.crash_loop_repo')" ]]; then
  warn "crash_loop_after is set but crash_loop_repo is empty, which disables both checks anyway — a fleet-wide crash loop would surface nowhere"
fi

# --- Providers ---

section "Providers"

# config_provider_errors (issue #2131) is the escape valve requirement 1b's
# own cross-key guards use for a key the declarative schema cannot shape-
# validate, because `providers`'s own entries are each named by the
# installation: a fail here mirrors agent-cycle.sh's and review-cycle.sh's
# own startup refusal, through the same lib/config-schema.sh function.
provider_errors="$(config_provider_errors "$(cfg_json '.providers')")"
if [[ -n "$provider_errors" ]]; then
  while IFS= read -r line; do fail "$line"; done <<<"$provider_errors"
else
  ok "providers block is well-formed"
fi

# Reports every provider PROVIDER_SUBSTRATE knows — the implicit `anthropic`
# included, synthesized by providers_load above whether or not config.json
# names it — its substrate and its resolved credential_env, so an operator
# can see at a glance what each configured provider resolves to without
# reading `providers_load`'s own defaulting logic. Sorted by name: bash's own
# associative-array key order is unspecified, and this report should read
# the same from one run to the next. Each line's own verdict mirrors the
# fault `config_provider_errors` above would report for that entry — an
# uninstalled substrate, or `claude-code` named by a provider it is not
# reserved to (D29, issue #2198) — rather than reading `ok` directly beneath
# the `fail` that just refused the same pairing. `config_provider_errors` is
# the authority either way: it is what both cycle scripts refuse on, and this
# loop reports rather than decides.
while IFS= read -r provider_name; do
  [[ -n "$provider_name" ]] || continue
  provider_substrate="${PROVIDER_SUBSTRATE[$provider_name]}"
  provider_credential_env="${PROVIDER_CREDENTIAL_ENV[$provider_name]:-}"
  if ! provider_substrate_installed "$provider_substrate"; then
    fail "$provider_name → substrate $provider_substrate, which this image has no adapter for"
  elif [[ "$provider_substrate" == "claude-code" && "$provider_name" != "anthropic" ]]; then
    fail "$provider_name → substrate claude-code, which is reserved for anthropic"
  else
    ok "$provider_name → substrate $provider_substrate, credential $provider_credential_env"
  fi
done < <(printf '%s\n' "${!PROVIDER_SUBSTRATE[@]}" | sort)

# --- Models ---

section "Models"

# The six keys requirement 1c's model-tier ladder covers (lib/model-id.sh's
# MODEL_TIER_RANK) get a second check beyond simple resolution: a value that
# resolves cleanly but isn't on the ladder cannot be verified by the floor
# check below, so it is warned here rather than silently treated as fine.
tier_ladder_keys=" coordinator_model refiner_model enabler_model implementer_model_default implementer_model_trivial reviewer_model_default "
# doctor_report_model KEY MEMBER_ID [WEIGHT]
# One key/value's worth of the loop below, factored out so a weighted set
# (issue #2247) can call it once per member rather than duplicating the
# resolve-then-tier-warn shape inline.
doctor_report_model() {
  local key="$1" value="$2" weight="${3:-}" resolved qualified label
  label="$key"
  [[ -n "$weight" ]] && label="$key: $value (weight $weight)"
  if resolved="$(resolve_model_id "$key" "$value" 2>&1)"; then
    ok "$label → $resolved"
    if [[ "$tier_ladder_keys" == *" $key "* ]]; then
      qualified="$(resolve_model_qualified "$key" "$value" 2>/dev/null || true)"
      if ! model_tier_known "$qualified"; then
        warn "$label ($qualified) is not on the fleet's model-tier ladder (lib/model-id.sh's MODEL_TIER_RANK) — the model-tier floor check (requirement 1c) cannot verify it against the others"
      fi
    fi
  else
    fail "$resolved"
  fi
}
while IFS=$'\t' read -r key value; do
  [[ -n "$key" ]] || continue
  if jq -e 'type == "object"' <<<"$value" >/dev/null 2>&1; then
    # A weighted set (issue #2247): every member is its own resolution and
    # its own tier-ladder check, never the set object itself.
    while IFS=$'\t' read -r member_id member_weight; do
      [[ -n "$member_id" ]] || continue
      doctor_report_model "$key" "$member_id" "$member_weight"
    done < <(jq -r '.models[]? | [(.id // ""), (.weight // 1)] | @tsv' <<<"$value")
  else
    doctor_report_model "$key" "$value"
  fi
# Read against the raw config file, as every model key in this list is — so
# the review pipeline's own model has to be looked up under either spelling
# of its block: project_review is still accepted as a deprecated alias for
# repository_review (agent-ops#592, D7), and reading only the current
# spelling here would drop the review model out of this check entirely for
# an installation that has not renamed its config.json yet, which is exactly
# the quiet failure the check exists to catch. The reported key name follows
# whichever spelling config.json actually uses, so a `fail` names a key the
# operator can find in their own file. A set-shaped `.v` is carried through
# as JSON text (`tojson`) rather than left to `-r`'s own stringification, so
# `@tsv` (which refuses a bare object field) never sees one.
done < <(jq -r '
  (if .repository_review != null then "repository_review" else "project_review" end) as $rr_key |
  (.repository_review // .project_review // {}) as $rr |
  [ {k: "coordinator_model",          v: .coordinator_model},
    {k: "implementer_model_default",  v: .implementer_model_default},
    {k: "implementer_model_trivial",  v: .implementer_model_trivial},
    {k: "reviewer_model_default",     v: .reviewer_model_default},
    {k: "reviewer_model_complex",     v: .reviewer_model_complex},
    {k: "approver_model_default",     v: .approver_model_default},
    {k: "approver_model_complex",     v: .approver_model_complex},
    {k: "approver_model_critical",    v: .approver_model_critical},
    {k: "enabler_model",              v: .enabler_model},
    {k: "refiner_model",              v: .refiner_model},
    {k: "monitor_model",              v: .monitor_model},
    {k: "\($rr_key).defaults.model", v: $rr.defaults.model}
  ]
  + [ ($rr.repos // [])[] | select(has("model"))
      | {k: (.slug + "'"'"'s \($rr_key).model override"), v: .model} ]
  | .[] | select((.v // "") != "")
  | [.k, (.v | if type == "object" then tojson else . end)] | @tsv' "$config_file")

# model_tiers (requirement 1c's installation-level override, D29's
# customer-control rule, issue #2465): model_tiers_load above already merged
# config's own `model_tiers` object over the shipped MODEL_TIER_RANK, with
# its own stderr discarded there — every key is resolved again here, for
# this command's own fail/ok vocabulary, rather than parsing
# lib/model-id.sh's raw error text. Each override is listed beside the band
# it shipped at (or "not on the shipped ladder", for a model the shipped table
# has never heard of), so a placement that clears or trips the floor below
# is visible to the operator rather than silent.
# A band the loader itself refused (model_tier_band_ok) is reported here as a
# `fail` in the same vocabulary, rather than listed as though it had taken
# effect: this command reports a config's faults and keeps going where both
# cycle scripts refuse to start on them, so it is the one reader that reaches
# this block with a band requirement 1b's schema has already named as wrong.
while IFS=$'\t' read -r tier_id tier_rank; do
  [[ -n "$tier_id" ]] || continue
  if ! tier_qualified="$(resolve_model_qualified model_tiers "$tier_id" 2>&1)"; then
    fail "$tier_qualified"
  elif ! model_tier_band_ok "$tier_rank"; then
    fail "model_tiers: '$tier_id' names a tier band that is not a non-negative integer — got '$tier_rank', so the shipped band stands and the model-tier floor check below cannot read the placement this key intended"
  else
    tier_shipped="${MODEL_TIER_RANK_SHIPPED[$tier_qualified]:-not on the shipped ladder}"
    ok "model_tiers: $tier_qualified → $tier_rank (shipped: $tier_shipped)"
  fi
done < <(model_tiers_rows "$(cfg_json '.model_tiers')")

# Requirement 1c, "the floor" (agent-ops#822): refiner_model and enabler_model
# are the two stages that can author a work order's context/acceptance
# directly (requirements 39 and 36b); either ranking below an implementer
# tier it might write for is exactly the failure #815 (fixed by #819) and
# #821 both trace to. A fail here mirrors agent-cycle.sh's own startup guard,
# through the same lib/config-schema.sh function, so the two can never drift.
# Each key is loaded through `model_key_load_into` (issue #2247) first, so a
# weighted set expands to every member's qualified id
# (`model_key_qualified_ids`) rather than just one — any member that fails
# to resolve was already reported by the per-key sweep above, and
# `model_key_qualified_ids` on the resulting empty variable prints `[]`,
# which the floor check already treats as "skip" (the same way an empty,
# disabled key always has).
model_key_load_into __doctor_refiner_model refiner_model "$(cfg '.refiner_model')" 2>/dev/null || true
model_key_load_into __doctor_enabler_model enabler_model "$(cfg '.enabler_model')" 2>/dev/null || true
model_key_load_into __doctor_implementer_model_default implementer_model_default "$(cfg '.implementer_model_default')" 2>/dev/null || true
model_key_load_into __doctor_implementer_model_trivial implementer_model_trivial "$(cfg '.implementer_model_trivial')" 2>/dev/null || true
tier_violations="$(config_model_tier_floor_violations \
  "$(model_key_qualified_ids refiner_model "${__doctor_refiner_model:-}")" \
  "$(model_key_qualified_ids enabler_model "${__doctor_enabler_model:-}")" \
  "$(model_key_qualified_ids implementer_model_default "${__doctor_implementer_model_default:-}")" \
  "$(model_key_qualified_ids implementer_model_trivial "${__doctor_implementer_model_trivial:-}")")"
if [[ -n "$tier_violations" ]]; then
  while IFS=$'\t' read -r author_key floor_key author_id floor_id; do
    [[ -n "$author_key" ]] || continue
    fail "$author_key ($author_id) ranks below $floor_key ($floor_id) on the fleet's model-tier ladder (lib/model-id.sh's MODEL_TIER_RANK) — it could author a work order's context/acceptance for an Implementer more capable than itself (requirement 1c)"
  done <<<"$tier_violations"
else
  ok "refiner_model and enabler_model each rank at or above every implementer tier they might author a specification for"
fi

# --- Prompts ---

section "Prompts"

state_dir="$(cfg '.state_dir')"
[[ "$state_dir" == "~"* ]] && state_dir="$HOME${state_dir:1}"

missing_prompt=0
for prompt in coordinator implementer reviewer approver enabler project-reviewer; do
  if [[ ! -r "$SCRIPT_DIR/prompts/$prompt.md" ]]; then
    fail "prompts/$prompt.md is missing or unreadable"
    missing_prompt=1
  fi
done
((missing_prompt)) || ok "every shipped prompt is present"

# A configured override path that does not resolve is tolerated at runtime —
# files legitimately come and go — which is exactly why it is worth naming
# here: the stage quietly runs on the shipped prompt instead.
while IFS=$'\t' read -r stage mode path; do
  [[ -n "$path" ]] || continue
  case "$path" in
    "~"*) resolved_path="$HOME${path:1}" ;;
    /*) resolved_path="$path" ;;
    *) resolved_path="$state_dir/$path" ;;
  esac
  if [[ -r "$resolved_path" ]]; then
    ok "prompt_overrides.$stage.$mode → $resolved_path"
  else
    warn "prompt_overrides.$stage.$mode names $resolved_path, which is not readable — the $stage stage runs on the shipped prompt and says nothing about it"
  fi
done < <(cfg_json '.prompt_overrides' | jq -r '
  to_entries[]
  | .key as $stage
  | ((.value.extend // [])[] | [$stage, "extend", .] | @tsv),
    (select((.value.replace // "") != "") | [$stage, "replace", .value.replace] | @tsv)')

# A repository's own `prompt_overrides` layer (requirement 4a, agent-ops#588)
# — schema-restricted to `implementer`/`reviewer` already (config_schema_errors,
# run ahead of this point) — is checked the same way, one repo at a time, so a
# broken per-repository path is named against the repository it belongs to
# rather than folded into the installation-wide report above.
while IFS=$'\t' read -r repo_slug stage mode path; do
  [[ -n "$path" ]] || continue
  case "$path" in
    "~"*) resolved_path="$HOME${path:1}" ;;
    /*) resolved_path="$path" ;;
    *) resolved_path="$state_dir/$path" ;;
  esac
  if [[ -r "$resolved_path" ]]; then
    ok "$repo_slug's repos[].prompt_overrides.$stage.$mode → $resolved_path"
  else
    warn "$repo_slug's repos[].prompt_overrides.$stage.$mode names $resolved_path, which is not readable — this entry is dropped the same as an unreadable installation-wide one would be, but it does not fall back to any installation-wide prompt_overrides.$stage entry: naming $stage here already discarded that entry whole (prompt_overrides_json_for_repo replaces, never merges), so $repo_slug's $stage stage is left with only what the rest of its own entry (if anything) still resolves to"
  fi
done < <(cfg_json '.repos // []' | jq -r '
  .[] | .slug as $slug | (.prompt_overrides // {}) | to_entries[]
  | .key as $stage
  | ((.value.extend // [])[] | [$slug, $stage, "extend", .] | @tsv),
    (select((.value.replace // "") != "") | [$slug, $stage, "replace", .value.replace] | @tsv)')

# --- Review instructions & context (issue #589, D7) ---

section "Review instructions & context"

# Unlike a prompt_overrides path just above, a configured review_instructions/
# review_context path is a `fail`, not a `warn`: this text changes how
# strictly a review judges (D7's trust boundary, docs/ROADMAP.md), so a typo
# here must be loud rather than let a review quietly run against less than
# the operator configured. review_context_missing_configured is the same
# function review-cycle.sh calls before its own lock (R1c), so the two can
# never disagree about what counts as broken.
missing_review_context_paths="$(review_context_missing_configured "$state_dir" "$repository_review_repos_json")"
if [[ -n "$missing_review_context_paths" ]]; then
  while IFS=$'\t' read -r mrc_slug mrc_field mrc_configured mrc_resolved; do
    [[ -n "$mrc_slug" ]] || continue
    fail "$mrc_slug's $mrc_field names \"$mrc_configured\" ($mrc_resolved), which is not readable — review-cycle.sh refuses to start rather than review this repository against less than configured"
  done <<<"$missing_review_context_paths"
else
  ok "every configured review_instructions/review_context path resolves to a readable file"
fi

# --- Toolchain ---

section "Toolchain"

# The pipelines' hard requirements, as deploy/docker/Dockerfile installs them.
# Without any one of these a cycle dies part-way through, having already
# claimed its work — which is the expensive way to discover it.
for tool in bash jq git curl perl python3 rsync flock timeout; do
  if command -v "$tool" >/dev/null 2>&1; then
    ok "$tool — $(command -v "$tool")"
  else
    fail "$tool is not on PATH; the pipelines need it"
  fi
done
if command -v gh >/dev/null 2>&1; then
  ok "gh — $(gh --version 2>/dev/null | head -1)"
else
  fail "gh is not on PATH; every work source and every pull request goes through it"
fi
if command -v claude >/dev/null 2>&1; then
  ok "claude — $(claude --version 2>/dev/null | head -1)"
else
  fail "claude is not on PATH; it is the execution substrate for every stage"
fi
if command -v shellcheck >/dev/null 2>&1; then
  ok "shellcheck — $(shellcheck --version 2>/dev/null | awk '/^version:/ {print $2}')"
else
  warn "shellcheck is not on PATH — an Implementer working on shell cannot lint before it pushes"
fi

# lib/approver-token.sh's hard dependency (agent-ops#407) for RS256-signing
# the Pullwright Approver App's JWT — surfaced here only when some configured
# merge_autonomy source (computed above) is above human and so actually needs
# the Approver identity; otherwise a missing openssl would only ever be
# discovered as a silent mint failure mid-cycle.
if (( ma_above_human )); then
  if command -v openssl >/dev/null 2>&1; then
    ok "openssl — $(openssl version 2>/dev/null)"
  else
    fail "openssl is not on PATH; merge_autonomy is above human and lib/approver-token.sh needs it to RS256-sign the Approver App's JWT, or approver_token_get cannot mint"
  fi
fi

# --- Directories ---

section "Directories"

workspace_root="$(cfg '.workspace_root')"
[[ "$workspace_root" == "~"* ]] && workspace_root="$HOME${workspace_root:1}"
# The same floor requirement 2.0c's pre-clone stand-down reads (lib/disk-
# space.sh), so this warning and that gate can never disagree about what
# "low" means.
min_free_workspace_bytes="$(cfg '.min_free_workspace_bytes')"
[[ "$min_free_workspace_bytes" =~ ^[0-9]+$ ]] || min_free_workspace_bytes=$(( 2 * 1024 * 1024 * 1024 ))
# The same derivation requirement 2.0c's own gate applies over that floor
# (agent-ops#904): `workspace_headroom_factor` × the largest `clone-footprint`
# this fleet has recorded, read back from the same union-of-nodes log the
# gate reads, so this warning and that gate cannot silently disagree about
# which bound governs either.
workspace_headroom_factor="$(cfg '.workspace_headroom_factor')"
[[ "$workspace_headroom_factor" =~ ^[0-9]+$ ]] || workspace_headroom_factor=2
doctor_footprint_line="$(fleet_logs "$state_dir" "$(fleet_peers_dir "$workspace_root")" log.jsonl \
  | disk_space_largest_footprint)"
if [[ "$doctor_footprint_line" == *$'\t'* ]]; then
  doctor_footprint_bytes="${doctor_footprint_line%%$'\t'*}"
  doctor_footprint_repo="${doctor_footprint_line#*$'\t'}"
else
  doctor_footprint_bytes=""
  doctor_footprint_repo=""
fi
doctor_effective_min_bytes="$(disk_space_effective_min_bytes \
  "$min_free_workspace_bytes" "$workspace_headroom_factor" "$doctor_footprint_bytes")"
doctor_governed_by="$(disk_space_governed_by "$min_free_workspace_bytes" "$doctor_effective_min_bytes")"
for entry in "state_dir=$state_dir" "workspace_root=$workspace_root"; do
  key="${entry%%=*}"
  dir="${entry#*=}"
  if [[ -z "$dir" || "$dir" == "null" ]]; then
    fail "$key is not set"
  elif mkdir -p "$dir" 2>/dev/null && [[ -w "$dir" ]]; then
    avail_kb="$(disk_space_free_kb "$dir")"
    if [[ "$(disk_space_verdict "$avail_kb" "$doctor_effective_min_bytes")" == "low" ]]; then
      warn "$key: $(disk_space_describe "$dir" "$avail_kb" "$doctor_effective_min_bytes" \
        "$doctor_governed_by" "$doctor_footprint_repo" "$doctor_footprint_bytes" "$workspace_headroom_factor")"
    else
      ok "$key ($dir) is writable"
    fi
  else
    fail "$key ($dir) cannot be created or is not writable"
  fi
done

# --- Memory ---

section "Memory"

# The same floor requirement 2.0f's pre-cycle stand-down reads (lib/memory.sh),
# so this warning and that gate can never disagree about what "low" means.
min_free_memory_bytes="$(cfg '.min_free_memory_bytes')"
[[ "$min_free_memory_bytes" =~ ^[0-9]+$ ]] || min_free_memory_bytes=$(( 512 * 1024 * 1024 ))
memory_free_kb="$(memory_available_kb)"
if [[ -z "$memory_free_kb" ]]; then
  warn "host memory: /proc/meminfo could not be read, so requirement 2.0f's stand-down cannot measure this host"
elif (( min_free_memory_bytes == 0 )); then
  ok "host memory: $(( memory_free_kb / 1024 )) MiB available (the 2.0f floor is off)"
elif [[ "$(memory_verdict "$memory_free_kb" "$min_free_memory_bytes")" == "low" ]]; then
  warn "host memory: $(memory_describe "$memory_free_kb" "$min_free_memory_bytes")"
else
  ok "host memory: $(( memory_free_kb / 1024 )) MiB of $(( $(memory_total_kb) / 1024 )) MiB available"
fi

# Whether anything reclaims this container's own memory before its hard
# ceiling. Advisory, and unavoidably so: Docker exposes no `memory.high`
# setting, and a container can read its cgroup but never write it — so the
# most this pass can do is name the condition and point at the recipe. An
# `unbounded` cgroup ratchets: page cache accumulates to `memory.max` and is
# returned only under pressure, which on a memory-capped VM means the host is
# already in trouble. Measured on the ockham node 2026-09-04, two schedulers
# left unbounded held 2465 MiB between them while idle, against 891 MiB once
# `memory.high` was set.
#
# An `unbounded` verdict the owner has recorded acceptance of
# (AGENT_OPS_MEMORY_CGROUP_ACCEPTED, lib/memory.sh's `memory_cgroup_accepted_
# verdict`, agent-ops#2885/#2861) reads `[ ok ]` naming the acceptance instead
# of warning. `livelocked` never does, whatever the setting names: a wedge is
# never a trade-off. A setting that `memory_cgroup_accepted_verdict` does not
# read as `accepted` is always warned about below, whichever verdict is live
# and whichever of its `invalid`/`none` reasons applies, rather than silently
# ignored (agent-ops#2919).
memory_cgroup_live_verdict="$(memory_cgroup_verdict)"
memory_cgroup_accepted_setting="${AGENT_OPS_MEMORY_CGROUP_ACCEPTED:-}"
memory_cgroup_accepted_verdict_result="$(memory_cgroup_accepted_verdict "$memory_cgroup_accepted_setting" "$memory_cgroup_live_verdict")"
case "$memory_cgroup_live_verdict" in
  unbounded)
    if [[ "$memory_cgroup_accepted_verdict_result" == "accepted" ]]; then
      ok "container memory: $(memory_cgroup_accepted_describe)"
    else
      warn "container memory: $(memory_cgroup_describe)"
    fi
    ;;
  parented)    ok "container memory: $(memory_cgroup_parent_describe)" ;;
  swap-unbounded) warn "container memory: $(memory_cgroup_swap_describe)" ;;
  livelocked)  warn "container memory: $(memory_cgroup_livelock_describe)" ;;
  unconfirmed) warn "container memory: $(memory_cgroup_unconfirmed_describe)" ;;
  bounded)     warn "container memory: memory.high is set on this container, so the kernel reclaims before the hard ceiling — but it is set on the container, so the next roll will wipe it; see deploy/docker/compose.yaml for the parent cgroup that survives one" ;;
  unlimited)   ok "container memory: no cgroup ceiling, so there is nothing to reclaim against" ;;
  *)           ok "container memory: no cgroup v2 memory files to read (not a cgroup v2 container)" ;;
esac

# A setting `memory_cgroup_accepted_verdict` does not read as `accepted` is
# never honoured, whatever verdict is live — warn about it here, once, rather
# than only from inside whichever arm above happens to care (agent-ops#2919).
# `invalid` (the setting is literally `livelocked`) warns on every verdict,
# including `livelocked` itself, since naming a wedge as accepted is wrong
# regardless of what is actually live. `none` with a non-empty setting warns
# too, except when the live verdict is `livelocked`: nothing is ever accepted
# there, so a setting that merely fails to match it (rather than naming the
# wedge itself) adds no information beyond the livelock warning already
# issued above, and would otherwise fire for every setting value.
if [[ "$memory_cgroup_accepted_verdict_result" == "invalid" ]]; then
  warn "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=livelocked is set but ignored — livelocked is a wedge, never a trade-off, so it can never be accepted; fix the parent cgroup instead (see deploy/docker/compose.yaml)"
elif [[ -n "$memory_cgroup_accepted_setting" && "$memory_cgroup_accepted_verdict_result" == "none" && "$memory_cgroup_live_verdict" != "livelocked" ]]; then
  warn "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=$memory_cgroup_accepted_setting is set but ignored — it does not match the live verdict ($memory_cgroup_live_verdict), so the acceptance is not honoured"
fi

# A rising memory.events `high` rate on the *parent* is a cheap, decisive
# throttling signal that needs no ceiling to be correctly configured first:
# even a `livelocked` node announces itself here before the wedge, and a node
# that is merely `unconfirmed` still shows whether it is actively throttling
# right now. agent-ops#1305 measured ~96 events/second on a node whose verdict
# above read `[ ok ]`; a healthy node reads zero. The child's own copy cannot
# substitute (lib/memory.sh, `memory_cgroup_parent_high`'s own header), so this
# reads the parent's window and persists one sample across doctor runs to turn
# the cumulative counter into a rate.
#
# `max_cgroup_throttle_per_minute` (requirement 2.0i, agent-ops#2469) is the
# same threshold `lib/standdown.sh`'s own `memory_throttle_check` judges the
# rate against, read here too so this warning and that gate can never
# disagree about what "throttling" means. `0` (the gate off) falls back to
# the plain "any rise at all" rule this warning used before requirement 2.0i
# existed, since there is then no configured rate to compare against. The
# previous reading is kept in its own state file, deliberately separate from
# `memory_throttle_check`'s own gate-owned one, so neither reader's sampling
# interval moves the other's baseline.
events_state_file="$state_dir/.doctor-memory-events-high"
events_high="$(memory_cgroup_parent_events_high)"
max_cgroup_throttle_per_minute="$(cfg '.max_cgroup_throttle_per_minute')"
[[ "$max_cgroup_throttle_per_minute" =~ ^[0-9]+$ ]] || max_cgroup_throttle_per_minute=10000
if [[ -n "$events_high" ]]; then
  prev_ts="" prev_high=""
  [[ -r "$events_state_file" ]] && read -r prev_ts prev_high _ < "$events_state_file" 2>/dev/null
  now_ts="$(date -u +%s)"
  if [[ "$prev_ts" =~ ^[0-9]+$ && "$prev_high" =~ ^[0-9]+$ ]]; then
    elapsed_min=$(( (now_ts - prev_ts) / 60 ))
    if (( max_cgroup_throttle_per_minute > 0 )); then
      rate="$(memory_cgroup_throttle_rate_per_min "$events_high" "$now_ts" "$prev_high" "$prev_ts")"
      if [[ "$(memory_cgroup_throttle_verdict "$events_high" "$now_ts" "$prev_high" "$prev_ts" "$max_cgroup_throttle_per_minute")" == "throttling" ]]; then
        warn "container memory: $(memory_cgroup_throttle_describe "$rate" "$max_cgroup_throttle_per_minute" "$elapsed_min") — it is throttling right now, whatever the verdict above says"
      else
        ok "container memory: the parent cgroup's memory.events high rate is ${rate:-0}/min over the last ${elapsed_min}m, at or below the requirement 2.0i floor of ${max_cgroup_throttle_per_minute}/min (no throttling)"
      fi
    else
      delta=$(( events_high - prev_high ))
      if (( delta > 0 )); then
        warn "container memory: the parent cgroup's memory.events high rose by $delta over the last ${elapsed_min}m — it is throttling right now, whatever the verdict above says"
      else
        ok "container memory: the parent cgroup's memory.events high has not moved in the last ${elapsed_min}m (no throttling)"
      fi
    fi
  fi
  events_tmp="$state_dir/.doctor-memory-events-high.$$"
  if printf '%s %s\n' "$now_ts" "$events_high" > "$events_tmp" 2>/dev/null; then
    mv -f "$events_tmp" "$events_state_file" 2>/dev/null || rm -f "$events_tmp" 2>/dev/null
  else
    rm -f "$events_tmp" 2>/dev/null || true
  fi
fi

# --- Host budget ---

# Requirement 2.0g (agent-ops#757): whether the *sum* of every running
# container's own declared ceiling on this host — not only this project's
# three services, every container the host-facts collector's Docker socket
# sees — still fits the host it shares with its siblings (the two-Compose-
# projects-per-host layout deploy/docker/compose.yaml's own D14 comment
# already names). Read from the same published record the Egress section
# below already reads (docs/reference/host-facts-schema.md's `budget`), never
# measured directly: this script holds neither the collector's Docker
# socket nor its cgroup mount (agent-ops#603). `lib/host-budget.sh` is the
# one place the sum is judged, so this warning and requirement 2.0g's own
# stand-down can never disagree about what "over budget" means.
section "Host budget"
host_budget_enforce="$(cfg '.host_budget_enforce')"
[[ "$host_budget_enforce" == "true" ]] || host_budget_enforce="false"
host_budget_reserved_memory_bytes="$(cfg '.host_budget_reserved_memory_bytes')"
[[ "$host_budget_reserved_memory_bytes" =~ ^[0-9]+$ ]] || host_budget_reserved_memory_bytes=0
host_budget_reserved_cpus="$(cfg '.host_budget_reserved_cpus')"
[[ "$host_budget_reserved_cpus" =~ ^[0-9]+(\.[0-9]+)?$ ]] || host_budget_reserved_cpus=0
if [[ -z "${AGENT_OPS_ROLE:-}" ]]; then
  skip "host budget (AGENT_OPS_ROLE unset — not a fleet node, no host-facts collector runs here)"
else
  host_budget_file="$state_dir/host-facts/$(host_facts_node_name).json"
  if [[ ! -r "$host_budget_file" ]]; then
    skip "host budget: $host_budget_file does not exist yet — the host-facts collector has not run on this node"
  else
    host_budget_summary="$(jq -c '.budget // empty' "$host_budget_file" 2>/dev/null)"
    if [[ -z "$host_budget_summary" || "$host_budget_summary" == "null" ]]; then
      skip "host budget: $host_budget_file carries no budget section — a Kubernetes-driver record (out of scope, agent-ops#757), or one written before this feature"
    else
      host_budget_mem_declared="$(jq -r '.mem_declared_bytes // 0' <<<"$host_budget_summary")"
      host_budget_mem_total="$(jq -r '.mem_total_bytes // empty' <<<"$host_budget_summary")"
      host_budget_cpu_declared="$(jq -r '.cpu_declared_nanos // 0' <<<"$host_budget_summary")"
      host_budget_cpu_count="$(jq -r '.cpu_count // empty' <<<"$host_budget_summary")"
      host_budget_mem_verdict="$(host_budget_mem_verdict "$host_budget_mem_declared" "$host_budget_mem_total" "$host_budget_reserved_memory_bytes")"
      host_budget_cpu_verdict="$(host_budget_cpu_verdict "$host_budget_cpu_declared" "$host_budget_cpu_count" "$host_budget_reserved_cpus")"
      host_budget_description="$(host_budget_describe "$host_budget_summary" "$host_budget_reserved_memory_bytes" "$host_budget_reserved_cpus")"
      if [[ "$host_budget_mem_verdict" == "over" || "$host_budget_cpu_verdict" == "over" ]]; then
        if [[ "$host_budget_enforce" == "true" ]]; then
          warn "host budget: $host_budget_description — requirement 2.0g will stand the next cycle down (host_budget_enforce is true)"
        else
          warn "host budget: $host_budget_description — advisory only (host_budget_enforce is false, the default)"
        fi
      else
        ok "host budget: $host_budget_description"
      fi
    fi
  fi
fi

# --- Resource budgets ---

# Requirement 55 (D14, agent-ops#606): whether this node's own measured
# CPU/memory/bandwidth (scripts/collect-resource-usage.sh, self-measured
# from inside `scheduler`/`dashboard`/`dashboard-local`) or disk usage
# (workspace_root/state_dir) has crossed the budget config.json's own
# `resources.containers`/`resources.volumes` states — the one check this
# feature exists to make reportable rather than something only a human
# reading a graph would notice. `scripts/resource-budget-report.sh`'s own
# derivation is read here directly (lib/resource-usage.sh's
# `resource_budget_report`, the identical pure function that script wraps)
# rather than shelled out to, the same "one definition, read directly"
# discipline the host-budget section above holds for `lib/host-budget.sh`.
section "Resource budgets"
resources_samples_file="$state_dir/.resource-samples.jsonl"
if [[ ! -r "$resources_samples_file" ]]; then
  skip "resource budgets: $resources_samples_file does not exist yet — scripts/collect-resource-usage.sh has not run on this node"
else
  resources_window_hours="$(cfg '.resources.report_window_hours // 24')"
  [[ "$resources_window_hours" =~ ^[0-9]+$ ]] || resources_window_hours=24
  resources_window_start="$(jq -nr --argjson secs "$(( resources_window_hours * 3600 ))" \
    '(now - $secs) | todateiso8601' 2>/dev/null)"
  resources_report="$(resource_budget_report "$(cat "$resources_samples_file")" "$resources_window_start" 2>/dev/null)"
  if [[ -z "$resources_report" ]]; then
    skip "resource budgets: $resources_samples_file could not be read as a report"
  elif [[ "$(jq -r '.sample_count' <<<"$resources_report")" == "0" ]]; then
    skip "resource budgets: $resources_samples_file carries no samples in the last ${resources_window_hours}h yet"
  else
    resources_budgets="$(cfg_json '.resources // {}')"
    resources_breaches="$(resource_budget_breaches "$resources_report" "$resources_budgets")"
    resources_breach_count="$(jq -r 'length' <<<"$resources_breaches" 2>/dev/null)"
    [[ "$resources_breach_count" =~ ^[0-9]+$ ]] || resources_breach_count=0

    while IFS=$'\t' read -r scope name resource actual budget; do
      [[ -n "$name" ]] || continue
      if [[ "$scope" == "volume" ]]; then
        warn "resource budget: $name's own disk usage is $actual bytes, over its $budget budget (resources.volumes.$name.disk_bytes, requirement 55)"
      else
        warn "resource budget: $name's own $resource is $actual, over its $budget budget (resources.containers.$name.$resource, requirement 55)"
      fi
    done < <(jq -r '.[] | [.scope, .name, .resource, (.actual|tostring), (.budget|tostring)] | @tsv' \
      <<<"$resources_breaches" 2>/dev/null)

    (( resources_breach_count == 0 )) && ok "resource budgets: every measured container and volume is within its configured budget ($(jq -r '.sample_count' <<<"$resources_report") sample(s) in the last ${resources_window_hours}h)"
  fi
fi

# --- Crontab ---

section "Stage budgets"

# --- The stage budgets, and the lock derived from them (requirement 4f) --------
# This check used to be an assertion — that `lock_stale_after` exceeded the sum
# of four fixed stage timeouts — and it was warned about, adjusted by hand and
# warned about again three times in two days while those timeouts were being
# raised. The invariant is now inverted: the lock threshold is *derived* from
# the backstops in force plus slack, so it cannot be outrun, and what is left
# to report is what those numbers currently are and where each came from.
#
# Reported rather than merely computed, because that is the whole bargain of a
# self-tuning value: it is allowed to move on its own precisely because it can
# always be asked what it is and why.
config_json="$(cat "$config_file" 2>/dev/null || printf '{}')"
budget_table="$(stage_budget_table \
  "$(fleet_logs "$state_dir" "$(fleet_peers_dir "$workspace_root")" log.jsonl \
     | stage_budget_observations 2>/dev/null || printf '[]')" \
  "$(stage_budget_settings "$config_json")" \
  2>/dev/null || printf '{"cells":{},"actors":{}}')"

lock_stale_sec="$(stage_budget_lock_seconds "$budget_table" \
  "$(stage_budget_all_overrides "$config_json")" \
  30 "$(jq -r '.lock_stale_after // 0' "$config_file" 2>/dev/null || printf 0)")"
ok "the cycle lock is derived at $(( lock_stale_sec / 60 )) min, from the backstops in force plus 30 min slack"

cell_count="$(jq -r '(.cells // {}) | length' <<<"$budget_table" 2>/dev/null || printf 0)"
if [[ "$cell_count" =~ ^[0-9]+$ ]] && (( cell_count > 0 )); then
  while IFS=$'\t' read -r cell backstop inactivity basis n; do
    [[ -n "$cell" ]] || continue
    ok "$cell: backstop ${backstop} min, watchdog ${inactivity} min (${basis}, n=${n})"
  done < <(jq -r '(.cells // {}) | to_entries | sort_by(.key)[]
                  | [.key, (.value.backstop_min|tostring), (.value.inactivity_min|tostring),
                     .value.basis, (.value.n|tostring)] | @tsv' <<<"$budget_table" 2>/dev/null || true)
else
  ok "no stage history yet — every stage runs on its shipped prior, which is what a first cycle should do"
fi

# A configured cap is an override that outranks the derivation for as long as
# it is there, which is easy to set once and then forget about entirely —
# at any of requirement 4f's three precedence levels: the twelve top-level
# `timeout_<actor>` / `inactivity_<actor>` keys (six actors, including the
# Refiner and the Approver), and every repository's own `stage_timeouts` /
# `stage_inactivity` entry, named by that repository's slug so the warning
# says which entry to edit.
while IFS= read -r overridden; do
  [[ -n "$overridden" ]] || continue
  warn "$overridden is set, which pins that cap and turns off its self-tuning — remove it unless you mean to"
done < <(jq -r '
  [ "timeout_coordinator", "timeout_implementer", "timeout_reviewer",
    "timeout_approver", "timeout_enabler", "timeout_refiner",
    "inactivity_coordinator", "inactivity_implementer", "inactivity_reviewer",
    "inactivity_approver", "inactivity_enabler", "inactivity_refiner" ]
  | map(select(. as $k | ($ARGS.named.cfg[$k] | type) == "number"))[],
  ( ($ARGS.named.cfg.repos // [])[] as $r
    | ["stage_timeouts", "stage_inactivity"][] as $field
    | (($r[$field] // {}) | keys[]) as $actor
    | ($r.slug + "'"'"'s " + $field + "." + $actor) )' \
              --argjson cfg "$config_json" -n 2>/dev/null || true)
section "Crontab"

render_script="$SCRIPT_DIR/deploy/docker/render-crontab.sh"
tmpl_file="$SCRIPT_DIR/deploy/docker/crontab.tmpl"
if [[ ! -r "$tmpl_file" ]]; then
  skip "deploy/docker/crontab.tmpl is missing — cannot render the schedule"
else
  crontab_tmp_dir="$(mktemp -d)"
  node_name="${NODE_NAME:-$(hostname 2>/dev/null || echo node)}"
  if render_out="$(NODE_NAME="$node_name" "$render_script" "$tmpl_file" "$crontab_tmp_dir/crontab" "$config_file" 2>&1)"; then
    render_summary="${render_out##*$'\n'}"
    render_summary="${render_summary#*: }"
    if [[ -n "${CYCLE_MINUTE:-}" && "$render_out" != *"is not an allowed minute"* ]]; then
      minute_note="cycle minute set explicitly by CYCLE_MINUTE=$CYCLE_MINUTE"
    else
      minute_note="cycle minute hashed from node name $node_name"
    fi
    heartbeat_minutes="$(cfg '.schedule.heartbeat_minutes')"
    ok "${render_summary} — heartbeat every ${heartbeat_minutes} min ($minute_note)"
    push_minutes="$(cfg '.schedule.state_sync_push_minutes')"
    fetch_minutes="$(cfg '.schedule.state_sync_fetch_minutes')"
    rotation_minute="$(cfg '.schedule.log_rotation_minute')"
    ok "background timers — state sync push every ${push_minutes} min, fetch every ${fetch_minutes} min, log rotation at :${rotation_minute}"
  else
    fail "deploy/docker/render-crontab.sh failed against $config_file: ${render_out:-no output}"
  fi
  rm -rf "$crontab_tmp_dir"
fi

# --- Repository priority ---

section "Repository priority"

# Silent when every repo sits at nice 0 — this is a report of what the config
# already asks for (lib/repo-order.sh's `effective_age = age × 2^(-nice/3)`),
# not a check with a right answer, so there is nothing to warn or fail on.
while IFS=$'\t' read -r slug nice weight; do
  [[ -n "$slug" ]] || continue
  if [[ "$nice" == -* ]]; then
    ok "$slug: nice $nice — effective age ×$weight, earlier attention"
  else
    ok "$slug: nice $nice — effective age ×$weight, later attention"
  fi
done < <(jq -r '
  (.repos // [])[]
  | select((.nice // 0) != 0)
  | (.nice // 0) as $n
  | [.slug, ($n | tostring), (pow(2; -$n/3) * 100 | round / 100 | tostring)]
  | @tsv
' "$config_file")

# --- GitHub ---

section "GitHub"

gh_ready=0
if ((offline)); then
  skip "every GitHub check (--offline)"
elif ! command -v gh >/dev/null 2>&1; then
  skip "every GitHub check (gh is not installed)"
elif ! gh auth status >/dev/null 2>&1; then
  fail "gh is not authenticated — run 'gh auth login' or set GH_TOKEN; every work source reads through it"
else
  gh_ready=1
  # `GET /user` answers for a PAT and only for a PAT: asked with an App
  # installation token it returns 403 "Resource not accessible by
  # integration", which this line used to print verbatim as the login —
  # `gh is authenticated as {"message":"Resource not accessible by
  # integration",…}(login unavailable)` (agent-ops#1397). An App has no
  # authenticated *user* to report; it has its own login, which
  # `author_token_identity_login` reads from `GET /app`. So ask whichever
  # endpoint can actually answer for the identity the transport will
  # present — the same condition lib/gh-shim.sh mints under — and keep
  # `/user` for the PAT path, where it is still the only source.
  gh_identity_login=""
  # shellcheck disable=SC2119 # "is this identity configured at all", exactly as the shim's own gate asks it
  if [[ -z "${GH_TOKEN:-}" ]] && author_token_credential_present; then
    gh_identity_login="$(author_token_identity_login "" 2>/dev/null)" || gh_identity_login=""
  fi
  [[ -n "$gh_identity_login" ]] \
    || gh_identity_login="$(gh api user --jq .login 2>/dev/null)" || gh_identity_login=""
  ok "gh is authenticated as ${gh_identity_login:-(login unavailable)}"
fi

# The forge authoring App's own mint path, exercised once (D18 decision 1,
# agent-ops#607 Phase 2) — independent of gh_ready above: this identity's
# whole point is to work on a node that carries no GH_TOKEN/`gh auth login`
# at all, so gating this on `gh` being authenticated would refuse to check
# the one case most worth checking. Never a `fail` for absence — landing
# with the App unprovisioned is the expected steady state (see the
# Configuration section above) — but a credential that is present and still
# cannot mint is worth a loud `fail`: an expired key, a wrong installation
# id, or a private key that no longer matches the App would otherwise be
# discovered only mid-cycle, silently degraded to GH_TOKEN with no operator
# ever told why.
#
# Once per *distinct installation*, not once per owner and not once
# fleet-wide (agent-ops#913's own arithmetic, applied here): two owners
# sharing one installation cost one mint, not two, and two owners on two
# installations are two separate facts — an expired key on one says nothing
# about the other. The verdict is still reported per owner, since an owner is
# what an operator can act on. An owner that resolves to no installation at
# all was already failed in the Configuration section above, and is skipped
# here rather than failed twice.
# shellcheck disable=SC2119 # the credential-present gate below is deliberately owner-less
if ((offline)); then
  :  # already covered by "every GitHub check (--offline)" above
elif ! author_token_credential_present; then
  :  # already covered by the presence check in the Configuration section
elif [[ -z "$author_owner_list" ]]; then
  # No repository owner is configured at all — exercise the default
  # installation, which is the only one such a node could ever use.
  if author_mint_out="$(author_token_get "" 2>/dev/null)" && [[ -n "$author_mint_out" ]]; then
    author_login="$(author_token_identity_login "" 2>/dev/null || echo '(login unavailable)')"
    ok "the forge authoring App installation token minted successfully — this node authors as $author_login"
  else
    fail "the forge authoring App's credential is present but a token could not be minted — PULLWRIGHT_AUTHOR_APP_ID/_INSTALLATION_ID may not name a real installation, or the key does not match (D18 decision 1, agent-ops#607); this node still authors via GH_TOKEN in the meantime"
  fi
else
  declare -A author_mint_verdict=()   # installation id -> ok|fail
  declare -A author_mint_login=()     # installation id -> the App's own login
  while IFS= read -r author_owner; do
    [[ -n "$author_owner" ]] || continue
    author_inst="$(author_token_installation_for_owner "$author_owner" 2>/dev/null)" || author_inst=""
    [[ -n "$author_inst" ]] || continue
    if [[ -z "${author_mint_verdict[$author_inst]:-}" ]]; then
      if author_mint_out="$(author_token_get "" "$author_owner" 2>/dev/null)" \
         && [[ -n "$author_mint_out" ]]; then
        author_mint_verdict[$author_inst]="ok"
        author_mint_login[$author_inst]="$(author_token_identity_login "" "$author_owner" 2>/dev/null || echo '(login unavailable)')"
      else
        author_mint_verdict[$author_inst]="fail"
      fi
    fi
    if [[ "${author_mint_verdict[$author_inst]}" == "ok" ]]; then
      ok "the forge authoring App installation token minted successfully for $author_owner (id $author_inst) — this node authors as ${author_mint_login[$author_inst]}"
    else
      fail "the forge authoring App's credential is present but a token could not be minted for $author_owner (id $author_inst) — PULLWRIGHT_AUTHOR_APP_ID, PULLWRIGHT_AUTHOR_INSTALLATION_IDS/_INSTALLATION_ID may not name a real installation on that account, or the key does not match (D18 decision 1, agent-ops#607); this node still authors into $author_owner via GH_TOKEN in the meantime"
    fi
  done <<<"$author_owner_list"
fi

if ((gh_ready)); then
  # PAT expiry (agent-ops#694). GitHub states this on every
  # authenticated API response, so one read here — the same free, GET-only
  # `/rate_limit` endpoint the GitHub API budget check (above) already
  # reads — a month before expiry is what the 2026-08-22 fleet-wide outage
  # (agent-ops#691) needed and never had: every node lost GitHub at once,
  # misdiagnosed as an outage, for hours before an operator noticed. Absent
  # header (an installation token, or any credential GitHub states no expiry
  # for) is not this check's concern — nothing to warn about, `null` in the
  # artefact below — and an already-expired or rejected token is #691's own
  # territory (`gh_ready` would already be 0 above, in the common case).
  token_expiry_header_raw="$(token_expiry_header)"
  if [[ -n "$token_expiry_header_raw" ]]; then
    # Not gated on this `read`'s own exit status: like `github_auth_probe`
    # (lib/github-limit.sh), a final line with no trailing newline reports
    # failure while still populating both variables, so the check below is
    # against the value actually read, not against `read`'s return code.
    IFS=$'\t' read -r token_expiry_expires_at token_expiry_days_remaining \
      < <(token_expiry_parse "$token_expiry_header_raw") || true
    if [[ -n "$token_expiry_expires_at" ]]; then
      if (( token_expiry_days_remaining < TOKEN_EXPIRY_WARN_DAYS )); then
        warn "this node's PAT expires in ${token_expiry_days_remaining} day(s), at $token_expiry_expires_at — under the ${TOKEN_EXPIRY_WARN_DAYS}-day warning threshold; rotate GH_TOKEN before it expires"
      else
        ok "this node's PAT expires in ${token_expiry_days_remaining} day(s), at $token_expiry_expires_at"
      fi
    fi
  fi

  # D18 Stage 3 (agent-ops#575): facts about each repository's forge
  # configuration, gathered as the ruleset and merge-settings/merge-queue
  # passes below already walk every repository, and read back afterwards by
  # the one consolidated autonomy-readiness verdict per repository — so that
  # verdict costs no API call of its own beyond what each individual check
  # already made.
  declare -A ra_ruleset_readable ra_found_pr_rule ra_required_count \
    ra_require_code_owner ra_dismiss_stale_ok ra_bypass_count ra_merge_path_ok

  # What each repository should carry comes from lib/labels.sh's catalogue —
  # the same list the cycle creates from — so this cannot report a different
  # set from the one the pipeline actually maintains (requirement 6a).
  # Fetched once per repository rather than once per label: the pipeline wants
  # several, and a repository is either reachable or it is not.
  #
  # A missing label is a warning rather than a failure because the next cycle
  # that *gathers* this repository creates it — every configured repository is
  # gathered each cycle, not only the one selected to work (requirement 6a,
  # agent-ops#687) — rate-limited to at most once per
  # `labels_ensure_interval_hours`. What is worth saying is that it has not
  # happened yet: on a fresh installation, or one still inside its first
  # interval, that is simply "no cycle has reached this repository yet"; only
  # once a full interval has elapsed does a still-missing label mean the token
  # cannot create labels, which nothing else would tell you. ROLE "review" is
  # the exception and says so: the review pipeline ensures its own repository's
  # `pr_label` unconditionally, immediately before the review it is about to
  # run (`docs/spec/review/requirements.md` R5.0b), so there is no interval to
  # quote there — the next review of that repository is the whole answer.
  # REVIEW_PR_LABEL (optional) is this repository's own resolved
  # repository_review pr_label (issue #342) — only ROLE "review" needs it;
  # see lib/labels.sh's labels_catalogue for why it can no longer be derived
  # from the config alone.
  check_repo_labels() {
    local slug="$1" role="$2" review_pr_label="${3:-}" repo_labels label
    local interval_hours whole_hours creates
    if [[ "$role" == "review" ]]; then
      creates="the next review of this repo creates it (lib/labels.sh), which is not rate-limited"
    else
      interval_hours="$(cfg '.labels_ensure_interval_hours')"
      # Truncated to whole hours exactly as `labels_ensure_stamped` reads it
      # (lib/labels.sh), so a schema-valid `24.0` — or a `0.0` that disables
      # the rate limit — is described here the way it will actually behave.
      whole_hours="${interval_hours%%.*}"
      if [[ "$whole_hours" =~ ^[0-9]+$ ]] && (( whole_hours == 0 )); then
        creates="the next cycle that gathers this repo creates it (lib/labels.sh), on that cycle — the rate limit is disabled"
      else
        creates="the next cycle that gathers this repo creates it (lib/labels.sh), within $interval_hours hours"
      fi
    fi
    if ! repo_labels="$(gh api "repos/$slug/labels" --paginate --jq '.[].name' 2>/dev/null)"; then
      return 1
    fi
    local catalogued=()
    while IFS=$'\t' read -r label _ _; do
      [[ -n "$label" ]] || continue
      catalogued+=("${label,,}")
      grep -qixF -- "$label" <<<"$repo_labels" \
        || warn "$slug has no \"$label\" label — $creates; if it is still absent after that has passed, this token may not create labels"
    done < <(labels_catalogue "$config_file" "$schema_file" "$role" "$review_pr_label")

    # `label_prefix` (default `pw::`) is what target's own MODE full grants
    # full CRUD, deletion included: `labels_reconcile_role` deletes any
    # existing PREFIX-named label the catalogue above does not name
    # (lib/labels.sh). Checked only for role "target" — the one catalogue call
    # that reconciles with MODE full at all; "review"/"escalation" reconcile
    # colour/description drift but never delete (lib/labels.sh's own comment
    # on `labels_reconcile`), so a stray prefixed label there is inert. TD-
    # PPagop-26082809's own hazard: a short or generic `label_prefix` (e.g.
    # `"b"`) would silently pull an unrelated, uncatalogued human label (e.g.
    # `bug`) into the delete scope the next time this repository is
    # reconciled — checked live, against this repository's actual labels,
    # since no static constraint on `label_prefix` alone can know what a
    # given repository already has.
    if [[ "$role" == "target" ]]; then
      local prefix
      prefix="$(cfg '.label_prefix // ""')"
      if [[ -n "$prefix" ]]; then
        local existing matched c
        while IFS= read -r existing; do
          [[ -n "$existing" ]] || continue
          [[ "${existing,,}" == "${prefix,,}"* ]] || continue
          matched=0
          for c in ${catalogued[@]+"${catalogued[@]}"}; do
            [[ "$c" == "${existing,,}" ]] && { matched=1; break; }
          done
          if (( ! matched )); then
            fail "$slug already has a \"$existing\" label matching label_prefix (\"$prefix\") that no catalogued label names — labels_reconcile_role's MODE full delete pass (requirement 6a) would remove it, and every issue/PR carrying it, the next time this repository is reconciled"
          fi
        done <<<"$repo_labels"
      fi
    fi
    return 0
  }

  # Write access is a separate call from the label read above: a token can
  # list a repository's labels while unable to push to it (fine-grained PATs
  # commonly split read and write this way), and that gap is exactly what
  # costs a cycle its work — it claims an item, implements it, and only then
  # discovers the push fails. `.permissions` is present only on requests
  # `gh` makes as an authenticated user, so an absent field is a fact about
  # what the API told this token, not evidence the token lacks push access —
  # hence `skip`, never `fail`, when it is missing.
  #
  # One helper for every repository's write-access verdict — target, review
  # and state_repo alike — so the three call sites cannot drift apart on what
  # counts as ok/fail/skip, the way a hand-rolled state_repo check once did:
  # its own `push == false || push == null` collapsed both into `fail`,
  # reporting a token that merely can't be asked as one that can't push.
  #
  # **`.permissions` answers for a PAT and only for a PAT** (agent-ops#1397).
  # Asked with a forge authoring App installation token, GitHub returns the
  # object present but every member false —
  # `{"admin":false,"maintain":false,"pull":false,"push":false,"triage":false}`
  # — whatever that installation was actually granted. `pull: false` on a read
  # that has just succeeded is what gives it away: the field is not a report
  # on this token at all. Since the Author App went live (#1396) the seam
  # leaves `GH_TOKEN` empty in PID 1's environment, so every cron child's `gh`
  # mints through the App and every repository read `push == false` — which
  # this check turned into seven `fail`s per node on all four nodes at once,
  # against a token that was pushing pull requests the whole time. That
  # fleet-wide uniformity is the #1071 signature, and it was the reader.
  #
  # So the question is asked of whichever source can answer it for the
  # identity the transport will actually present:
  #
  #   - **PAT** (`GH_TOKEN` set, or no App configured): `.permissions.push`,
  #     exactly as before. A fine-grained PAT really does split read from
  #     write this way, and this is still the only place that shows it.
  #   - **App**: the installation's own record — `contents: write` (what it
  #     may do) *and* the repository selection covering this slug (where it
  #     may do it). Both are owner acts, invisible to config.json, and a
  #     `selected` installation that leaves a configured repository out is a
  #     genuine "claims work here and loses it at push" this must still fail.
  #
  # `archived` is read from the same response for both paths: that one is a
  # fact about the repository, which the App token reads perfectly well.
  check_repo_access() {
    local slug="$1" ok_msg="${2:-is writable — the token can push claim branches}" \
          fail_msg="${3:-is readable but not writable with this token — a cycle would claim work here and lose it at push}" \
          unreachable_msg="${4:-is unreachable with this token — cannot confirm write access}" \
          json push archived
    if ! json="$(gh api "repos/$slug" --jq '{push: .permissions.push, archived: (.archived // false)}' 2>/dev/null)"; then
      fail "$slug $unreachable_msg"
      return
    fi
    archived="$(jq -r '.archived' <<<"$json" 2>/dev/null)"
    push="$(jq -r '.push' <<<"$json" 2>/dev/null)"
    if [[ "$archived" == "true" ]]; then
      fail "$slug is archived — no branch can be pushed to it, whatever the token's permissions"
      return
    fi
    if check_repo_access_is_app "$slug"; then
      check_repo_access_app "$slug" "$ok_msg" "$fail_msg"
    elif [[ "$push" == "true" ]]; then
      ok "$slug $ok_msg"
    elif [[ "$push" == "false" ]]; then
      fail "$slug $fail_msg"
    else
      skip "$slug's write permission is not visible to this token (no .permissions field) — cannot confirm push access"
    fi
  }

  # Whether a `gh` call this run makes about SLUG will present the forge
  # authoring App's installation token rather than a PAT. The three
  # conditions are lib/gh-shim.sh's `gh_shim_resolve_token`'s own, in its
  # order — an explicit `GH_TOKEN` passes through the shim untouched, the
  # credential-present gate is owner-less there too, and a mint that fails
  # degrades to the PAT — so this can never report on an identity other than
  # the one the transport actually presented for the read above. Asking it
  # per slug rather than once is what keeps a fleet whose owners resolve to
  # different installations honest; `author_token_get` serves a cached token
  # per installation, so the repetition costs no extra mint.
  check_repo_access_is_app() {
    local owner="${1%%/*}" token
    [[ -z "${GH_TOKEN:-}" ]] || return 1
    # shellcheck disable=SC2119 # "is this identity configured at all", exactly as the shim's own gate asks it
    author_token_credential_present || return 1
    token="$(author_token_get "" "$owner" 2>/dev/null)" && [[ -n "$token" ]]
  }

  # The App path's verdict, memoised per installation: two owners on one
  # installation are one pair of reads, and the same owner's several
  # repositories cost nothing after the first. Both reads are JWT- or
  # installation-signed calls this check would otherwise repeat per
  # repository.
  #
  # Unreadable is a `skip`, never a `fail`, on exactly the reasoning the
  # absent-`.permissions` branch above already follows and the Approver's own
  # repository-selection read follows (agent-ops#721): a network failure must
  # never be able to mint the "this token cannot push here" verdict that an
  # owner act is the only fix for.
  declare -A cra_perm_readable=()   # installation id -> 1/0, was the grant readable
  declare -A cra_perm_contents=()   # installation id -> the live `contents` grant
  declare -A cra_repos_readable=()  # installation id -> 1/0, was the selection readable
  declare -A cra_repos_list=()      # installation id -> covered slugs, or the word `all`
  check_repo_access_app() {
    local slug="$1" ok_msg="$2" fail_msg="$3" inst perms_json contents list
    # A second `local`, deliberately: within one `local` an assignment cannot
    # read a name the same statement is declaring, so `owner="${slug%%/*}"`
    # beside `slug="$1"` would silently take whatever `slug` the *caller's*
    # scope held (SC2318).
    local owner="${slug%%/*}"
    inst="$(author_token_installation_for_owner "$owner" 2>/dev/null)" || inst=""
    if [[ -z "$inst" ]]; then
      # Unreachable in practice — `check_repo_access_is_app` only returns
      # true after a mint against this very owner succeeded — but a verdict
      # that silently read an empty installation id would be worse than one
      # that says it could not be made.
      skip "$slug's write access with the forge authoring App — no installation is configured for $owner, so its grant could not be read"
      return
    fi
    if [[ -z "${cra_perm_readable[$inst]:-}" ]]; then
      if perms_json="$(author_token_installation_permissions "$owner" 2>/dev/null)"; then
        cra_perm_readable[$inst]=1
        cra_perm_contents[$inst]="$(jq -r '.contents // ""' <<<"$perms_json" 2>/dev/null)" \
          || cra_perm_contents[$inst]=""
      else
        cra_perm_readable[$inst]=0
      fi
    fi
    if (( ! cra_perm_readable[$inst] )); then
      skip "$slug's write access with the forge authoring App — GitHub did not answer /app/installations/<id>, or the response could not be read, for the installation for $owner (id $inst); \`gh\` reports \`.permissions\` all false for an App whatever the grant, so there is nothing else to read it from (agent-ops#1397)"
      return
    fi
    contents="${cra_perm_contents[$inst]}"
    if [[ "$contents" != "write" ]]; then
      fail "$slug $fail_msg — the forge authoring App installation for $owner (id $inst) is granted contents:${contents:-none}, and pushing a branch needs contents:write; only the installer can regrant it (owner act)"
      return
    fi
    if [[ -z "${cra_repos_readable[$inst]:-}" ]]; then
      if list="$(author_token_installation_repositories "$owner" 2>/dev/null)"; then
        cra_repos_readable[$inst]=1
        cra_repos_list[$inst]="$list"
      else
        cra_repos_readable[$inst]=0
      fi
    fi
    if (( ! cra_repos_readable[$inst] )); then
      skip "$slug's write access with the forge authoring App — its installation for $owner (id $inst) carries contents:write, but GitHub did not answer /installation/repositories, or the listing came back incomplete, so whether the selection covers this repository is unconfirmed"
      return
    fi
    list="${cra_repos_list[$inst]}"
    if [[ "$list" == "all" ]] || grep -qixF -- "$slug" <<<"$list"; then
      ok "$slug $ok_msg"
    else
      fail "$slug $fail_msg — the forge authoring App installation for $owner (id $inst) carries contents:write, but its repository selection does not cover this repository; only the installer can add it to the selection (owner act)"
    fi
  }

  # requirement 39g: the Refiner's Priority triage duty (issue #414) depends
  # on a `Priority` `IssueFieldSingleSelect` this token can read, carrying
  # all four band names — nothing else here would tell an operator that duty
  # is silently doing nothing in a repository. Checked only where the issues
  # source is actually configured, the same gate the cycle's own gather uses
  # (`startswith("issues")`, agent-cycle.sh), since a repository that never
  # gathers issues has nothing for the duty to act on either way. That gate
  # has to be the prefix and not `== "issues"`: the source is one source at
  # four ranks and the schema's `sources` enum offers only the four banded
  # tokens (`issues:urgent` … `issues:low`), so an equality test against the
  # bare name matches no valid configuration at all and this check would
  # never run.
  check_priority_field() {
    local slug="$1" field_json
    if field_json="$(issue_priority_field_ids "$slug" 2>/dev/null)"; then
      if issue_priority_options_complete "$field_json"; then
        ok "$slug's Priority field is readable and carries all four bands"
      else
        warn "$slug's Priority field is readable but is missing one of Urgent/High/Medium/Low — the Refiner's triage duty can band only the options actually present"
      fi
    else
      warn "$slug exposes no readable Priority field to this token — the Refiner's triage duty (and requirement 15e's own ranking) silently treats every issue as Medium here"
    fi
  }

  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    if check_repo_labels "$slug" target; then
      ok "$slug is readable"
    else
      fail "$slug is unreachable with this token — a repository the pipeline cannot read is a work source that silently reports no work"
    fi
    check_repo_access "$slug"
    if jq -e --arg s "$slug" \
         '(.repos[] | select(.slug == $s) | .sources // []) | any(startswith("issues"))' \
         <<<"$DEFAULTED_CONFIG" >/dev/null 2>&1; then
      check_priority_field "$slug"
    fi
  done < <(cfg '.repos[]?.slug // empty')

  # requirement 38's ruleset dependency (agent-ops#391): GitHub computes
  # `reviewDecision` against the base branch's *required* approving review
  # count, and where a repository's own ruleset sets that to 0, the field
  # never becomes `APPROVED` however many humans approve — reviewDecision
  # stayed empty on every agent-ops pull request regardless of approvals,
  # while poetic and poetic-fiddle (both requiring 1) behaved as expected.
  # `_handoff_pr_approved` (lib/handoff.sh) derives requirement 38c's own
  # "approved" verdict from the reviews list instead, so the nudge no longer
  # depends on this setting — but it cost a cross-repo investigation to find
  # in the first place, purely because nothing reported it. One read per
  # repository (plus one per candidate ruleset, the same shape the
  # closing-keyword check below already uses) turns it into a fact reported
  # here rather than rediscovered the same way again.
  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    if ! ruleset_repo_json="$(gh api "repos/$slug/rulesets" 2>/dev/null)"; then
      skip "$slug's default-branch ruleset — repos/$slug/rulesets is not reachable with this token"
      ra_ruleset_readable[$slug]=0
      continue
    fi
    ra_ruleset_readable[$slug]=1
    required_count="" found_pr_rule=0 require_code_owner=0 dismiss_stale_ok=1 bypass_count=0
    while IFS= read -r ruleset_id; do
      [[ -n "$ruleset_id" ]] || continue
      ruleset_detail="$(gh api "repos/$slug/rulesets/$ruleset_id" 2>/dev/null)" || continue
      [[ "$(jq -r '(.conditions.ref_name.include // []) | any(. == "~DEFAULT_BRANCH")' <<<"$ruleset_detail" 2>/dev/null)" == "true" ]] \
        || continue
      count="$(jq -r '[.rules[]? | select(.type == "pull_request")
                       | .parameters.required_approving_review_count] | max // empty' \
                <<<"$ruleset_detail" 2>/dev/null)"
      # A count this cannot do arithmetic on is no count at all: `max` of an
      # empty list is `null`, dropped by `// empty` above, and anything else
      # non-numeric would silently evaluate as `0` in the comparison below —
      # the one value that changes the verdict.
      [[ "$count" =~ ^[0-9]+$ ]] || continue
      # The *strictest* applicable rule wins, not the last one the API
      # happened to return. Where two active rulesets both target the default
      # branch and both carry a `pull_request` rule, GitHub enforces the
      # higher `required_approving_review_count`, so reporting whichever came
      # last could `warn` "reviewDecision never becomes APPROVED here" about a
      # repository where a second ruleset requires 1 and it does. Every target
      # repository has exactly one such ruleset today — agent-ops's second
      # active branch ruleset (the agent-ops#261 nudge-test vehicle) targets
      # `refs/heads/nudge-test/base`, not `~DEFAULT_BRANCH`, and is excluded
      # above — so this is correctness in general rather than a live fix.
      if [[ -z "$required_count" ]] || (( count > required_count )); then
        required_count="$count"
      fi
      found_pr_rule=1
      # D18 §5.3: `agent-merges-routine` and above retires code-owner review
      # (an App cannot satisfy it, and keeping it would re-summon the human
      # review the level exists to retire) — read in the same pass as the
      # count above, since it comes off the same `pull_request` rule and a
      # second walk of the same rulesets would double the API calls for no
      # new information. Any active rule on the default branch still
      # requiring it is enough; GitHub enforces the union of active rules,
      # not just the strictest one on this particular parameter.
      [[ "$(jq -r '[.rules[]? | select(.type == "pull_request")
                    | .parameters.require_code_owner_review] | any' \
                <<<"$ruleset_detail" 2>/dev/null)" == "true" ]] && require_code_owner=1
      # D18 Stage 3 (agent-ops#575): a stale review — one left over from
      # before the pull request's last push — must not still count once the
      # code has moved; without dismiss_stale_reviews_on_push a landed
      # Approver review from an earlier commit stays valid forever. Read off
      # the same `pull_request` rule and the same active-default-branch pass
      # as the two checks above, for the same reason: a second walk of the
      # same rulesets would double the API calls for no new information. Any
      # active rule reporting it *off* (or unset, GitHub's own default) is
      # enough to fail this precondition — the union-of-active-rules
      # reasoning above runs the other way here, since what is wanted is
      # universal coverage, not any one rule opting in.
      [[ "$(jq -r '[.rules[]? | select(.type == "pull_request")
                    | (.parameters.dismiss_stale_reviews_on_push // false)] | all' \
                <<<"$ruleset_detail" 2>/dev/null)" == "true" ]] || dismiss_stale_ok=0
      # A ruleset's own bypass_actors (its own field, not a rule parameter)
      # names identities that can push straight past every rule it declares,
      # the Approver gate included — a precondition on the ruleset as a
      # whole, summed across every active default-branch ruleset this
      # repository carries.
      this_bypass="$(jq -r '(.bypass_actors // []) | length' <<<"$ruleset_detail" 2>/dev/null)"
      [[ "$this_bypass" =~ ^[0-9]+$ ]] && bypass_count=$(( bypass_count + this_bypass ))
    done < <(jq -r '.[] | select(.target == "branch" and .enforcement == "active") | .id' \
              <<<"$ruleset_repo_json" 2>/dev/null)
    ra_found_pr_rule[$slug]=$found_pr_rule
    ra_required_count[$slug]="$required_count"
    ra_require_code_owner[$slug]=$require_code_owner
    ra_dismiss_stale_ok[$slug]=$dismiss_stale_ok
    ra_bypass_count[$slug]=$bypass_count
    if ((! found_pr_rule)); then
      skip "$slug's default branch has no active ruleset requiring approving reviews — cannot report requirement 38's dependency (branch protection set outside a ruleset is not read here)"
    elif [[ "$required_count" == "0" ]]; then
      warn "$slug's default-branch ruleset requires 0 approving reviews — reviewDecision never becomes APPROVED here, however many humans approve (agent-ops#391); requirement 38c derives approval from the reviews list instead, so this is informational, not a requirement 38 fault"
    else
      ok "$slug's default-branch ruleset requires $required_count approving review(s) — reviewDecision reaches APPROVED normally"
    fi

    # D18 §5.3 (requirement 2.3b): at `agent-merges-routine` or above the
    # Approver App is meant to be the one identity clearing the pull_request
    # rule — an App cannot satisfy a code-owner requirement, so a ruleset
    # still demanding one would strand every pull request at that level
    # regardless of what the App itself does. Judged against this
    # repository's own *configured* level (top-level key, or its own
    # override) rather than the kill-switch-adjusted effective one: a switch
    # that is merely standing the ladder down today must not hide a
    # combination that breaks the moment someone clears it. At or above the
    # routine tier the pairing reports both ways — the `ok` is the only
    # positive evidence the ruleset was actually read at the one level where
    # that matters; below it the check stays silent rather than narrate a
    # pairing that does not apply to an operator at `human`.
    if ((found_pr_rule)); then
      ma_level="$(merge_autonomy_configured_level "$DEFAULTED_CONFIG" "$slug")"
      ma_rank="$(merge_autonomy_rank "$ma_level" 2>/dev/null || printf 0)"
      routine_rank="$(merge_autonomy_rank agent-merges-routine)"
      if [[ "$ma_rank" =~ ^[0-9]+$ ]] && (( ma_rank >= routine_rank )); then
        if ((require_code_owner)); then
          fail "$slug's merge_autonomy is \"$ma_level\" but its default-branch ruleset still requires code-owner review — the Approver App cannot satisfy that, and no pull request at this level would ever clear the gate (D18 §5.3)"
        else
          ok "$slug's merge_autonomy is \"$ma_level\" and its default-branch ruleset requires no code-owner review — the Approver App can clear the pull_request rule (D18 §5.3)"
        fi
        # D18 Stage 3 (agent-ops#575): the two remaining ruleset preconditions
        # a repository needs before this level's forge configuration is
        # trustworthy — stale-review dismissal, and no bypass actor able to
        # skip the gate outright.
        if ((dismiss_stale_ok)); then
          ok "$slug's merge_autonomy is \"$ma_level\" and its default-branch ruleset dismisses stale reviews on push — an Approver review cannot outlive the commit it reviewed (D18 Stage 3, agent-ops#575)"
        else
          fail "$slug's merge_autonomy is \"$ma_level\" but its default-branch ruleset does not dismiss stale reviews on push — a pull request could land on an Approver review left over from before its last change (D18 Stage 3, agent-ops#575)"
        fi
        if (( bypass_count > 0 )); then
          fail "$slug's merge_autonomy is \"$ma_level\" but its default-branch ruleset names $bypass_count bypass actor(s) — a bypass actor can land a pull request around the Approver gate entirely (D18 Stage 3, agent-ops#575)"
        else
          ok "$slug's merge_autonomy is \"$ma_level\" and its default-branch ruleset names no bypass actor — nothing can land around the Approver gate (D18 Stage 3, agent-ops#575)"
        fi
      fi
    fi
  done < <(cfg '.repos[]?.slug // empty')

  # agent-ops#532 (D18 WI-7 follow-up): `landing_arm`'s no-queue fallback is
  # `gh pr merge --auto --squash`, a call that needs *two* of the
  # repository's own merge settings, not one — `allow_auto_merge` and
  # `allow_squash_merge` — and which GitHub refuses outright when either is
  # off, neither of them something `merge_autonomy` itself validates. A
  # repository that merges by rebase or merge commit is an ordinary
  # configuration, so checking only the first would hand exactly that
  # installation a green all-clear on the very failure mode this check
  # exists to catch. Below the routine tier `landing_arm` is unreachable at
  # all, so the check stays silent there; judged against each repository's
  # *configured* level, the same "an operator raising the level later must
  # not discover this for the first time as a stuck landing-refused loop"
  # reasoning the pairing check above already uses.
  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    aam_level="$(merge_autonomy_configured_level "$DEFAULTED_CONFIG" "$slug")"
    aam_rank="$(merge_autonomy_rank "$aam_level" 2>/dev/null || printf 0)"
    aam_routine_rank="$(merge_autonomy_rank agent-merges-routine)"
    if [[ ! "$aam_rank" =~ ^[0-9]+$ ]] || (( aam_rank < aam_routine_rank )); then
      continue
    fi

    if ! aam_repo_json="$(gh api "repos/$slug" --jq '{auto: .allow_auto_merge, squash: .allow_squash_merge, default_branch: .default_branch}' 2>/dev/null)"; then
      skip "$slug's merge-settings/merge-queue pairing — repos/$slug is not reachable with this token"
      continue
    fi
    aam_auto="$(jq -r '.auto' <<<"$aam_repo_json" 2>/dev/null)"
    aam_squash="$(jq -r '.squash' <<<"$aam_repo_json" 2>/dev/null)"
    aam_default_branch="$(jq -r '.default_branch' <<<"$aam_repo_json" 2>/dev/null)"
    if [[ -z "$aam_default_branch" || "$aam_default_branch" == "null" ]]; then
      skip "$slug's merge-settings/merge-queue pairing — repos/$slug did not report a default_branch"
      continue
    fi
    # The one read in this loop that is a `fail` rather than a `skip`, and
    # deliberately not covered by "never fail for what this run could not
    # check" (the rule the consolidated verdict below still follows). The
    # two skips above are visibility gaps: `repos/$slug` carries the merge
    # settings only for a token with admin sight of them, so not seeing them
    # says something about the token, not about the repository. This read is
    # different in kind on both counts. It is not admin-gated — and by the
    # time control reaches here the check above has *already* established
    # that this token can read `repos/$slug`, so a failure now cannot be a
    # visibility gap. And it is not an inspection of configuration from the
    # outside: `merge_queue_for_branch` is the identical call `landing_arm`
    # makes as its own gate 7, at a level this loop only runs at because
    # landing is armed. So a failure here is not "unconfirmed", it is the
    # landing path demonstrated broken — the failure to read *is* the
    # observation, which is exactly the case the rule was never about.
    #
    # This is not hypothetical: GitHub moved `mergeMethod`/`mergingStrategy`
    # off `MergeQueue` on 2026-08-23, `merge_queue_for_branch` failed on
    # every call for six days, and `landing_arm` refused every arming
    # attempt the fleet made. Both this line and the consolidated verdict
    # were `skip`s, and `write_unattended_status` records skips as a bare
    # count with no messages — so the hourly pass went on writing
    # `verdict: "ok"` throughout, and nothing on the dashboard could have
    # said why (TD-PPagop-26082930).
    if ! aam_queue_json="$(merge_queue_for_branch "$slug" "$aam_default_branch")"; then
      fail "$slug's merge_autonomy is \"$aam_level\" but $aam_default_branch's merge-queue state could not be read — landing_arm makes this same read as its own gate 7 and refuses every landing it cannot answer, so landing is down for $slug until this reads again; check the GraphQL query in lib/merge-queue.sh against GitHub's current schema, and this token's reach to $slug"
      continue
    fi

    # Sort the two settings into "read as a definite `false`" and "not
    # reported at all", so the verdict chain below can test the first before
    # the second: an unreadable sibling must never mask a setting doctor did
    # read as off. Both are classified only once the queue read has already
    # reported no queue, since that is the one branch whose verdict either
    # value changes. `repos/$slug` carries these keys only for a token with
    # admin visibility of the repository's merge settings — verified live
    # 2026-08-18: the same token that reads `true` for both on
    # Poetic-Poems/agent-ops (where it is an admin) gets neither key at all
    # from cli/cli. `jq -r` renders that absence as the string `null`, which
    # is *unknown*, not `false`: reading it as `false` would fail an
    # installation, exit code and all, for a setting doctor never got to see.
    # Unreadable is a skip, exactly as an unreachable repository above is
    # — but *not* as an unreadable merge-queue state is: that one fails, for
    # the reasons its own comment above gives.
    aam_off=""
    aam_unknown=""
    for aam_pair in "allow_auto_merge:$aam_auto" "allow_squash_merge:$aam_squash"; do
      aam_key="${aam_pair%%:*}"
      aam_value="${aam_pair#*:}"
      if [[ "$aam_value" == "false" ]]; then
        aam_off="${aam_off:+$aam_off and }$aam_key"
      elif [[ "$aam_value" != "true" ]]; then
        aam_unknown="${aam_unknown:+$aam_unknown and }$aam_key"
      fi
    done

    if [[ "$aam_queue_json" != "null" ]]; then
      ok "$slug's merge_autonomy is \"$aam_level\" and $aam_default_branch carries an active merge queue — landing_arm enqueues regardless of allow_auto_merge and allow_squash_merge"
      ra_merge_path_ok[$slug]=1
    elif [[ -n "$aam_off" ]]; then
      fail "$slug's merge_autonomy is \"$aam_level\" with no merge queue on $aam_default_branch and $aam_off disabled — landing_arm's no-queue fallback, gh pr merge --auto --squash, would be refused outright; enable $aam_off on $slug or adopt a merge queue on $aam_default_branch"
      ra_merge_path_ok[$slug]=0
    elif [[ -n "$aam_unknown" ]]; then
      skip "$slug's merge-settings/merge-queue pairing — $aam_default_branch carries no merge queue and repos/$slug did not report $aam_unknown (this token cannot see $slug's merge settings)"
      ra_merge_path_ok[$slug]=-1
    else
      # Deliberately claims only what was read. Repository settings are a
      # necessary condition for the fallback call, not a sufficient one —
      # agent-ops#553 is open on whether GitHub accepts `--auto` at all for a
      # pull request `run_landing_stage` has already established as mergeable
      # — so this states the settings and stops there.
      ok "$slug's merge_autonomy is \"$aam_level\" with no merge queue on $aam_default_branch, but allow_auto_merge and allow_squash_merge are both enabled — no repository setting refuses landing_arm's no-queue fallback"
      ra_merge_path_ok[$slug]=1
    fi
  done < <(cfg '.repos[]?.slug // empty')

  # D18 Stage 3 (agent-ops#575, #721, #913): the Approver App installation's
  # actual granted permissions and repository selection, read live rather
  # than assumed from approver_app_id alone — an installation can be
  # re-scoped through GitHub's own consent screen at any time, entirely
  # outside config.json. Exactly three permissions are needed, no more and no
  # less: contents:write (push a review's own comments and, at
  # agent-merges-routine+, land), metadata:read (read the repository at all)
  # and pull_requests:write (submit the review).
  #
  # One App may hold several installations, one per repository owner
  # (agent-ops#913: a repository's own owner resolves to its installation id
  # via lib/approver-token.sh's approver_token_installation_id_for, from
  # PULLWRIGHT_APPROVER_INSTALLATION_IDS falling back to
  # PULLWRIGHT_APPROVER_INSTALLATION_ID) — so both reads happen once per
  # *distinct installation id*, not once fleet-wide: two owners sharing one
  # installation cost one read each, not two, and an owner with neither
  # variable naming it is a `fail` right here, naming the owner and both
  # variables, rather than a silent skip. The loop runs from `agent-approves`
  # upward (agent-ops#1060): a repository at `human` is skipped before its
  # owner is even resolved, the same convention the readiness verdict below
  # already follows. Gated the same way the runtime-credential check above is
  # (component 14's ma_above_human, and only once the credential is present
  # enough to ask; an absent credential is already warned about there, and
  # asking again here would only fail the same way a second time).
  declare -A ait_installation_id=()  # owner (lowercased) -> resolved installation id
  declare -A ait_perm_verdict=()     # installation id -> ok|fail|unknown
  declare -A ait_repos_list=()       # installation id -> "all" or newline-separated slugs
  declare -A ait_repos_readable=()   # installation id -> 0|1
  ait_owners_seen=$'\n'
  while IFS= read -r ait_slug; do
    [[ -n "$ait_slug" ]] || continue

    # `human` (rank 0) is skipped *before* the owner de-duplication below,
    # not after (agent-ops#1060, owner decision (a) on #1064). Such a
    # repository never mints an Approver token — `run_approver_stage` returns
    # before any credential read — so demanding an installation for it would
    # fail a whole doctor run over configuration that is idle by choice
    # rather than contradictory by construction, and would spend both live
    # GitHub reads on an installation only a `human`-level repository names.
    # The order matters on its own account: marking the owner seen first and
    # skipping after would leave an owner whose *first* listed repository is
    # at `human` and whose second is at `agent-approves` unresolved, and the
    # readiness verdict below would then `fail` that second repository for a
    # variable that is set.
    ait_level="$(merge_autonomy_configured_level "$DEFAULTED_CONFIG" "$ait_slug")"
    ait_rank="$(merge_autonomy_rank "$ait_level" 2>/dev/null || printf 0)"
    [[ "$ait_rank" =~ ^[0-9]+$ ]] || continue
    (( ait_rank >= 1 )) || continue

    ait_owner="${ait_slug%%/*}"
    ait_owner_key="$(printf '%s' "$ait_owner" | tr '[:upper:]' '[:lower:]')"
    case "$ait_owners_seen" in *$'\n'"$ait_owner_key"$'\n'*) continue ;; esac
    ait_owners_seen+="$ait_owner_key"$'\n'

    # shellcheck disable=SC2119 # fleet-wide check, deliberately no owner argument
    if ! (( ma_above_human )) || ! approver_token_credential_present; then
      continue
    fi

    if ! ait_id="$(approver_token_installation_id_for "$ait_owner")" || [[ -z "$ait_id" ]]; then
      fail "no Approver App installation is configured for $ait_owner — set PULLWRIGHT_APPROVER_INSTALLATION_IDS (a JSON map naming $ait_owner) or PULLWRIGHT_APPROVER_INSTALLATION_ID as the fleet-wide default (D18 Stage 3, agent-ops#913)"
      continue
    fi
    ait_installation_id[$ait_owner_key]="$ait_id"

    if [[ -z "${ait_perm_verdict[$ait_id]:-}" ]]; then
      ait_perm_verdict[$ait_id]="unknown"
      if perms_json="$(approver_token_installation_permissions "$ait_owner" 2>/dev/null)"; then
        # jq's own exit status decides, never the emptiness of its output.
        # `approver_token_installation_permissions` rejects only an absent or
        # empty `.permissions`, so a response body whose `permissions` is a
        # scalar rather than an object reaches this comparison and makes
        # `keys_unsorted` an error; discarding that status and reading the
        # resulting empty string as "no gap" would print the exact all-clear
        # this check exists to withhold (agent-ops#575). A comparison that
        # could not be made is unreadable, which is the `skip` below.
        perms_readable=1
        perms_gap="$(jq -rn --argjson want '{"contents":"write","metadata":"read","pull_requests":"write"}' \
                     --argjson got "$perms_json" '
          ($want | keys_unsorted) as $wanted
          | ($got  | keys_unsorted) as $granted
          | ([$wanted[] | select(($got[.] // "") != $want[.])
              | if ($got[.] // "") == "" then "\(.) missing" else "\(.) is \($got[.]), needs \($want[.])" end]
            + [$granted[] | select(($want[.] // "") == "") | "\(.) granted but not required"]
            ) as $problems
          | ($problems | join("; "))
        ' 2>/dev/null)" || perms_readable=0
        if (( ! perms_readable )); then
          skip "the Approver App installation's live permissions — GitHub answered /app/installations/<id>, but its \`permissions\` came back in a shape this run could not compare against what the fleet needs (D18 Stage 3, agent-ops#575) — the installation for $ait_owner (id $ait_id)"
        elif [[ -z "$perms_gap" ]]; then
          ok "the Approver App installation carries exactly contents:write, metadata:read and pull_requests:write (D18 Stage 3, agent-ops#575) — the installation for $ait_owner (id $ait_id)"
          ait_perm_verdict[$ait_id]="ok"
        else
          fail "the Approver App installation's live permissions do not match what this fleet needs: $perms_gap — an owner act, only the installer can regrant them (D18 Stage 3, agent-ops#575) — the installation for $ait_owner (id $ait_id)"
          ait_perm_verdict[$ait_id]="fail"
        fi
      else
        skip "the Approver App installation's live permissions — GitHub did not answer /app/installations/<id>, or the response could not be read (network failure, or PULLWRIGHT_APPROVER_INSTALLATION_ID/PULLWRIGHT_APPROVER_INSTALLATION_IDS/PULLWRIGHT_APPROVER_APP_ID do not name a real installation) — the installation for $ait_owner (id $ait_id)"
      fi
    fi

    # The same installation's *repository selection* (D18 Stage 3,
    # agent-ops#721). Permissions say what the App may do; the selection says
    # where it may do it, and an installation scoped to `selected` can leave
    # a configured repository out with nothing in config.json the wiser — a
    # readiness verdict that checked only the permissions would report
    # "fully supported" over an App that cannot see the repository at all.
    # `all` is the whole-account selection, in which case every repository
    # on that account is covered by construction. Unreadable is left
    # unset/0 and reported per repository as unconfirmed, never as "not
    # covered": a repository the App genuinely cannot see is a `fail` and an
    # owner act, and no network failure should ever be able to mint one of
    # those.
    if [[ -z "${ait_repos_readable[$ait_id]:-}" ]]; then
      if ait_list="$(approver_token_installation_repositories "$ait_owner" 2>/dev/null)"; then
        ait_repos_list[$ait_id]="$ait_list"
        ait_repos_readable[$ait_id]=1
      else
        ait_repos_readable[$ait_id]=0
        skip "which repositories the Approver App installation covers — GitHub did not answer /installation/repositories, or the listing came back incomplete (D18 Stage 3, agent-ops#721) — the installation for $ait_owner (id $ait_id)"
      fi
    fi
  done < <(cfg '.repos[]?.slug // empty')

  # --- D18 Stage 3 (#575): one consolidated autonomy-readiness verdict per
  # repository, gathering every forge precondition above into the one
  # question an operator raising a repository's level actually has: is its
  # *configured* merge_autonomy something its forge configuration can
  # actually support right now, and if not, exactly which precondition is
  # missing and whether only a repository/org admin can fix it (an "owner
  # act") or this fleet's own config.json is (a "configuration error"). A
  # repository configured above what its forge supports is a doctor `fail`,
  # never a `warn`: the pipeline would raise approvals or land pull requests
  # nobody has verified the forge can actually clear. Below `agent-approves`
  # (`human`) there is nothing to verify, so the check stays silent there,
  # the same convention every per-repository pairing check above already
  # follows. A precondition this run could not evaluate — an unreachable
  # ruleset, an unreadable merge setting, an unconfirmed installation
  # permission — is never read as a gap: it is named separately as
  # "unconfirmed", and only turns the verdict into a `skip` ("readiness could
  # not be fully confirmed") when nothing else is definitely missing, never a
  # `fail` for something this run simply could not check.
  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    ra_level="$(merge_autonomy_configured_level "$DEFAULTED_CONFIG" "$slug")"
    ra_rank="$(merge_autonomy_rank "$ra_level" 2>/dev/null || printf 0)"
    ra_routine_rank="$(merge_autonomy_rank agent-merges-routine)"
    [[ "$ra_rank" =~ ^[0-9]+$ ]] || continue
    (( ra_rank >= 1 )) || continue

    missing=()
    unconfirmed=()
    [[ -n "$approver_app_id" ]] || missing+=("approver_app_id is not set (configuration error)")
    [[ -n "$approver_model_default_cfg" ]] || missing+=("approver_model_default is not set (configuration error)")

    if (( ra_rank >= ra_routine_rank )); then
      if [[ "${ra_ruleset_readable[$slug]:-0}" != "1" ]]; then
        unconfirmed+=("its default-branch ruleset was not reachable with this token")
      elif [[ "${ra_found_pr_rule[$slug]:-0}" != "1" ]]; then
        missing+=("no active default-branch ruleset requires approving reviews (owner act)")
      else
        [[ "${ra_required_count[$slug]}" != "0" ]] \
          || missing+=("the ruleset requires 0 approving reviews (owner act)")
        [[ "${ra_require_code_owner[$slug]}" == "0" ]] \
          || missing+=("the ruleset still requires code-owner review (owner act)")
        [[ "${ra_dismiss_stale_ok[$slug]}" == "1" ]] \
          || missing+=("the ruleset does not dismiss stale reviews on push (owner act)")
        [[ "${ra_bypass_count[$slug]}" == "0" ]] \
          || missing+=("the ruleset names ${ra_bypass_count[$slug]} bypass actor(s) (owner act)")
      fi

      case "${ra_merge_path_ok[$slug]:-2}" in
        1) : ;;
        0) missing+=("no merge queue and allow_auto_merge/allow_squash_merge are not both enabled (owner act)") ;;
        -1) unconfirmed+=("allow_auto_merge/allow_squash_merge could not be read with this token") ;;
        # Every remaining case is an unset entry, and at this rank that can
        # only mean the merge-path pass above reached one of its own three
        # bail-and-continue paths — repos/<slug> unreachable, no
        # default_branch reported, or the merge-queue state unreadable. It
        # was attempted and could not be read, which is not the same as
        # never having been looked at, and the line above already names
        # which of the three it was. Readiness stays *unconfirmed* even for
        # the third, which reports its own `fail`: that fail is the specific,
        # actionable statement that landing is down, while this verdict
        # answers the separate question of whether the repository's forge
        # configuration supports its level — which this run genuinely did not
        # establish either way. Reporting it as `missing` instead would put
        # words in its mouth, naming settings nothing here ever read.
        *) unconfirmed+=("its merge-settings/merge-queue pairing could not be read") ;;
      esac
    fi

    # The Approver App's live permissions are a precondition from
    # agent-approves upward, not just agent-merges-routine upward:
    # pull_requests:write is what lets the App post a review at all, so a
    # narrowed installation is exactly as fatal to "agent-approves is
    # supported" as it is to "agent-merges-routine is supported". Resolve
    # *this* repository's own owner back to the installation id the loop
    # above already read once per distinct installation (agent-ops#913).
    ra_owner="${slug%%/*}"
    ra_owner_key="$(printf '%s' "$ra_owner" | tr '[:upper:]' '[:lower:]')"
    ra_installation_id="${ait_installation_id[$ra_owner_key]:-}"

    if [[ -z "$ra_installation_id" ]]; then
      # shellcheck disable=SC2119 # fleet-wide check, deliberately no owner argument
      if (( ma_above_human )) && approver_token_credential_present; then
        # A resolvable credential (app id, key, *some* installation) exists,
        # but this repository's own owner names neither
        # PULLWRIGHT_APPROVER_INSTALLATION_IDS nor the default — a
        # configuration gap this run can name outright, not merely something
        # it could not confirm.
        missing+=("no Approver App installation is configured for $ra_owner — set PULLWRIGHT_APPROVER_INSTALLATION_IDS or PULLWRIGHT_APPROVER_INSTALLATION_ID (D18 Stage 3, agent-ops#913)")
      else
        unconfirmed+=("the Approver App installation's live permissions could not be confirmed")
      fi
    else
      case "${ait_perm_verdict[$ra_installation_id]:-unknown}" in
        ok) : ;;
        fail) missing+=("the Approver App installation's live permissions do not match exactly what this fleet needs (owner act)") ;;
        *) unconfirmed+=("the Approver App installation's live permissions could not be confirmed") ;;
      esac

      # And that those permissions reach *this* repository (agent-ops#721). The
      # comparison is on the full `owner/name`, case-insensitively, because that
      # is what GitHub returns and what config.json carries; `all` short-circuits
      # it, being the whole-account selection.
      if [[ "${ait_repos_readable[$ra_installation_id]:-0}" == "1" ]]; then
        if [[ "${ait_repos_list[$ra_installation_id]}" != "all" ]] \
           && ! grep -qixF -- "$slug" <<<"${ait_repos_list[$ra_installation_id]}"; then
          missing+=("the Approver App installation does not cover $slug — add it to the installation's repository selection (owner act)")
        fi
      else
        unconfirmed+=("which repositories the Approver App installation covers could not be read")
      fi
    fi

    missing_str="$(printf '%s; ' "${missing[@]}")"; missing_str="${missing_str%; }"
    unconfirmed_str="$(printf '%s; ' "${unconfirmed[@]}")"; unconfirmed_str="${unconfirmed_str%; }"

    if (( ${#missing[@]} > 0 )); then
      fail "$slug is configured at \"$ra_level\" but its forge configuration does not support it — missing: $missing_str$( (( ${#unconfirmed[@]} > 0 )) && printf '; also unconfirmed: %s' "$unconfirmed_str" ) (D18 Stage 3, agent-ops#575)"
    elif (( ${#unconfirmed[@]} > 0 )); then
      skip "$slug's autonomy readiness at \"$ra_level\" could not be fully confirmed — unconfirmed: $unconfirmed_str (D18 Stage 3, agent-ops#575)"
    else
      ok "$slug's autonomy readiness: \"$ra_level\" is fully supported by its forge configuration (D18 Stage 3, agent-ops#575)"
    fi
  done < <(cfg '.repos[]?.slug // empty')

  while IFS=$'\t' read -r slug review_label; do
    [[ -n "$slug" ]] || continue
    check_repo_labels "$slug" review "$review_label" \
      || fail "repository_review.repos names $slug, which is unreachable with this token"
    check_repo_access "$slug"
  done < <(jq -r '.[] | [.slug, (.pr_label // "")] | @tsv' <<<"$repository_review_repos_json")

  state_repo="$(cfg '.state_repo')"
  if [[ -z "$state_repo" ]]; then
    ok "no state_repo configured — single-node operation, every state-sync mode is a no-op"
  else
    check_repo_access "$state_repo" \
      "is readable and writable — the fleet's shared state can replicate" \
      "is readable but not writable with this token — this node could fetch fleet state and never publish its own" \
      "is unreachable with this token — claims, fleet flags and the shared log would not replicate"

    # Outbound health (agent-ops#602): a node whose own clock says it is fine
    # is exactly what read fresh for four days on 2026-08-08 while its
    # state-sync push was silently failing. The one fact worth trusting is
    # what the shared state itself last held for this node's own branch
    # (`.state-sync-published.json`, `state-sync.sh`'s `do_fetch`, read back
    # through the identical computation `scripts/publish-dashboard.sh` applies
    # to every fleet-strip row — `lib/fleet.sh`'s `fleet_publication_status`,
    # requirement 34a). "unknown" (no publication ever read back yet) is a
    # `warn`, not a `fail`: a fresh install, or the short window before this
    # node's first successful push has been fetched back at all, is not a
    # fault. "stale" — a publication was read back before, and has now aged
    # past `node_stale_after_minutes` — is the fault this check exists to
    # catch: a push that has stopped working even while local cycles carry on.
    node_stale_after_seconds="$(cfg '.node_stale_after_minutes * 60 | floor')"
    published_ts="$(fleet_ts_field "$state_dir/.state-sync-published.json")"
    pub_status_json="$(fleet_publication_status "$published_ts" "$node_stale_after_seconds")"
    pub_verdict="$(jq -r '.verdict' <<<"$pub_status_json" 2>/dev/null)"
    pub_age_s="$(jq -r '.age_s // empty' <<<"$pub_status_json" 2>/dev/null)"
    case "$pub_verdict" in
      fresh)
        ok "this node's last confirmed publication into $state_repo is ${pub_age_s}s old, under the ${node_stale_after_seconds}s node_stale_after_minutes threshold"
        ;;
      stale)
        fail "this node's last confirmed publication into $state_repo is ${pub_age_s}s old, over the ${node_stale_after_seconds}s node_stale_after_minutes threshold — state-sync.sh push has likely stopped working even if local cycles are still running (agent-ops#602)"
        ;;
      *)
        warn "this node has no confirmed publication into $state_repo yet — state-sync.sh fetch has not read back this node's own branch, which is expected before its first successful fetch"
        ;;
    esac
  fi

  # The D18 kill switch (requirement 2.3b) — a fleet flag, so reading it costs
  # a network call and belongs here rather than the offline Configuration
  # section above.
  ma_kill_json="$(merge_autonomy_kill_state "$state_repo" "$state_dir")"
  ma_kill_state="$(jq -r '.state' <<<"$ma_kill_json" 2>/dev/null)"
  # `!= enabled`, not `== disabled`: the same test merge_autonomy_effective_level
  # applies, so this report cannot say "not set" about a flag that is in fact
  # forcing every repo to human (an expired record reads as neither word).
  #
  # A real kill and a fail-closed synthesis both read "disabled" here, and an
  # operator needs to tell them apart (TD-PPagop-26081602). The synthesis is
  # what identifies itself — `kind: "fail-closed"`, which
  # merge_autonomy_kill_state writes and nothing else does — rather than the
  # real kill being recognised by `kind: "manual"`: a flag file an operator
  # set by hand through GitHub's web editor, and one that arrived garbled
  # (which merge_autonomy_kill_state reads as set, deliberately), are both
  # genuine kills carrying no `kind` at all, and reporting either of those as
  # "could not be confirmed clear … until a fetch succeeds" would send its
  # reader hunting a state-repo outage that is not happening — and withhold
  # the one command that clears the switch they actually have.
  if [[ "$ma_kill_state" == "enabled" ]]; then
    ok "the merge-autonomy kill switch is not set — merge_autonomy governs as configured"
  elif [[ "$(jq -r '.record.kind // ""' <<<"$ma_kill_json" 2>/dev/null)" == "fail-closed" ]]; then
    warn "the merge-autonomy kill switch could not be confirmed clear — $(jq -r '.record.reason // "state repo unreachable"' <<<"$ma_kill_json" 2>/dev/null) — every repo's effective level is forced to human until a fetch succeeds"
  else
    warn "the merge-autonomy kill switch is SET — every repo's effective level is forced to human regardless of merge_autonomy; agent-cycle.sh --restore-merge-autonomy clears it"
  fi

  if [[ -n "$enabler_assignee" ]]; then
    if gh api "users/$enabler_assignee" --jq .login >/dev/null 2>&1; then
      ok "enabler_assignee @$enabler_assignee is a GitHub account"
    else
      fail "enabler_assignee @$enabler_assignee is not a GitHub account — its escalations would be raised unassigned, and the pipeline could then select them as work"
    fi
  fi

  # closing-keyword.yml (requirement 25a) and changelog-section.yml
  # (requirement 25c) go red on a non-conforming PR, but only this
  # repository's own branch ruleset — a setting outside any file here —
  # turns that red into a blocked merge. A ruleset drifting back to
  # report-only is invisible to every file this repository carries, which
  # is exactly the gap PR #256's review fell into (issue #240): the workflow
  # existed and was green, and the ruleset silently did not require it.
  # TD-PPagop-26080802, replacing acceptance check 8m's manual `gh api`
  # read; the second context arrived with D27 (agent-ops#1804), and is read
  # in the same pass so a ruleset that requires one and not the other says
  # which.
  self_repo="$(jq -r '.repo // empty' <<<"$(agent_ops_version "$SCRIPT_DIR")" 2>/dev/null)"
  if [[ -z "$self_repo" ]]; then
    skip "closing-keyword and changelog-section ruleset enforcement — cannot determine this repository's own slug (no build-info.json, no git remote)"
  elif ! rulesets_json="$(gh api "repos/$self_repo/rulesets" 2>/dev/null)"; then
    skip "closing-keyword and changelog-section ruleset enforcement — repos/$self_repo/rulesets is not reachable with this token"
  else
    found_default_ruleset=0
    while IFS= read -r ruleset_id; do
      [[ -n "$ruleset_id" ]] || continue
      ruleset_detail="$(gh api "repos/$self_repo/rulesets/$ruleset_id" 2>/dev/null)" || continue
      [[ "$(jq -r '(.conditions.ref_name.include // []) | any(. == "~DEFAULT_BRANCH")' <<<"$ruleset_detail" 2>/dev/null)" == "true" ]] \
        || continue
      found_default_ruleset=1
      ruleset_name="$(jq -r '.name' <<<"$ruleset_detail")"
      for required_context in closing-keyword changelog-section; do
        case "$required_context" in
          closing-keyword) context_req="25a"; context_gap="the exact gap requirement 25a exists to close (issue #240)" ;;
          *) context_req="25c"; context_gap="the gap requirement 25c names (agent-ops#1804)" ;;
        esac
        required_entry="$(jq -c --arg ctx "$required_context" '[.rules[]? | select(.type == "required_status_checks")
                                  | .parameters.required_status_checks[]?
                                  | select(.context == $ctx)] | .[0] // empty' <<<"$ruleset_detail" 2>/dev/null)"
        if [[ -z "$required_entry" ]]; then
          warn "$self_repo's \"$ruleset_name\" branch ruleset does not require \"$required_context\" — the check reports without blocking the merge, $context_gap"
        elif [[ "$(jq -r '.integration_id' <<<"$required_entry")" != "15368" ]]; then
          warn "$self_repo's \"$ruleset_name\" branch ruleset requires \"$required_context\" without pinning integration_id 15368 — any GitHub App reporting a check of that name could satisfy it"
        else
          ok "$self_repo's \"$ruleset_name\" branch ruleset requires \"$required_context\", pinned to integration_id 15368 (requirement $context_req)"
        fi
      done
    done < <(jq -r '.[] | select(.target == "branch" and .enforcement == "active") | .id' <<<"$rulesets_json" 2>/dev/null)
    ((found_default_ruleset)) || warn "$self_repo has no active branch ruleset targeting the default branch — closing-keyword (requirement 25a) and changelog-section (requirement 25c) are not enforced by any ruleset"
  fi
fi

# --- Claude ---
#
# Two credential lanes, per D4/D30: BYO API key (ANTHROPIC_API_KEY, the `api`
# lane) and subscription OAuth (`claude auth status`, the `subscription`
# lane) can both be open on the same node at once — the credit mix (#2238) —
# so this reports both independently rather than whichever it meets first,
# each against its own `providers.anthropic.lanes` entry (`PROVIDER_LANES`,
# lib/model-id.sh), populated and defaulted by `providers_load` above.

section "Claude"

# Whichever lane check below finds a working-looking credential sets this, so
# the stream-flush check further down can ask one question regardless of
# which lane (or lanes) this node runs.
claude_credential_ok=0

anthropic_lanes_json="${PROVIDER_LANES[anthropic]:-}"
api_lane_weight="$(jq -r '.api.weight // 1' <<<"${anthropic_lanes_json:-{\}}" 2>/dev/null)"
api_lane_enabled="$(jq -r '.api.enabled' <<<"${anthropic_lanes_json:-{\}}" 2>/dev/null)"
sub_lane_weight="$(jq -r '.subscription.weight // 0' <<<"${anthropic_lanes_json:-{\}}" 2>/dev/null)"
sub_lane_enabled="$(jq -r '.subscription.enabled' <<<"${anthropic_lanes_json:-{\}}" 2>/dev/null)"

# lane_enabled_desc EXPLICIT IS_DEFAULT_OPEN
# "yes"/"no" for an explicit true/false `enabled`, else "by default" or "not
# by default" against whether this lane is the one the CLI would use
# unaided (D4) — the key when present, else the login — which is this node's
# own live credential presence, not merely its configuration.
lane_enabled_desc() {
  local explicit="$1" is_default_open="$2"
  case "$explicit" in
    true) echo "yes" ;;
    false) echo "no" ;;
    *) if ((is_default_open)); then echo "by default"; else echo "not by default"; fi ;;
  esac
}

if ((offline)); then
  skip "Claude credentials (--offline)"
elif ((unattended)); then
  skip "Claude credentials (--unattended; a scheduled pass must not read a credential)"
  # A scheduled pass may not read the live credential (the skip above), but
  # this node's own already-written log.jsonl spends nothing and reads no
  # secret (agent-ops#2308) — so it can still name a credential this node
  # already has being refused outright, which the hourly unattended pass
  # ended "No failures" through for eleven hours on 2026-10-10 despite
  # `log.jsonl` already carrying the API's own words on every refused
  # attempt. The newest Co-Ordinator `attempt-failed` since this node's own
  # last Co-Ordinator success — never the fleet union, this node's own
  # state_dir/log.jsonl alone — is read the same way `handle_stage_failure`
  # (lib/stage-attempt.sh) already classified it onto the event: a
  # `refused` class carrying `authentication_failed`, `workspace_scope_
  # refused`, or a 4xx `api_error_<status>` token is a credential, not a
  # transient, fault.
  #
  # Guarded by `[[ -s ]]` rather than by the redirection's own `2>/dev/null`,
  # which never covers it: bash performs an input redirection before that
  # redirection applies, so on a node with no log yet — a fresh install, the
  # first hour of a new container — the shell itself printed
  # "…/log.jsonl: No such file or directory" onto the *unattended* pass's own
  # stderr, the one output a scheduler and the dashboard read rather than a
  # human.
  cred_log_message=""
  if [[ -s "$state_dir/log.jsonl" ]]; then
    cred_log_message="$(jq -r -R -n '
        [ inputs | select(length > 0) | (fromjson? // empty)
          | select((.event == "attempt-failed"
                    or (.event == "stage-end" and ((.exit_code // 1) == 0)))
                   and (.stage // "") == "coordinator") ]
        | sort_by(.ts // "")
        | (map(select(.event == "stage-end")) | last | (.ts // "")) as $since
        | map(select(.event == "attempt-failed" and (.ts // "") >= $since))
        | last
        | if . == null then "" else
            ((.api_refusal_class // "") as $c | (.api_refusal // "") as $r
             | if $c == "refused"
                  and ($r == "authentication_failed" or $r == "workspace_scope_refused"
                       or ($r | test("^api_error_4[0-9][0-9]$")))
               then (.api_message // "") else "" end)
          end' < "$state_dir/log.jsonl" 2>/dev/null || true)"
  fi
  if [[ -n "$cred_log_message" ]]; then
    fail "the model credential was refused on this node's most recent Co-Ordinator attempt — $cred_log_message"
  fi
elif ! command -v claude >/dev/null 2>&1; then
  skip "Claude credentials (claude is not installed)"
else
  api_present=0
  sub_present=0
  console_present=0
  sub_resolved=0

  # api lane: a static shape check, not a live call — consistent with how
  # the Approver's own runtime credential is verified above (present and
  # readable, never exercised against GitHub). Anthropic API keys are
  # minted with an "sk-ant-" prefix; anything else is very likely a
  # copy-paste error rather than a working key.
  if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
    api_present=1
    claude_credential_ok=1
    if [[ "$ANTHROPIC_API_KEY" == sk-ant-api* ]]; then
      ok "api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key (weight $api_lane_weight, enabled $(lane_enabled_desc "$api_lane_enabled" 1))"
    elif [[ "$ANTHROPIC_API_KEY" == sk-ant-* ]]; then
      # Issue #2309: a key minted without the Console's single-workspace scope
      # (a personal or multi-workspace service-account key — not a copy-paste
      # error, hence "sk-ant-" without the "-api" that follows on a
      # single-workspace key) is refused on every request unless it also
      # carries the anthropic-workspace-id header. ANTHROPIC_WORKSPACE_ID is
      # what lib/substrate-claude-code.sh composes that header from; an
      # operator who set the header directly, under ANTHROPIC_CUSTOM_HEADERS,
      # needs nothing more either.
      if [[ -n "${ANTHROPIC_WORKSPACE_ID:-}" ]]; then
        if [[ "$ANTHROPIC_WORKSPACE_ID" =~ $SUBSTRATE_CLAUDE_CODE_WORKSPACE_ID_RE ]]; then
          ok "api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key not scoped to a single workspace — ANTHROPIC_WORKSPACE_ID=$ANTHROPIC_WORKSPACE_ID supplies the anthropic-workspace-id header every request needs (weight $api_lane_weight, enabled $(lane_enabled_desc "$api_lane_enabled" 1))"
        else
          warn "api lane: ANTHROPIC_WORKSPACE_ID is set but is not shaped like a workspace id (expected a \"wrkspc_\" prefix): \"$ANTHROPIC_WORKSPACE_ID\" — no anthropic-workspace-id header is composed from a malformed id, so it is as though none were set; check for a copy-paste error (weight $api_lane_weight, enabled $(lane_enabled_desc "$api_lane_enabled" 1))"
        fi
      elif substrate_claude_code_custom_headers_has_name "${ANTHROPIC_CUSTOM_HEADERS:-}" anthropic-workspace-id; then
        ok "api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key not scoped to a single workspace — ANTHROPIC_CUSTOM_HEADERS already names anthropic-workspace-id (weight $api_lane_weight, enabled $(lane_enabled_desc "$api_lane_enabled" 1))"
      else
        warn "api lane: ANTHROPIC_API_KEY is set and shaped like an Anthropic key, but not scoped to a single workspace, and no workspace id is configured — every Claude Code request will be refused with a 400; create the key under the Console's single-workspace scope, or set ANTHROPIC_WORKSPACE_ID to the workspace's \"wrkspc_\" id (weight $api_lane_weight, enabled $(lane_enabled_desc "$api_lane_enabled" 1))"
      fi
    else
      warn "api lane: ANTHROPIC_API_KEY is set but is not shaped like an Anthropic key (expected an \"sk-ant-\" prefix) — claude will still try to use it as given; check for a copy-paste error (weight $api_lane_weight, enabled $(lane_enabled_desc "$api_lane_enabled" 1))"
    fi
  else
    ok "api lane: ANTHROPIC_API_KEY is absent (weight $api_lane_weight, enabled $(lane_enabled_desc "$api_lane_enabled" 0))"
  fi

  # subscription lane: the key is stripped from this call's own environment
  # (`env -u`) so the answer is about the login, not the key — otherwise a
  # node that holds both credentials would never learn whether its login is
  # even a real subscription, since claude itself prefers the key once it is
  # present.
  if ! claude_auth_json="$(env -u ANTHROPIC_API_KEY timeout 15 claude auth status --json 2>/dev/null)"; then
    # An older CLI with no `auth` subcommand, or one that hangs and hits the
    # timeout above, exits non-zero here rather than printing anything this
    # can trust — a version gap, not a finding about this login.
    skip "subscription lane: claude auth status did not succeed — cannot verify credentials"
  elif ! logged_in="$(jq -r '.loggedIn' <<<"$claude_auth_json" 2>/dev/null)"; then
    # -r without -e: `false` is a legitimate answer this check must tell
    # apart from a parse failure, and -e would treat both alike (its exit
    # status reflects the output *value*, not whether parsing succeeded).
    skip "subscription lane: claude auth status printed something other than the expected JSON — cannot verify credentials"
  else
    sub_resolved=1
    if [[ "$logged_in" == "true" ]]; then
      subscription_type="$(jq -r '.subscriptionType // ""' <<<"$claude_auth_json")"
      if [[ -n "$subscription_type" ]]; then
        sub_present=1
        claude_credential_ok=1
        ok "subscription lane: claude is authenticated via subscription OAuth ($(jq -r '.authMethod // "method unknown"' <<<"$claude_auth_json"), $subscription_type) (weight $sub_lane_weight, enabled $(lane_enabled_desc "$sub_lane_enabled" $((api_present ? 0 : 1))))"
      else
        # A Console login bills the API account, not a subscription — it is
        # not an open subscription lane (#2241), but it is a working
        # credential claude will actually launch on, so it still satisfies
        # claude_credential_ok and is not counted toward the "neither lane"
        # failure below.
        console_present=1
        claude_credential_ok=1
        ok "subscription lane: absent — the login is a Console account ($(jq -r '.apiProvider // "provider unknown"' <<<"$claude_auth_json")), which bills the API rather than opening a subscription lane (#2241) (weight $sub_lane_weight, enabled $(lane_enabled_desc "$sub_lane_enabled" 0))"
      fi
    else
      ok "subscription lane: absent (weight $sub_lane_weight, enabled $(lane_enabled_desc "$sub_lane_enabled" 0))"
    fi
  fi

  if ((sub_resolved)) && ! ((api_present)) && ! ((sub_present)) && ! ((console_present)); then
    fail "claude is not authenticated on either credential path — ANTHROPIC_API_KEY is unset and claude auth status reports not logged in (or reports a Console account, which is not a subscription lane); every stage launches through it and would fail at the first invocation"
  fi
fi

# Subscription-login expiry (agent-ops#2943). A subscription login lasts
# about four weeks from the sign-in that created it, whether the node is
# used or not, and nothing warned ahead of that deadline before this: on
# 2026-11-13/14 both VM nodes reached it unannounced and lost every model
# stage for hours. Unlike the "Claude credentials" check above, this reads no
# live credential and spends nothing — it reads one non-secret timestamp
# field out of this node's own `.credentials.json`, crossing the stage-user
# boundary (the file is mode 600, owned by `stage`) through
# `stage_boundary_capture`, which runs `jq` itself as the stage user so only
# the extracted field, never a token, ever reaches this process. So, unlike
# that check, it is not skipped under `--unattended` — the same reasoning the
# PAT-expiry check above and the Claude-credentials section's own log.jsonl
# fallback already give for reading something free and secret-free on a
# scheduled pass.
if ((offline)); then
  skip "subscription-login expiry (--offline)"
else
  subscription_login_expiry_raw="$(subscription_login_expiry_read)"
  if [[ -n "$subscription_login_expiry_raw" ]]; then
    IFS=$'\t' read -r subscription_login_expires_at subscription_login_days_remaining \
      < <(subscription_login_expiry_parse "$subscription_login_expiry_raw") || true
    if [[ -n "$subscription_login_expires_at" ]]; then
      if (( subscription_login_days_remaining < SUBSCRIPTION_LOGIN_WARN_DAYS )); then
        warn "this node's subscription login expires in ${subscription_login_days_remaining} day(s), at $subscription_login_expires_at — under the ${SUBSCRIPTION_LOGIN_WARN_DAYS}-day warning threshold; sign in again before it expires (docker compose exec scheduler claude) — no restart needed"
      else
        ok "this node's subscription login expires in ${subscription_login_days_remaining} day(s), at $subscription_login_expires_at"
      fi
    fi
  fi
fi

# --- The stream really streams, on this node -----------------------------------
# The liveness watchdog (requirement 4e) reads one thing: whether the stage's
# stream file has grown lately. That is only a liveness signal if the runtime
# writes as it goes. If it buffers stdout when the destination is not a tty —
# and the evidence for this design was gathered on one machine and one CLI
# version, so another may differ — the file stays empty until the run ends and
# the watchdog kills every healthy stage at its threshold. There is no partial
# version of that failure: streaming either works on this node or the pipeline
# stops working on this node. So it is checked here, on this node, with a real
# invocation, rather than reasoned about.
#
# The cost is one call to the cheapest configured model with a one-word
# prompt — the same spend requirement 1b's usage-limit probe makes, for the
# same reason: some questions can only be answered by asking. `doctor.sh` is
# operator-invoked rather than per-cycle, and `--offline` skips it.
if ((offline)); then
  skip "stream flushing (--offline; the check costs one minimal model call)"
elif ((unattended)); then
  skip "stream flushing (--unattended; the check costs one minimal model call, which a scheduled pass must not spend)"
elif ! command -v claude >/dev/null 2>&1; then
  skip "stream flushing (claude is not installed)"
elif (( ! claude_credential_ok )); then
  skip "stream flushing (needs a working credential)"
else
  flush_dir="$(mktemp -d)"
  flush_stream="$flush_dir/probe.stream.jsonl"
  claude -p --model "$(cfg '.implementer_model_trivial // "claude-haiku-4-5-20251001"')" \
    --dangerously-skip-permissions --output-format stream-json --verbose \
    <<<"Reply with the single word: ok" >"$flush_stream" 2>"$flush_dir/err" &
  flush_pid=$!
  # Sampled while the invocation is still running, which is the only way to
  # tell "wrote as it went" from "wrote everything at the end" — a finished
  # run looks identical either way.
  flush_seen=0
  flush_waited=0
  while kill -0 "$flush_pid" 2>/dev/null && (( flush_waited < 120 )); do
    if [[ -s "$flush_stream" ]]; then flush_seen=1; break; fi
    sleep 1
    flush_waited=$(( flush_waited + 1 ))
  done
  wait "$flush_pid" 2>/dev/null || true

  if (( flush_seen )); then
    ok "the stage stream flushes as it runs — the liveness watchdog has a signal to read"
  elif [[ ! -s "$flush_stream" ]]; then
    skip "stream flushing: the probe produced nothing at all, so it proves nothing about buffering ($(head -c 160 "$flush_dir/err" 2>/dev/null | tr '\n' ' ' || true))"
  else
    fail "the stage stream arrived only once the invocation had ended — stdout is buffered on this node, so the liveness watchdog would see no progress and kill every healthy stage at its inactivity threshold. Set the inactivity_* keys to 0 to disable the watchdog until this is fixed."
  fi
  rm -rf "$flush_dir"
fi

# --- xAI ------------------------------------------------------------------
#
# Only when this installation's own config.json configures a provider with
# substrate grok-build: an installation that configures none gets no section
# at all, never a skipped one — the same reason entrypoint.sh's own
# XAI_API_KEY warning is gated the same way. PROVIDER_SUBSTRATE is already
# populated by providers_load, above.
#
# Two credential lanes, per D4/D29/D30 (issue #2139 adds the second): BYO API
# key (XAI_API_KEY, the `api` lane) and a device-code login
# ($GROK_HOME/auth.json, the `subscription` lane) can both be present on the
# same node at once, so this reports both independently, mirroring the
# Claude section above — against each one's own `providers.<name>.lanes`
# entry (PROVIDER_LANES, lib/model-id.sh, already generalised to every
# provider by #2240/#2280) via the same `lane_enabled_desc` helper that
# section defines. Keyed by the configured provider's own name, read out of
# the same loop that found it, never the literal `xai`: `grok-build` is open
# to any provider name (requirement 1a), unlike `claude-code`, which is
# reserved to `anthropic` and so is the one the Claude section may name as a
# literal. An installation naming two grok-build providers reports the last
# one's lanes, the same arbitrary-but-harmless choice `grok_configured`
# itself already makes.
# Unlike the Claude section's own subscription lane, this is never a live
# call: completing `grok login --device-auth` is an interactive operator
# step this check must never attempt itself (the Enabler's note on #2139),
# so "present" here means only that the file exists and parses, not that its
# session is still live — grok's own background refresh, or the next real
# stage, is what would surface an expired one.

grok_configured=0
grok_provider=""
for _p in "${!PROVIDER_SUBSTRATE[@]}"; do
  if [[ "${PROVIDER_SUBSTRATE[$_p]}" == "grok-build" ]]; then
    grok_configured=1
    grok_provider="$_p"
  fi
done

if (( grok_configured )); then
  section "xAI"

  xai_credential_ok=0
  xai_lanes_json="${PROVIDER_LANES[$grok_provider]:-}"
  xai_api_lane_weight="$(jq -r '.api.weight // 1' <<<"${xai_lanes_json:-{\}}" 2>/dev/null)"
  xai_api_lane_enabled="$(jq -r '.api.enabled' <<<"${xai_lanes_json:-{\}}" 2>/dev/null)"
  xai_sub_lane_weight="$(jq -r '.subscription.weight // 0' <<<"${xai_lanes_json:-{\}}" 2>/dev/null)"
  xai_sub_lane_enabled="$(jq -r '.subscription.enabled' <<<"${xai_lanes_json:-{\}}" 2>/dev/null)"

  xai_auth_file="${GROK_HOME:-$HOME/.grok-run}/auth.json"
  xai_sub_present=0
  xai_sub_unparsed=0

  if ((offline)); then
    skip "xAI credentials (--offline)"
  elif ((unattended)); then
    skip "xAI credentials (--unattended; a scheduled pass must not read a credential)"
  else
    # Presence is `-s` alone — never a successful parse. The login runs as the
    # *stage* user (deploy/docker/grok-shim.sh puts every `grok` through
    # stage-exec), and xAI's own documentation keeps auth.json owner-only, so
    # this check, which runs as the Script's user, may be unable to read a file
    # it can still stat — and `-s` needs only the directory `$GROK_HOME` that
    # the image already shares between the two users. Taking the parse as the
    # presence signal would report a completed login as absent and, on a node
    # holding no key, fail the whole section over it. A parse failure is only
    # ever reported where the file was actually readable. Run only here,
    # below the offline/unattended gate above, so a skipped section never
    # stats or parses the file at all.
    if [[ -s "$xai_auth_file" ]]; then
      xai_sub_present=1
      if [[ -r "$xai_auth_file" ]] && ! jq -e . "$xai_auth_file" >/dev/null 2>&1; then
        xai_sub_unparsed=1
      fi
    fi

    # subscription lane first: native auth precedence (verified against the
    # grok-build repository on 2026-10-08) prefers a stored session over the
    # key, so this lane is the one "by default" open whenever it is
    # present — the api lane's own default flips the other way, the mirror
    # image of the Claude section's own D4 default.
    if ((xai_sub_present)); then
      xai_credential_ok=1
      ok "subscription lane: $xai_auth_file is present — grok is authenticated via a device-code login (weight $xai_sub_lane_weight, enabled $(lane_enabled_desc "$xai_sub_lane_enabled" 1))"
      if ((xai_sub_unparsed)); then
        warn "$xai_auth_file does not parse as JSON — the stored session may be truncated or corrupt; repeat the login (docker compose exec scheduler grok login --device-auth) if a stage fails to authenticate"
      fi
    else
      ok "subscription lane: absent (weight $xai_sub_lane_weight, enabled $(lane_enabled_desc "$xai_sub_lane_enabled" 0))"
    fi

    if [[ -z "${XAI_API_KEY:-}" ]]; then
      if ((xai_sub_present)); then
        ok "api lane: XAI_API_KEY is absent (weight $xai_api_lane_weight, enabled $(lane_enabled_desc "$xai_api_lane_enabled" 0)) — grok runs on the subscription login above"
      else
        fail "api lane: XAI_API_KEY is unset and no subscription login is present ($xai_auth_file) — every Grok Build stage would fail at the first invocation"
      fi
    else
      # A static shape check first, on the same terms as the Claude section
      # above: the one key seen in the evaluation record
      # (docs/reviews/2026-10-06-grok-build-evaluation.md §9) was 84
      # characters, so length is not checked, only the "xai-" prefix xAI mints
      # keys with.
      if [[ "$XAI_API_KEY" == xai-* ]]; then
        ok "api lane: XAI_API_KEY is set and shaped like an xAI key"
      else
        warn "api lane: XAI_API_KEY is set but is not shaped like an xAI key (expected an \"xai-\" prefix) — grok will still try to use it as given; check for a copy-paste error"
      fi
      # The live probe (§9, §"doctor" of the adapter specification): GET
      # /v1/api-key answers 200 with the key's own block/disable/team-block
      # flags for a usable key and 400 for an invalid one. Never `grok
      # models`, which exits 0 and prints the same line whether or not the key
      # actually works — no probe at all.
      if api_key_json="$(curl -fsS --max-time 15 -H "Authorization: Bearer $XAI_API_KEY" \
           https://api.x.ai/v1/api-key 2>/dev/null)"; then
        xai_credential_ok=1
        blocked="$(jq -r '.api_key_blocked // false' <<<"$api_key_json" 2>/dev/null)"
        disabled="$(jq -r '.api_key_disabled // false' <<<"$api_key_json" 2>/dev/null)"
        team_blocked="$(jq -r '.team_blocked // false' <<<"$api_key_json" 2>/dev/null)"
        if [[ "$blocked" == "true" || "$disabled" == "true" || "$team_blocked" == "true" ]]; then
          warn "api lane: XAI_API_KEY answers, but api_key_blocked=$blocked api_key_disabled=$disabled team_blocked=$team_blocked — this key will not run a stage (weight $xai_api_lane_weight, enabled $(lane_enabled_desc "$xai_api_lane_enabled" $((xai_sub_present ? 0 : 1))))"
        else
          ok "api lane: XAI_API_KEY is live (GET /v1/api-key answered 200, every block/disable flag false) (weight $xai_api_lane_weight, enabled $(lane_enabled_desc "$xai_api_lane_enabled" $((xai_sub_present ? 0 : 1))))"
        fi
      else
        fail "api lane: XAI_API_KEY did not answer GET https://api.x.ai/v1/api-key — either the key is invalid (xAI answers 400) or the request could not be made at all"
      fi

      if ((xai_sub_present)); then
        warn "both XAI_API_KEY and a subscription login ($xai_auth_file) are present — grok's own auth precedence prefers the stored session, so the key above runs only on a launch the lane draw forces onto it; weight the api lane in this installation's providers.<name>.lanes to use it (the two lane lines above report what is enabled now). Do not hand-pin [auth] preferred_method in \$GROK_HOME/config.toml: the adapter points GROK_HOME at a key-only home of its own for a forced api launch, and an api_key pin on this home — the one holding the login — would break the subscription lane instead"
      fi
    fi
  fi

  if command -v grok >/dev/null 2>&1; then
    ok "grok is installed ($(grok --version 2>/dev/null | head -1))"
  else
    fail "grok is not installed, but a configured provider's substrate is grok-build"
  fi

  # The same stream-flush probe the Claude section runs above, against
  # Grok's own CLI — requirement 4e's liveness watchdog needs the same
  # signal from every substrate, not just the one this pipeline has run
  # the longest.
  if ((offline)); then
    skip "Grok stream flushing (--offline; the check costs one minimal model call)"
  elif ((unattended)); then
    skip "Grok stream flushing (--unattended; the check costs one minimal model call, which a scheduled pass must not spend)"
  elif ! command -v grok >/dev/null 2>&1; then
    skip "Grok stream flushing (grok is not installed)"
  elif (( ! xai_credential_ok )); then
    skip "Grok stream flushing (needs a working credential)"
  else
    grok_flush_dir="$(mktemp -d)"
    grok_flush_stream="$grok_flush_dir/probe.stream.jsonl"
    # Never `--prompt-file /dev/stdin`: see lib/substrate-grok-build.sh's
    # own `_exec` for why Grok cannot read the launcher's inherited stdin
    # that way once it crosses into the stage user. A real file, shared
    # with that user the same way, stands in for it here — the directory
    # too, since `mktemp -d` leaves it 0700 and group-readable on the file
    # alone would not let `stage` traverse into it.
    grok_flush_prompt="$grok_flush_dir/prompt.txt"
    printf 'Reply with the single word: ok\n' >"$grok_flush_prompt"
    chgrp stage "$grok_flush_dir" "$grok_flush_prompt" 2>/dev/null || true
    chmod 750 "$grok_flush_dir"
    chmod 640 "$grok_flush_prompt"
    grok -m grok-build-0.1 --permission-mode bypassPermissions \
      --output-format streaming-messages-json --include-partial-messages \
      --prompt-file "$grok_flush_prompt" \
      >"$grok_flush_stream" 2>"$grok_flush_dir/err" &
    grok_flush_pid=$!
    grok_flush_seen=0
    grok_flush_waited=0
    while kill -0 "$grok_flush_pid" 2>/dev/null && (( grok_flush_waited < 120 )); do
      if [[ -s "$grok_flush_stream" ]]; then grok_flush_seen=1; break; fi
      sleep 1
      grok_flush_waited=$(( grok_flush_waited + 1 ))
    done
    wait "$grok_flush_pid" 2>/dev/null || true

    if (( grok_flush_seen )); then
      ok "the Grok stage stream flushes as it runs — the liveness watchdog has a signal to read"
    elif [[ ! -s "$grok_flush_stream" ]]; then
      skip "Grok stream flushing: the probe produced nothing at all, so it proves nothing about buffering ($(head -c 160 "$grok_flush_dir/err" 2>/dev/null | tr '\n' ' ' || true))"
    else
      fail "the Grok stage stream arrived only once the invocation had ended — stdout is buffered on this node, so the liveness watchdog would see no progress and kill every healthy Grok stage at its inactivity threshold."
    fi
    rm -rf "$grok_flush_dir"
  fi
fi

# --- Stage boundary -----------------------------------------------------
section "Stage boundary"
# Requirement 45e: every stage runs as the stage user, which must not be able
# to read either App's key or write the Script's code. Checked from here, as
# `agent`, by having the stage user try. A key file's mode comes from the
# host through its bind mount, so this is the check that sees a key a host
# left readable.
stage_exec_bin="${STAGE_EXEC_BIN:-/usr/local/libexec/agent-ops/stage-exec}"
if [[ ! -x "$stage_exec_bin" ]]; then
  if [[ -n "${AGENT_OPS_ROLE:-}" ]]; then
    fail "no stage boundary: $stage_exec_bin is missing, so this node's stages run as the Script's own user (requirement 45e) — this node's image predates it; update the image"
  else
    skip "stage boundary (no stage-exec — not the node image)"
  fi
elif ! ( cd / && sudo -n -u stage "$stage_exec_bin" true ) >/dev/null 2>&1; then
  fail "the stage user cannot be started: sudo refused 'sudo -n -u stage $stage_exec_bin', so every stage fails at launch — the container must run as agent and without no-new-privileges"
else
  ok "stages run as the stage user (requirement 45e)"
  for key_var in PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH; do
    key_path="${!key_var:-}"
    [[ -n "$key_path" && -f "$key_path" ]] || continue
    if ( cd / && sudo -n -u stage "$stage_exec_bin" test -r "$key_path" ) >/dev/null 2>&1; then
      fail "a stage can read the key $key_var names — on the host, make that file mode 600 and owned by uid $(id -u), this container's agent, then 'docker compose up -d'"
    else
      ok "a stage cannot read the key $key_var names"
    fi
  done
  if ( cd / && sudo -n -u stage "$stage_exec_bin" test -w "$SCRIPT_DIR" ) >/dev/null 2>&1; then
    fail "a stage can write $SCRIPT_DIR, the pipeline's own code"
  else
    ok "a stage cannot write $SCRIPT_DIR, the pipeline's own code"
  fi
fi

# --- Egress -------------------------------------------------------------
# The D24 egress fence (IMPLEMENTATION-PIPELINE-SPEC, "The node stack"): on
# a fleet node the scheduler sits on an internal-only network and reaches
# the world solely through egress-proxy's domain allowlist. Three probes,
# because the fence has three distinct failure shapes and each needs its own
# verdict: the proxy path itself broken (the node cannot work at all), the
# allowlist not enforcing (the fence is theatre), and direct egress still
# routable (the fence is advisory — exactly the state an un-updated
# compose.yaml leaves behind, which no image roll can fix; the same drift
# lib/compose-drift.sh reports in the heartbeat). The canary domain is one
# no pipeline code path has any business reaching, so a success can only
# mean the allowlist is not doing its job.
section "Egress"
if ((offline)); then
  skip "egress fence probes (--offline)"
elif [[ -z "${HTTPS_PROXY:-}" ]]; then
  if [[ -n "${AGENT_OPS_ROLE:-}" ]]; then
    warn "no egress fence: HTTPS_PROXY is unset, so this node's stages have unrestricted egress (D24) — update this node's deploy/docker/compose.yaml and 'docker compose up -d'"
  else
    skip "egress fence (AGENT_OPS_ROLE unset — not a fleet node, nothing to fence)"
  fi
else
  if curl -sS --max-time 10 -o /dev/null "https://api.github.com/octocat" 2>/dev/null; then
    ok "the proxy path works: api.github.com answers via $HTTPS_PROXY"
  else
    fail "the proxy path is broken: api.github.com is unreachable via $HTTPS_PROXY, so no stage can reach GitHub at all — check the egress-proxy container (and DOCKER_MTU: an MTU black hole through the fence looks exactly like this)"
  fi
  if curl -sS --max-time 10 -o /dev/null "https://example.com/" 2>/dev/null; then
    fail "the allowlist is not enforced: example.com answers through the proxy — check egress-proxy's config and log"
  else
    ok "the allowlist refuses a canary domain (example.com)"
  fi
  if curl -sS --noproxy '*' --max-time 10 -o /dev/null "https://api.github.com/octocat" 2>/dev/null; then
    fail "direct egress works despite HTTPS_PROXY being set: the scheduler is not on the internal-only egress network, so the fence is advisory — this node's compose.yaml predates the fence; update it and 'docker compose up -d'"
  else
    ok "direct egress is blocked (the internal-only network holds)"
  fi
  # issue #1279, acceptance check 2m: a configured notify webhook whose host is
  # not in this node's EGRESS_EXTRA_ALLOW is inert, not broken, and looks
  # exactly like a webhook that is simply down — a silent channel is a
  # `warn` here, not a discovery the day an escalation needed it. No `-f`:
  # any completed HTTP response (even a 404/405 from the receiver) proves
  # the fence let the connection through, which is all this checks — never
  # POSTs, so no receiver ever sees a synthetic notification from this run.
  #
  # The warn names the *host*, never the URL: a webhook secret ordinarily
  # lives in the URL's own path (`https://hooks.slack.com/services/T…/B…/…`),
  # and lib/redact.sh's pattern set matches token *shapes* (`gh*_`,
  # `github_pat_`, `sk-`, `Bearer`), none of which catch one carried that way
  # — while every warn message is copied verbatim into
  # state_dir/.doctor-status.json, which scripts/state-sync.sh pushes to the
  # state-mirror repository and scripts/publish-dashboard.sh renders. The host
  # is also all the message's own advice needs, since EGRESS_EXTRA_ALLOW is
  # keyed on exactly that.
  if [[ -n "$notify_webhook_url_resolved" ]]; then
    notify_webhook_host="${notify_webhook_url_resolved#*://}"
    notify_webhook_host="${notify_webhook_host%%/*}"   # strip path, query, fragment
    notify_webhook_host="${notify_webhook_host##*@}"   # strip any userinfo
    if curl -sS --max-time 10 -o /dev/null "$notify_webhook_url_resolved" 2>/dev/null; then
      ok "the notify webhook host ($notify_webhook_host) answers through the egress fence"
    else
      warn "the notify webhook host ($notify_webhook_host) does not answer through the egress fence — add it to this node's EGRESS_EXTRA_ALLOW (.env), or notify_post will silently fail every time"
    fi
  fi
fi

# The host-facts collector (scripts/collect-host-facts.sh, agent-ops#1283)
# measures this host's own egress MTU from a vantage doctor.sh does not
# have: this script runs inside the scheduler container (or a developer's
# checkout), on the near side of the D24 fence — the container's own MTU
# says nothing about the host's, and the three probes above already show
# why doctor.sh cannot even reach the far side directly. This reads what
# the collector already measured and already compared
# (docs/reference/host-facts-schema.md's `host.network.mtu_match`), rather than
# guessing at a fact only a real host vantage can read.
if ((offline)); then
  skip "host egress MTU (--offline)"
elif [[ -z "${AGENT_OPS_ROLE:-}" ]]; then
  skip "host egress MTU (AGENT_OPS_ROLE unset — not a fleet node, no host-facts collector runs here)"
else
  host_facts_file="$state_dir/host-facts/$(host_facts_node_name).json"
  if [[ ! -r "$host_facts_file" ]]; then
    skip "host egress MTU: $host_facts_file does not exist yet — the host-facts collector has not run on this node"
  else
    mtu_match="$(jq -r '.host.network.mtu_match as $m | if $m == null then "null" elif $m then "true" else "false" end' \
      "$host_facts_file" 2>/dev/null)"
    docker_mtu="$(jq -r '.host.network.docker_mtu_configured // "unknown"' "$host_facts_file" 2>/dev/null)"
    egress_mtu="$(jq -r '.host.network.egress_mtu // "unknown"' "$host_facts_file" 2>/dev/null)"
    case "$mtu_match" in
      true)  ok "this host's measured egress MTU ($egress_mtu) matches DOCKER_MTU ($docker_mtu)" ;;
      false) warn "DOCKER_MTU ($docker_mtu) does not match this host's measured egress MTU ($egress_mtu) — an MTU black hole through the fence looks exactly like a working proxy that silently drops the larger packets; see deploy/docker/README.md for how to set DOCKER_MTU" ;;
      *)     skip "host egress MTU: $host_facts_file carries no host.network.mtu_match — unmeasurable on this node" ;;
    esac
  fi
fi

# --unattended's own artefact (agent-ops#543): scripts/publish-dashboard.sh
# reads this rather than re-running the GitHub section itself, which would
# cost several API calls per configured repository every heartbeat instead of
# once an hour. Written only from this, the normal end-of-run path — the
# "unusable configuration" exits far above bail before state_dir is even
# known, so a broken config produces no dashboard artefact here; the crontab
# render itself already fails loudly elsewhere in that state (entrypoint.sh).
# Best-effort: a state_dir that cannot be written to is exactly what the
# Directories section above already reported as a fail, and this must not
# mask that behind a second, unrelated failure of its own.
write_unattended_status() {
  local dir="$1" ts verdict tmp fail_json warn_json token_expiry_json subscription_login_expiry_json \
    memory_cgroup memory_cgroup_accepted
  [[ -n "$dir" && "$dir" != "null" ]] || return 0
  mkdir -p "$dir" 2>/dev/null && [[ -w "$dir" ]] || return 0
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if ((fails)); then verdict="fail"; elif ((warns)); then verdict="warn"; else verdict="ok"; fi
  fail_json="$(printf '%s\n' "${fail_msgs[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))' 2>/dev/null)"
  warn_json="$(printf '%s\n' "${warn_msgs[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))' 2>/dev/null)"
  [[ -n "$fail_json" ]] || fail_json='[]'
  [[ -n "$warn_json" ]] || warn_json='[]'
  # null when the GitHub section never established a days_remaining figure —
  # --offline, an unauthenticated token, or a credential (an installation
  # token, or any other) GitHub states no expiry for at all (agent-ops#694).
  if [[ "$token_expiry_days_remaining" =~ ^[0-9]+$ ]]; then
    token_expiry_json="$(jq -nc --arg e "$token_expiry_expires_at" --argjson d "$token_expiry_days_remaining" \
      '{expires_at: $e, days_remaining: $d}' 2>/dev/null)"
  fi
  [[ -n "${token_expiry_json:-}" ]] || token_expiry_json='null'
  # null on the same terms as token_expiry above — --offline, an absent or
  # unreadable subscription credential, or a field this parse could not read
  # (agent-ops#2943).
  if [[ "$subscription_login_days_remaining" =~ ^[0-9]+$ ]]; then
    subscription_login_expiry_json="$(jq -nc --arg e "$subscription_login_expires_at" \
      --argjson d "$subscription_login_days_remaining" '{expires_at: $e, days_remaining: $d}' 2>/dev/null)"
  fi
  [[ -n "${subscription_login_expiry_json:-}" ]] || subscription_login_expiry_json='null'
  # The same verdict the Memory section's case statement above already
  # named (unbounded/parented/swap-unbounded/livelocked/unconfirmed/bounded/
  # unlimited/unknown) — recomputed rather than threaded through as a global, since
  # memory_cgroup_verdict is a pure read of a handful of local cgroup files
  # (lib/memory.sh), cheap enough to call twice. Published raw so a peer's
  # own invariant (lib/pager-invariants.sh's `memory-cgroup`, agent-ops#2698)
  # can read it fleet-wide — today this value reaches only this node's own
  # advisory warn, never another node.
  memory_cgroup="$(memory_cgroup_verdict 2>/dev/null)"
  # Whether the owner has recorded acceptance of the verdict above
  # (agent-ops#2885) — a boolean, not the setting itself, since what a peer's
  # own `memory-cgroup` invariant needs is only "does this unbounded node's
  # accepted state cover it", never the raw AGENT_OPS_MEMORY_CGROUP_ACCEPTED
  # value (which is this node's own .env, not a fact a peer can act on).
  memory_cgroup_accepted="false"
  [[ "$(memory_cgroup_accepted_verdict "${AGENT_OPS_MEMORY_CGROUP_ACCEPTED:-}" "$memory_cgroup")" == "accepted" ]] \
    && memory_cgroup_accepted="true"
  tmp="$(mktemp "$dir/.doctor-status.json.XXXXXX" 2>/dev/null)" || return 0
  if jq -n --arg ts "$ts" --arg verdict "$verdict" \
        --argjson fails "$fail_json" --argjson warns "$warn_json" --argjson skips "$skips" \
        --argjson token_expiry "$token_expiry_json" \
        --argjson subscription_login_expiry "$subscription_login_expiry_json" \
        --arg memory_cgroup "$memory_cgroup" \
        --argjson memory_cgroup_accepted "$memory_cgroup_accepted" \
        '{timestamp: $ts, verdict: $verdict, fails: $fails, warns: $warns, skips: $skips,
          token_expiry: $token_expiry,
          subscription_login_expiry: $subscription_login_expiry,
          memory_cgroup: (if $memory_cgroup == "" then null else $memory_cgroup end),
          memory_cgroup_accepted: $memory_cgroup_accepted}' \
        > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$dir/.doctor-status.json"
  else
    rm -f "$tmp"
  fi
}
((unattended)) && write_unattended_status "$state_dir"

# --- Summary ---

printf '\n'
if ((fails)); then
  printf '%d failure(s), %d warning(s), %d skipped.\n' "$fails" "$warns" "$skips"
  exit 1
fi
printf 'No failures. %d warning(s), %d skipped.\n' "$warns" "$skips"
exit 0
