#!/usr/bin/env bash
# LINUX (pins workflow), after .github/workflows/ci/scan-pins.sh. Publishes its result with GH_TOKEN (the PINS_TOKEN
# PAT; the git remote carries the same token from actions/checkout). No workflow runs on the PRs:
# nothing is built until the owner merges one and tags a release.
#   - two PRs, from the branches pins/update (safe updates) and pins/review (decision + hardware test),
#     each rebuilt from main on every run (force-pushed), so an open PR always shows the current
#     state; closed when nothing is due
#   - what the scan could not write: one issue, its body replaced on every run; closed when empty
source "$(dirname "$0")/common.sh"

PINS="$WORK/pins"
ISSUE_TITLE="Pins: updates that need a decision"
DATE="$(date -u +%Y-%m-%d)"
cd "$ROOT" || exit 1
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# publish_pr <kind> <title> <intro>: the branch pins/<kind> gets the kind's copy of the pinned files
publish_pr() {
  local kind="$1" title="$2" intro="$3" branch="pins/$1" open_pr
  open_pr="$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')"
  git switch --quiet -C "$branch" main
  cp "$PINS/$kind"/* "$ROOT/"
  if git diff --quiet; then
    log "$kind: nothing due"
    if [[ -n "$open_pr" ]]; then
      gh pr close "$open_pr" --comment "Nothing is due any more (scan of $DATE)." --delete-branch
    fi
    return 0
  fi
  {
    echo "$intro"
    echo
    cat "$PINS/$kind.md"
    echo
    echo "Hashes were recomputed by the scan; CI verifies them again when the release is built."
    echo "Nothing has been built: merge, then tag a release."
  } > "$PINS/$kind-pr.md"
  git commit --quiet --all -m "$title" -m "$(cat "$PINS/$kind.md")"
  git push --quiet --force origin "$branch"
  if [[ -n "$open_pr" ]]; then
    gh pr edit "$open_pr" --title "$title" --body-file "$PINS/$kind-pr.md"
    log "refreshed PR #$open_pr"
  else
    gh pr create --base main --head "$branch" --title "$title" --body-file "$PINS/$kind-pr.md"
  fi
}

publish_pr update "Update upstream pins" \
  "Pins scan of $DATE (minor / patch updates published at least ${COOLDOWN_DAYS:-7} days ago${URGENT:+; without the wait: $URGENT}):"
publish_pr review "Update upstream pins that need a review" \
  "Pins scan of $DATE. Majors, llama.cpp master, virglrenderer, the next Fedora, Rust: each needs a decision and a test on hardware before it ships:"

issue="$(gh issue list --state open --search "\"$ISSUE_TITLE\" in:title" --json number,title \
  --jq "map(select(.title == \"$ISSUE_TITLE\")) | .[0].number // empty")"
if [[ -s "$PINS/manual.md" ]]; then
  {
    echo "Pins scan of $DATE. The scan found these but could not write the change itself:"
    echo
    cat "$PINS/manual.md"
  } > "$PINS/issue.md"
  if [[ -n "$issue" ]]; then
    gh issue edit "$issue" --body-file "$PINS/issue.md"
    log "refreshed issue #$issue"
  else
    gh issue create --title "$ISSUE_TITLE" --body-file "$PINS/issue.md"
  fi
elif [[ -n "$issue" ]]; then
  gh issue close "$issue" --comment "Nothing is pending (scan of $DATE)."
fi
