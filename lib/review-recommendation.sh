#!/usr/bin/env bash
#
# lib/review-recommendation.sh — reading a project-review recommendation's own
# tracking field back out of its recommendations file (issue #2030, extended
# by issue #2333 and #2936).
#
# A `review-<date>-R-<nn>` ref never appears in the pull request that
# implements it — only the tech-debt id (or ids) the recommendation's own
# text designates does, on one line inside its `## R-<nn>` section of
# `reviews/project-review-<date>/03-recommendations.md`. Three label shapes
# are read, because three are observed in the wild rather than just the one
# the project-review template now asks for going forward
# (`.claude/skills/project-review/references/output-templates.md`):
# Poetic-Poems/poetic-fiddle's trailing `Tech-debt item(s): …` sentence at the
# end of a recommendation's Approach paragraph, Poetic-Poems/poetic's
# `**Issue:** #N` field on its Severity/Effort/Addresses line, and the
# template's own `**Tracking:** …` field. Two different questions get asked
# of whichever one of those a recommendation's own line carries:
#
#   - which single id should a citing pull request be checked against
#     (`review_recommendation_tech_debt_id`, lib/void-guard.sh's
#     `void_review_item_tech_debt_id`) — only when the line designates
#     exactly one id, because void corroboration checks a citing pull request
#     against one designated id, never "any one of several";
#   - every tracking id the line names at all
#     (`review_recommendation_tracking_ids`, scripts/gather-review-status.sh),
#     because a work-gone clearance has to recognise every shape a line can
#     take — bare, backtick-quoted, singular or "and"-joined plural — to
#     decide whether every one of them is closed.
#
# Both read the id(s) only from the text that follows whichever label
# introduces them, up to the next ` · `-separated field or the end of the
# line, never from a code span or `#NNN`-shaped substring earlier in the same
# sentence or paragraph (`_review_recommendation_tracking_field_text`,
# below) — the exact shape of issue #2936's incident, where a long Approach
# paragraph's own illustrative code spans (`` `npm test` ``, `` `instanceof` ``)
# sat before the paragraph's trailing `Tech-debt item: #451.` sentence and
# were read as if they were tracking ids themselves.
#
# Both also share the one step that is genuinely fiddly: isolating the
# recommendation's own section so a neighbouring recommendation's tracking
# line can never bleed over (`review_recommendation_section`, below).
#
# Sourced, never executed: it sets no shell options, because agent-cycle.sh
# runs under `set -euo pipefail`.

# review_recommendation_section ITEM SLUG [BRANCH] [GH_BIN]
# Isolate the Markdown section a `review-<date>-R-<nn>` ref names, from its
# `## R-<nn> — …` heading up to (not including) the next `## ` heading or end
# of file, read from SLUG's `reviews/project-review-<date>/03-recommendations.md`
# on BRANCH.
#
# BRANCH is resolved live (one extra `gh api repos/<slug>` call) when empty —
# the original shape lib/void-guard.sh's callers need, since none of them
# already knows SLUG's default branch. A caller that already knows it (every
# scripts/gather-*.sh script takes it as its own argument) should pass it
# instead, so this never pays for a read its own caller's caller already did.
#
# Prints the section and returns 0 on success. Prints nothing and returns 1
# the moment anything is not exactly as expected — ITEM is not shaped like a
# recommendation ref, SLUG is empty, the recommendations file cannot be
# fetched, or no heading for this recommendation number exists — so a caller
# falls through to whatever it does when a recommendation cannot be resolved,
# rather than this function fabricating a section from a half-read file.
review_recommendation_section() {
  local item="$1" slug="$2" branch="${3:-}" gh_bin="${4:-gh}"
  local date rec_id path api_out content section

  [[ "$item" =~ ^review-([0-9]{4}-[0-9]{2}-[0-9]{2})-(R-[0-9]+)$ ]] || return 1
  date="${BASH_REMATCH[1]}"
  rec_id="${BASH_REMATCH[2]}"
  [[ -n "$slug" ]] || return 1

  if [[ -z "$branch" ]]; then
    branch="$("$gh_bin" api "repos/$slug" --jq '.default_branch' 2>/dev/null)" || branch=""
    [[ -n "$branch" ]] || branch="main"
  fi

  path="reviews/project-review-$date/03-recommendations.md"
  api_out="$("$gh_bin" api "repos/$slug/contents/$path?ref=$branch" 2>/dev/null)" || return 1
  [[ -n "$api_out" ]] || return 1
  content="$(jq -r '.content // empty' <<<"$api_out" 2>/dev/null | tr -d '\n' | base64 -d 2>/dev/null)"
  [[ -n "$content" ]] || return 1

  section="$(awk -v id="$rec_id" '
    $0 ~ ("^## " id "([ \t]|$)") { capture = 1; print; next }
    capture && /^## / { exit }
    capture { print }
  ' <<<"$content")"
  [[ -n "$section" ]] || return 1

  printf '%s' "$section"
}

