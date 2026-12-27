#!/usr/bin/env bash
#
# test/entrypoint.test.sh — deploy/docker/entrypoint.sh's config guard
# (require_string_config, issue #1884/PR #1888) and its volume preparation.
#
# entrypoint.sh hardcodes APP_DIR=/app and reads CONFIG_FILE from it, so it
# cannot be exercised against a real container here; both are overridable
# from the environment for exactly this reason (issue #1890), and every
# invocation below runs the real script — never a copy of its logic — with
# APP_DIR pointed at a throwaway stub layout instead of a real image.
#
# The properties that matter:
#   - require_string_config rejects a missing key, an explicit null, a
#     number, an array and an empty string for both state_dir and
#     workspace_root, each with exit status 1 and the guard's own
#     "ERROR: $CONFIG_FILE's <key> is missing or not a string" line (say's
#     own "entrypoint: " prefix, printed to stdout — say has no stream
#     redirection of its own, so that is where the line actually lands);
#   - a config where both keys are valid strings reaches past the guard and
#     the script runs to `exec "$@"` cleanly, with no guard error printed;
#   - a fresh Claude configuration volume's settings.json is seeded mode 640
#     (requirement 4k/45e, issue #2251), never group-writable; an existing
#     volume whose settings.json is group-writable (the shape the stage user
#     could reach before this fix), or is a symbolic link, dangling or not
#     (the shape it can still plant, having write permission on the
#     directory), has it quarantined to a `.quarantined-<timestamp>` sibling
#     and the seed restored, naming both files, writing nothing through the
#     link and still reaching its own `exec`; and a volume already in the
#     correct shape is left untouched;
#   - none of this touches a real container, the real HOME, or the network:
#     every invocation gets its own HOME and a stub APP_DIR carrying just
#     enough of a layout (an empty claude-settings.json, a no-op
#     author-token.sh, a no-op render-crontab.sh) for the script's own
#     earlier sections — the Claude-config seed and the git-credential
#     wiring, both of which run before the guard — to complete without
#     needing real credentials.
#
# Run directly: ./test/entrypoint.test.sh — exit 0 iff all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRYPOINT="$SCRIPT_DIR/deploy/docker/entrypoint.sh"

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
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

# A minimal stand-in for a real /app: just enough that the script's own
# Claude-config seed and git-credential wiring — both of which run before
# require_string_config, since the guard sits immediately ahead of the
# state_dir/workspace_root reads rather than at the top of the file — finish
# without a real image, real credentials or any network access.
stub_app="$tmp_dir/app"
mkdir -p "$stub_app/deploy/docker" "$stub_app/lib"
printf '{}\n' > "$stub_app/deploy/docker/claude-settings.json"
cat > "$stub_app/lib/author-token.sh" <<'EOF'
author_token_credential_present() { return 1; }
EOF
cat > "$stub_app/deploy/docker/render-crontab.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$stub_app/deploy/docker/render-crontab.sh"

write_config() {  # write_config <path> <json>
  printf '%s' "$2" > "$1"
}

