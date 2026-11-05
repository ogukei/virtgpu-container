#!/usr/bin/env bash
# LINUX (pins workflow), after ci/scan-pins.sh. Publishes its result with GH_TOKEN (the PINS_TOKEN
# PAT; the git remote carries the same token from actions/checkout). No workflow runs on the PR:
# nothing is built until the owner merges it and tags a release.
#   - automatic updates: one PR from the branch pins/update, rebuilt from main on every run
#     (force-pushed), so an open PR always shows the current state; closed when nothing is due
#   - manual decisions: one issue, its body replaced on every run; closed when the list is empty
source "$(dirname "$0")/common.sh"

PINS="$WORK/pins"
BRANCH="pins/update"
PR_TITLE="Pins: automatic updates"
ISSUE_TITLE="Pins: updates that need a decision"
DATE="$(date -u +%Y-%m-%d)"
cd "$ROOT" || exit 1

open_pr="$(gh pr list --head "$BRANCH" --state open --json number --jq '.[0].number // empty')"
if git diff --quiet -- VERSIONS; then
  log "no automatic updates"
  if [[ -n "$open_pr" ]]; then
    gh pr close "$open_pr" --comment "Nothing is due any more (scan of $DATE)." --delete-branch
  fi
else
  {
    echo "Pins scan of $DATE (minor / patch updates published at least ${COOLDOWN_DAYS:-7} days ago${URGENT:+; without the wait: $URGENT}):"
    echo
    cat "$PINS/auto.md"
    echo
    echo "Hashes were recomputed by the scan; CI verifies them again when the release is built."
    echo "Nothing has been built: merge, then tag a release."
  } > "$PINS/pr.md"
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git switch --quiet -C "$BRANCH"
  git commit --quiet -m "Pins: $(sed -e 's/^- //' -e 's/ (.*//' "$PINS/auto.md" | paste -sd ';' - | sed 's/;/; /g')" \
    -m "$(cat "$PINS/auto.md")" -- VERSIONS
  git push --quiet --force origin "$BRANCH"
  if [[ -n "$open_pr" ]]; then
    gh pr edit "$open_pr" --title "$PR_TITLE" --body-file "$PINS/pr.md"
    log "refreshed PR #$open_pr"
  else
    gh pr create --base main --head "$BRANCH" --title "$PR_TITLE" --body-file "$PINS/pr.md"
  fi
fi

issue="$(gh issue list --state open --search "\"$ISSUE_TITLE\" in:title" --json number,title \
  --jq "map(select(.title == \"$ISSUE_TITLE\")) | .[0].number // empty")"
if [[ -s "$PINS/manual.md" ]]; then
  {
    echo "Pins scan of $DATE. Not updated automatically (major updates, llama.cpp, virglrenderer,"
    echo "or something the scan could not do); each needs a manual change and a test on hardware:"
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