# _review_recommendation_tracking_field_text SECTION
# The text of this recommendation's own tracking field, scoped to exactly the
# text that follows whichever label introduces it on its own line — never
# anything earlier in the same line or paragraph. Three labels are
# recognised, matched by `grep -m1` in whichever order they appear in SECTION:
# `Tech-debt item(s):` (Poetic-Poems/poetic-fiddle's trailing-sentence form),
# `**Issue:**` (Poetic-Poems/poetic's ` · `-joined field form), and
# `**Tracking:**` (the project-review template's own field, going forward).
# `sed`'s greedy `.*` always matches the *rightmost* occurrence of the label
# on the matched line, so nothing earlier on that line — a code span, a
# `#NNN`-shaped substring in an unrelated sentence — ever becomes part of the
# returned text (issue #2936); a trailing ` · <next field>` is cut too, so a
# field after this one on the same ` · `-joined line is never read as part of
# it either. Prints nothing and returns 1 when none of the three labels
# appears anywhere in SECTION.
_review_recommendation_tracking_field_text() {
  local section="$1" line text
  line="$(grep -m1 -E 'Tech-debt items?:|\*\*Issue:\*\*|\*\*Tracking:\*\*' <<<"$section")"
  [[ -n "$line" ]] || return 1
  text="$(sed -E 's/.*(Tech-debt items?:|\*\*Issue:\*\*|\*\*Tracking:\*\*) *//' <<<"$line")"
  printf '%s' "${text%% ·*}"
}

# _review_recommendation_field_ids FIELD_TEXT
# Every tracking id FIELD_TEXT names, one per line — whichever of the shapes
# observed in the wild it is written in:
#
#   `TD-PPpfid-26080907`.                    -> TD-PPpfid-26080907
#   #447.                                    -> 447
#   #432 and #437.                           -> 432
#                                                437
#
# The backtick form takes priority when FIELD_TEXT somehow carries both — it
# is the more specific citation, and nothing mints a recommendation naming
# both a register id and an issue number for the same gap — but every
# backtick-quoted id is emitted, not just the first: a field naming two
# register ids only resolves once both of them do (issue #2355), never once
# either alone does. A bare id only matches a standalone `#NNN`; one prefixed
# with an `owner/repo` form (`owner/repo#123`) names a different repository's
# issue and is never emitted here, since resolving it against this
# repository's own open-issue digest would answer for the wrong repo entirely
# (issue #2355). Prints nothing and returns 1 when FIELD_TEXT names no id at
# all.
_review_recommendation_field_ids() {
  local text="$1" ids
  # shellcheck disable=SC2016  # the backticks are literal Markdown, not command substitution.
  ids="$(grep -oE '`[^`]+`' <<<"$text" | sed -E 's/^`(.*)`$/\1/')"
  if [[ -n "$ids" ]]; then
    printf '%s\n' "$ids"
    return 0
  fi
  # Drop any complete owner/repo#NNN span before matching bare ids, so a
  # cross-repository reference is never stripped down to a standalone number.
  ids="$(sed -E 's/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+#[0-9]+//g' <<<"$text" \
    | grep -oE '#[0-9]+' | tr -d '#')"
  [[ -n "$ids" ]] || return 1
  printf '%s\n' "$ids"
}

# review_recommendation_tracking_ids ITEM SLUG [BRANCH] [GH_BIN]
# Every tracking id this recommendation's own tracking field names, one per
# line — see _review_recommendation_tracking_field_text for which label
# introduces that field and _review_recommendation_field_ids for the shapes
# its text can take. Prints nothing and returns 1 when the section cannot be
# resolved (review_recommendation_section's own failure modes), or is
# resolved but names no tracking id at all (issue #2171's "no twin to
# resolve" case, left to the caller).
review_recommendation_tracking_ids() {
  local section field
  section="$(review_recommendation_section "$@")" || return 1
  field="$(_review_recommendation_tracking_field_text "$section")" || return 1
  _review_recommendation_field_ids "$field"
}

# review_recommendation_tech_debt_id ITEM SLUG [BRANCH] [GH_BIN]
# The single id a citing pull request is expected to name — the one id
# review_recommendation_tracking_ids resolves, when it resolves to exactly
# one. A tracking field naming more than one id (two register ids, or several
# "and"-joined bare issues) resolves to nothing here: void corroboration
# checks a citing pull request against one designated id, never "any one of
# several", so a multi-id field is left to review_recommendation_tracking_ids'
# own all-must-close reading (scripts/gather-review-status.sh) instead.
# Prints nothing and returns 1 when the section cannot be resolved, the field
# names no id, or it names more than one.
review_recommendation_tech_debt_id() {
  local ids
  ids="$(review_recommendation_tracking_ids "$@")" || return 1
  [[ "$(wc -l <<<"$ids")" == "1" ]] || return 1
  printf '%s' "$ids"
}