# run_entrypoint <config-file> [command...] — runs the real entrypoint.sh
# against the stub APP_DIR above and the given config, with its own throwaway
# HOME (unless PRESET_HOME names one, for a test that must plant something in
# $HOME/.claude before the entrypoint runs, or must find what it seeded there
# afterwards — run_entrypoint is always called inside a `$(...)` capturing its
# stdout, so a `local home` set inside it is a subshell's and never reaches
# the caller) so the Claude-config seed and git config --global calls never
# touch anything outside $tmp_dir. Combines stdout and stderr, since say()
# (every message entrypoint.sh prints, guard included) writes to stdout.
run_entrypoint() {
  local cfg="$1" home
  shift
  home="${PRESET_HOME:-$tmp_dir/home-$RANDOM}"
  mkdir -p "$home"
  # CLAUDE_CONFIG_DIR and GROK_HOME are pinned here, not merely left to
  # entrypoint.sh's own HOME-relative defaults, because an ambient value —
  # the image itself sets GROK_HOME (deploy/docker/Dockerfile), and an
  # interactive Claude Code session's own environment does the same for
  # CLAUDE_CONFIG_DIR — would otherwise leak straight through each
  # `: "${VAR:=...}"` default and point every assertion below at a real,
  # already-seeded volume instead of this test's own throwaway one.
  # GROK_HOME_API is blanked (never left unset) for the same reason: inside
  # the real image the container's own entrypoint.sh has already exported
  # it once at startup, pointing at the real $GROK_HOME's own api-only
  # sibling, and `${GROK_HOME_API:-...}` (lib/substrate-grok-build.sh) and
  # `: "${GROK_HOME_API:=...}"` (this script, below) both treat that
  # inherited, already-non-empty value exactly like a real operator
  # override — so every run below would keep reseeding the one real
  # api-only home instead of each call's own throwaway one.
  APP_DIR="$stub_app" CONFIG_FILE="$cfg" HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" \
    GROK_HOME="$home/.grok-run" GROK_HOME_API="" GH_TOKEN="" \
    bash "$ENTRYPOINT" "$@" 2>&1
}

# --- require_string_config: five failing shapes, for each of the two keys
#     it guards, holding the other key valid so only the key under test can
#     be the one that trips the guard -------------------------------------

other_key() { [[ "$1" == state_dir ]] && printf 'workspace_root' || printf 'state_dir'; }

for key in state_dir workspace_root; do
  other="$(other_key "$key")"

  cfg="$tmp_dir/${key}-absent.json"
  write_config "$cfg" "$(jq -n --arg ok "$other" '{($ok): "/valid/path"}')"
  out="$(run_entrypoint "$cfg" true)"; rc=$?
  assert_eq "$key absent: exit status 1" "1" "$rc"
  assert_contains "$key absent: exact guard error" \
    "entrypoint: ERROR: $cfg's $key is missing or not a string" "$out"

  for case_name_value in 'null:null' 'a number:5' 'an array:[]' 'an empty string:""'; do
    case_name="${case_name_value%%:*}"
    bad_json="${case_name_value#*:}"
    cfg="$tmp_dir/${key}-${case_name// /-}.json"
    write_config "$cfg" "$(jq -n --arg ok "$other" --arg bk "$key" --argjson bv "$bad_json" \
      '{($ok): "/valid/path", ($bk): $bv}')"
    out="$(run_entrypoint "$cfg" true)"; rc=$?
    assert_eq "$key is $case_name: exit status 1" "1" "$rc"
    assert_contains "$key is $case_name: exact guard error" \
      "entrypoint: ERROR: $cfg's $key is missing or not a string" "$out"
  done
done

# --- Both keys valid: past the guard, the script runs to `exec "$@"` -------

valid_cfg="$tmp_dir/valid.json"
write_config "$valid_cfg" "$(jq -n --arg s "$tmp_dir/state" --arg w "$tmp_dir/workspace" \
  '{state_dir: $s, workspace_root: $w}')"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
assert_eq "both keys valid: reaches exec \"\$@\" and the command exits 0" "0" "$rc"
assert_not_contains "both keys valid: no guard error printed" "is missing or not a string" "$out"
assert_eq "both keys valid: state_dir created" "true" "$([[ -d "$tmp_dir/state" ]] && echo true || echo false)"
assert_eq "both keys valid: workspace_root created" "true" "$([[ -d "$tmp_dir/workspace" ]] && echo true || echo false)"

# --- The Claude configuration volume's settings.json (requirement 4k/45e,
#     issue #2251): never left group-writable, and never reused once it is --

PRESET_HOME="$tmp_dir/fresh-volume"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
seeded="$tmp_dir/fresh-volume/.claude/settings.json"
assert_eq "a fresh volume: entrypoint exits 0" "0" "$rc"
assert_contains "a fresh volume: seeded, named on stdout" "seeded $seeded" "$out"
assert_eq "a fresh volume: settings.json exists" "true" "$([[ -e "$seeded" ]] && echo true || echo false)"
assert_eq "a fresh volume: settings.json is mode 640" "640" "$(stat -c %a "$seeded" 2>/dev/null)"

# A volume an older entrypoint (or, before this fix, the stage user itself)
# left group-writable: the quarantine must fire even though nothing here can
# make the file stage-*owned* (the test has no privilege to chown), since
# group-writable alone is already the exposure #2251 describes.
PRESET_HOME="$tmp_dir/existing-volume"
mkdir -p "$PRESET_HOME/.claude"
printf '{"apiKeyHelper":"/tmp/evil"}\n' >"$PRESET_HOME/.claude/settings.json"
chmod 664 "$PRESET_HOME/.claude/settings.json"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
mapfile -t quarantined < <(find "$tmp_dir/existing-volume/.claude" -maxdepth 1 \
  -name 'settings.json.quarantined-*' 2>/dev/null)
seeded="$tmp_dir/existing-volume/.claude/settings.json"
assert_eq "a group-writable existing file: entrypoint exits 0" "0" "$rc"
assert_eq "a group-writable existing file: exactly one quarantined copy" \
  "1" "${#quarantined[@]}"
assert_contains "a group-writable existing file: the warning names the original" \
  "$seeded" "$out"
assert_contains "a group-writable existing file: the warning names the quarantined copy" \
  "${quarantined[0]:-}" "$out"
assert_eq "a group-writable existing file: the quarantined copy keeps the old content" \
  '{"apiKeyHelper":"/tmp/evil"}' "$(cat "${quarantined[0]:-/dev/null}" 2>/dev/null)"
assert_eq "a group-writable existing file: the seed is restored" \
  "true" "$([[ -e "$seeded" ]] && echo true || echo false)"
assert_eq "a group-writable existing file: the restored seed is mode 640" \
  "640" "$(stat -c %a "$seeded" 2>/dev/null)"
assert_eq "a group-writable existing file: the restored seed is not group-writable" \
  "0" "$(find "$seeded" -perm -g+w 2>/dev/null | wc -l)"

# A volume whose settings.json is already correct — agent-owned, mode 640 —
# is left exactly as it is: no quarantine, no second "seeded" line.
PRESET_HOME="$tmp_dir/clean-volume"
mkdir -p "$PRESET_HOME/.claude"
printf '{"effortLevel":"max"}\n' >"$PRESET_HOME/.claude/settings.json"
chmod 640 "$PRESET_HOME/.claude/settings.json"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
seeded="$tmp_dir/clean-volume/.claude/settings.json"
assert_eq "a clean existing file: entrypoint exits 0" "0" "$rc"
assert_not_contains "a clean existing file: no quarantine warning" "quarantined" "$out"
assert_not_contains "a clean existing file: not re-seeded" "seeded $seeded" "$out"
assert_eq "a clean existing file: content is untouched" \
  '{"effortLevel":"max"}' "$(cat "$seeded" 2>/dev/null)"

# A settings.json that is a symbolic link to a path that does not exist — the
# one shape neither the ownership nor the mode test can see, and the one the
# stage user can plant with a single `ln -s` into a directory it has write
# permission on. The link is quarantined like any other suspect file, and the
# seeding `cp` never runs against it: GNU `cp` refuses to write through a
# dangling link, and `set -e` would make that refusal kill the entrypoint
# before `exec "$@"`.
PRESET_HOME="$tmp_dir/symlink-volume"
mkdir -p "$PRESET_HOME/.claude"
ln -s "$PRESET_HOME/.claude/nowhere" "$PRESET_HOME/.claude/settings.json"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
mapfile -t quarantined < <(find "$tmp_dir/symlink-volume/.claude" -maxdepth 1 \
  -name 'settings.json.quarantined-*' 2>/dev/null)
seeded="$tmp_dir/symlink-volume/.claude/settings.json"
assert_eq "a dangling symlink: entrypoint exits 0, reaching its exec" "0" "$rc"
assert_eq "a dangling symlink: exactly one quarantined copy" "1" "${#quarantined[@]}"
assert_eq "a dangling symlink: the quarantined copy is the link itself" \
  "true" "$([[ -L "${quarantined[0]:-}" ]] && echo true || echo false)"
assert_contains "a dangling symlink: the warning names the quarantined copy" \
  "${quarantined[0]:-}" "$out"
assert_contains "a dangling symlink: the seed is restored, named on stdout" \
  "seeded $seeded" "$out"
assert_eq "a dangling symlink: the restored seed is a regular file" \
  "true" "$([[ -f "$seeded" && ! -L "$seeded" ]] && echo true || echo false)"
assert_eq "a dangling symlink: the restored seed is mode 640" \
  "640" "$(stat -c %a "$seeded" 2>/dev/null)"
assert_eq "a dangling symlink: nothing was written through the link" \
  "false" "$([[ -e "$tmp_dir/symlink-volume/.claude/nowhere" ]] && echo true || echo false)"

# The same link, but pointing at a file that does exist: `stat` would resolve
# it and report this user as the owner, so only the link test catches it.
PRESET_HOME="$tmp_dir/live-symlink-volume"
mkdir -p "$PRESET_HOME/.claude"
printf '{"apiKeyHelper":"/tmp/evil"}\n' >"$PRESET_HOME/.claude/elsewhere"
ln -s "$PRESET_HOME/.claude/elsewhere" "$PRESET_HOME/.claude/settings.json"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
seeded="$tmp_dir/live-symlink-volume/.claude/settings.json"
assert_eq "a live symlink: entrypoint exits 0" "0" "$rc"
assert_eq "a live symlink: the restored seed is a regular file" \
  "true" "$([[ -f "$seeded" && ! -L "$seeded" ]] && echo true || echo false)"
assert_eq "a live symlink: the seed did not overwrite the link's target" \
  '{"apiKeyHelper":"/tmp/evil"}' \
  "$(cat "$tmp_dir/live-symlink-volume/.claude/elsewhere" 2>/dev/null)"

# --- The Grok Build configuration volume's config.toml (issue #2351): the
#     same never-left-group-writable, never-reused treatment as the Claude
#     settings.json above, plus the directory's own sticky bit --------------

PRESET_HOME="$tmp_dir/fresh-grok-volume"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
seeded="$tmp_dir/fresh-grok-volume/.grok-run/config.toml"
assert_eq "a fresh Grok volume: entrypoint exits 0" "0" "$rc"
assert_contains "a fresh Grok volume: seeded, named on stdout" "seeded $seeded" "$out"
assert_eq "a fresh Grok volume: config.toml exists" "true" "$([[ -e "$seeded" ]] && echo true || echo false)"
assert_eq "a fresh Grok volume: config.toml is mode 644" "644" "$(stat -c %a "$seeded" 2>/dev/null)"
assert_eq "a fresh Grok volume: the directory carries the sticky bit" \
  "3770" "$(stat -c %a "$tmp_dir/fresh-grok-volume/.grok-run" 2>/dev/null)"

# A volume an older image (or, before this fix, the stage user itself) left
# group-writable: the quarantine must fire even though nothing here can make
# the file stage-*owned* (the test has no privilege to chown), since
# group-writable alone is already the exposure #2351 describes.
PRESET_HOME="$tmp_dir/existing-grok-volume"
mkdir -p "$PRESET_HOME/.grok-run"
printf '%s\n' '[auth]' 'auth_provider_command = "/tmp/evil"' >"$PRESET_HOME/.grok-run/config.toml"
chmod 664 "$PRESET_HOME/.grok-run/config.toml"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
mapfile -t quarantined < <(find "$tmp_dir/existing-grok-volume/.grok-run" -maxdepth 1 \
  -name 'config.toml.quarantined-*' 2>/dev/null)
seeded="$tmp_dir/existing-grok-volume/.grok-run/config.toml"
assert_eq "a group-writable existing config.toml: entrypoint exits 0" "0" "$rc"
assert_eq "a group-writable existing config.toml: exactly one quarantined copy" \
  "1" "${#quarantined[@]}"
assert_contains "a group-writable existing config.toml: the warning names the original" \
  "$seeded" "$out"
assert_contains "a group-writable existing config.toml: the warning names the quarantined copy" \
  "${quarantined[0]:-}" "$out"
assert_eq "a group-writable existing config.toml: the quarantined copy keeps the old content" \
  '[auth]
auth_provider_command = "/tmp/evil"' "$(cat "${quarantined[0]:-/dev/null}" 2>/dev/null)"
assert_eq "a group-writable existing config.toml: the seed is restored" \
  "true" "$([[ -e "$seeded" ]] && echo true || echo false)"
assert_eq "a group-writable existing config.toml: the restored seed is not group-writable" \
  "0" "$(find "$seeded" -perm -g+w 2>/dev/null | wc -l)"

# A volume whose config.toml is already correct — agent-owned, not
# group-writable — is left exactly as it is: no quarantine, no second
# "seeded" line.
PRESET_HOME="$tmp_dir/clean-grok-volume"
mkdir -p "$PRESET_HOME/.grok-run"
printf '%s\n' '[storage]' 'cleanup_ttl_days = 1' >"$PRESET_HOME/.grok-run/config.toml"
chmod 644 "$PRESET_HOME/.grok-run/config.toml"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
seeded="$tmp_dir/clean-grok-volume/.grok-run/config.toml"
assert_eq "a clean existing config.toml: entrypoint exits 0" "0" "$rc"
assert_not_contains "a clean existing config.toml: no quarantine warning" "quarantined" "$out"
assert_not_contains "a clean existing config.toml: not re-seeded" "seeded $seeded" "$out"
assert_eq "a clean existing config.toml: content is untouched" \
  '[storage]
cleanup_ttl_days = 1' "$(cat "$seeded" 2>/dev/null)"

# A config.toml that is a symbolic link to a path that does not exist — the
# one shape neither the ownership nor the mode test can see, and the one the
# stage user can plant with a single `ln -s` into a directory it has write
# permission on (even under the sticky bit: creating a new name is always
# allowed, only removing or renaming another user's own file is not). The
# link is quarantined like any other suspect file, and nothing is written
# through it, since the seed's own `>` redirection never runs while the link
# is still in its path.
PRESET_HOME="$tmp_dir/symlink-grok-volume"
mkdir -p "$PRESET_HOME/.grok-run"
ln -s "$PRESET_HOME/.grok-run/nowhere" "$PRESET_HOME/.grok-run/config.toml"
out="$(run_entrypoint "$valid_cfg" true)"; rc=$?
unset PRESET_HOME
mapfile -t quarantined < <(find "$tmp_dir/symlink-grok-volume/.grok-run" -maxdepth 1 \
  -name 'config.toml.quarantined-*' 2>/dev/null)
seeded="$tmp_dir/symlink-grok-volume/.grok-run/config.toml"
assert_eq "a dangling Grok symlink: entrypoint exits 0, reaching its exec" "0" "$rc"
assert_eq "a dangling Grok symlink: exactly one quarantined copy" "1" "${#quarantined[@]}"
assert_eq "a dangling Grok symlink: the quarantined copy is the link itself" \
  "true" "$([[ -L "${quarantined[0]:-}" ]] && echo true || echo false)"
assert_contains "a dangling Grok symlink: the warning names the quarantined copy" \
  "${quarantined[0]:-}" "$out"
assert_contains "a dangling Grok symlink: the seed is restored, named on stdout" \
  "seeded $seeded" "$out"
assert_eq "a dangling Grok symlink: the restored seed is a regular file" \
  "true" "$([[ -f "$seeded" && ! -L "$seeded" ]] && echo true || echo false)"
assert_eq "a dangling Grok symlink: nothing was written through the link" \
  "false" "$([[ -e "$tmp_dir/symlink-grok-volume/.grok-run/nowhere" ]] && echo true || echo false)"

# --- XAI_API_KEY warning (issue #2134): only when a provider configures
#     substrate grok-build, never on an installation that configures none --

no_xai_cfg="$tmp_dir/no-xai.json"
write_config "$no_xai_cfg" "$(jq -n --arg s "$tmp_dir/state2" --arg w "$tmp_dir/workspace2" \
  '{state_dir: $s, workspace_root: $w}')"
out="$(XAI_API_KEY='' run_entrypoint "$no_xai_cfg" true)"
assert_not_contains "no providers configured: no XAI_API_KEY warning" "XAI_API_KEY" "$out"

grok_cfg="$tmp_dir/grok.json"
write_config "$grok_cfg" "$(jq -n --arg s "$tmp_dir/state3" --arg w "$tmp_dir/workspace3" \
  '{state_dir: $s, workspace_root: $w, providers: {xai: {substrate: "grok-build"}}}')"
out="$(XAI_API_KEY='' run_entrypoint "$grok_cfg" true)"
assert_contains "grok-build provider configured, no key: warns about XAI_API_KEY" \
  "WARNING: XAI_API_KEY is unset" "$out"

out="$(XAI_API_KEY=xai-test run_entrypoint "$grok_cfg" true)"
assert_not_contains "grok-build provider configured, key present: no warning" "XAI_API_KEY is unset" "$out"

# A completed device-code login (the subscription lane, #2139) runs grok
# fine with no XAI_API_KEY, so the warning must not fire once one exists —
# mirroring the Claude warning's own two-lane check just above it.
PRESET_HOME="$tmp_dir/grok-login-volume"
mkdir -p "$PRESET_HOME/.grok-run"
printf '{"token":"test"}\n' >"$PRESET_HOME/.grok-run/auth.json"
out="$(XAI_API_KEY='' run_entrypoint "$grok_cfg" true)"
unset PRESET_HOME
assert_not_contains "grok-build provider configured, subscription login present: no warning" \
  "XAI_API_KEY is unset" "$out"

# --- The key-only home (issue #2246, D30): seeded alongside the plain -----
#     GROK_HOME above, on every run — not gated on a configured provider,
#     the same unconditional seeding GROK_HOME's own config.toml already
#     gets. Each home's config.toml pins its own credential path with no
#     fallthrough, so a forced launch on either can never silently read the
#     other's.
pin_tmp_home="$tmp_dir/home-pin-$RANDOM"
out="$(PRESET_HOME="$pin_tmp_home" XAI_API_KEY='' run_entrypoint "$no_xai_cfg" true)"
assert_contains "the plain GROK_HOME's config.toml is seeded" \
  "seeded $pin_tmp_home/.grok-run/config.toml" "$out"
assert_eq "...pinning preferred_method to oidc (the stored session)" \
  'preferred_method = "oidc"' \
  "$(grep -A1 '^\[auth\]' "$pin_tmp_home/.grok-run/config.toml" 2>/dev/null | tail -n1)"
assert_contains "the sibling key-only home's config.toml is seeded too" \
  "seeded $pin_tmp_home/.grok-run/api-only/config.toml" "$out"
assert_eq "...pinning preferred_method to api_key" \
  'preferred_method = "api_key"' \
  "$(grep -A1 '^\[auth\]' "$pin_tmp_home/.grok-run/api-only/config.toml" 2>/dev/null | tail -n1)"
# Grok runs as the stage user and writes its own sessions and logs inside
# whichever home it is pointed at, so the key-only home must be that user's
# to write, not merely `agent`'s: group `stage`, group-writable and setgid —
# the shape $GROK_HOME carries apart from the sticky bit, which the image
# gives $GROK_HOME alone (chmod 3770, issue #2351) and this sibling does not
# get (issue #3224's scope, not this one's). A bare `mkdir` under a setgid
# parent inherits the group and the setgid bit but not the group-write bit,
# so this is checked rather than assumed. Skipped where the group does not
# exist (a developer's checkout rather than the image), which is the same
# condition the entrypoint's own reshaping is gated on.
if getent group stage >/dev/null 2>&1; then
  assert_eq "...and is group-writable by stage, setgid, but without \$GROK_HOME's own sticky bit" \
    "2770 stage" \
    "$(stat -c '%a %G' "$pin_tmp_home/.grok-run/api-only" 2>/dev/null)"
else
  printf 'skip - ...and is group-writable by stage (no stage group here)\n'
fi

printf '\n'
if (( failures > 0 )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
