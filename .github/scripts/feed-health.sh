#!/usr/bin/env bash
# Feed health: is the newest release recent, and did the last publish run
# succeed? Used by .github/workflows/watch.yml (and runnable by hand with a
# token that can read this repository).
#
#   feed-health.sh check      print the state, exit 0 healthy, 1 unhealthy
#   feed-health.sh kick       dispatch publish.yml when a release is due and
#                             no publish run is queued or running
#   feed-health.sh alert      open (or update) the "feed-stale" issue while
#                             unhealthy, close it when healthy
#
# Environment: GH_TOKEN, REPO (owner/name; default $GITHUB_REPOSITORY),
# STALE_AFTER_MIN (default 720), DUE_AFTER_MIN (default 55),
# FAIL_RUNS (consecutive failed runs that raise the alert; default 2).
set -euo pipefail

REPO="${REPO:-${GITHUB_REPOSITORY:?set REPO or GITHUB_REPOSITORY}}"
STALE_AFTER_MIN="${STALE_AFTER_MIN:-720}"
FAIL_RUNS="${FAIL_RUNS:-2}"
DUE_AFTER_MIN="${DUE_AFTER_MIN:-55}"
LABEL="feed-stale"
TITLE="Feed publish failing"

now_s() { date -u +%s; }

# newest_release prints "<tag> <published_at>" of the highest v1-N release
# that is published (not a draft), or nothing.
newest_release() {
  gh release list --repo "$REPO" --limit 200 --json tagName,publishedAt,isDraft \
    --jq '[.[] | select(.isDraft | not) | select(.tagName | test("^v1-[0-9]+$"))]
          | sort_by(.tagName | ltrimstr("v1-") | tonumber) | reverse | .[0]
          | select(. != null) | "\(.tagName) \(.publishedAt)"'
}

# runs prints the recent publish runs as JSON.
runs() {
  gh run list --repo "$REPO" --workflow publish.yml --limit 20 \
    --json databaseId,status,conclusion,createdAt,event,url
}

# failure_detail prints the failing step of a run and its error line, from
# the run's own job record and log.
failure_detail() {
  local id="$1" step line
  step="$(gh run view "$id" --repo "$REPO" --json jobs \
    --jq '[.jobs[] | . as $j | .steps[] | select(.conclusion == "failure") | "\($j.name) / \(.name)"][0] // "unknown step"' 2>/dev/null || true)"
  line="$(gh run view "$id" --repo "$REPO" --log-failed 2>/dev/null \
    | sed -E 's/\x1b\[[0-9;]*m//g' \
    | { grep -E '##\[error\]|[Ee]rror|refus|FAIL' || true; } | { grep -v 'Process completed with exit code' || true; } | tail -n 1 \
    | sed -E 's/^[^\t]*\t[^\t]*\t//; s/^[0-9T:.Z-]+ //' | tr -d '`@' | cut -c1-300 || true)"
  printf 'Failing step: %s\nError line: `%s`\n' "${step:-unknown step}" "${line:-(none found in the log)}"
}

# state sets TAG, AGE_MIN, ACTIVE (0/1), FAILED_URL ("" unless the last
# FAIL_RUNS finished runs all failed; the newest of them), FAILED_DETAIL and
# PROBLEMS (one line each).
state() {
  local rel r
  rel="$(newest_release)"
  TAG="${rel%% *}"
  if [ -z "$rel" ]; then
    TAG="(none)"
    AGE_MIN=999999
  else
    local pub="${rel#* }"
    AGE_MIN=$(( ( $(now_s) - $(date -u -d "$pub" +%s) ) / 60 ))
  fi
  r="$(runs)"
  ACTIVE="$(jq -r '[.[] | select(.status != "completed")] | if length > 0 then 1 else 0 end' <<<"$r")"
  # The last FAIL_RUNS runs that finished (scheduled, or dispatched by the
  # outside scheduler). "cancelled" is not a failure: a queued run is
  # cancelled when a newer one replaces it (concurrency group).
  FAILED_URL="$(jq -r --argjson n "$FAIL_RUNS" '[.[] | select(.status == "completed" and .conclusion != "cancelled" and .conclusion != "skipped"
      and (.event == "schedule" or .event == "workflow_dispatch"))][:$n]
    | select(length == $n and all(.[]; .conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure"))
    | .[0].url' <<<"$r")"
  FAILED_DETAIL=""
  if [ -n "$FAILED_URL" ]; then
    FAILED_DETAIL="$(failure_detail "${FAILED_URL##*/}")"
  fi
  PROBLEMS=""
  if [ "$AGE_MIN" -gt "$STALE_AFTER_MIN" ]; then
    PROBLEMS+="- The newest release ${TAG} is ${AGE_MIN} minutes old (limit ${STALE_AFTER_MIN})."$'\n'
  fi
  if [ -n "$FAILED_URL" ]; then
    PROBLEMS+="- The last ${FAIL_RUNS} publish runs failed: ${FAILED_URL}"$'\n'"${FAILED_DETAIL}"$'\n'
  fi
}

cmd_check() {
  state
  echo "newest=${TAG} age_min=${AGE_MIN} active_run=${ACTIVE} last_failed=${FAILED_URL:-no}"
  [ -z "$PROBLEMS" ] || { printf '%s' "$PROBLEMS"; return 1; }
}

cmd_kick() {
  state
  if [ "$ACTIVE" = "1" ]; then
    echo "a publish run is queued or running: nothing to do"
    return 0
  fi
  if [ "$AGE_MIN" -lt "$DUE_AFTER_MIN" ]; then
    echo "newest release ${TAG} is ${AGE_MIN} minutes old: not due"
    return 0
  fi
  echo "newest release ${TAG} is ${AGE_MIN} minutes old: dispatching publish.yml"
  # No inputs: a dispatch from a scheduler never overrides a guard.
  gh workflow run publish.yml --repo "$REPO" --ref main
}

cmd_alert() {
  state
  local open
  open="$(gh issue list --repo "$REPO" --label "$LABEL" --state open --limit 1 --json number --jq '.[0].number // empty')"
  if [ -n "$PROBLEMS" ]; then
    local body
    body="$(printf 'The feed watch found a problem at %s UTC:\n\n%s\nPlatforms keep the data they have and show it as out of date. Steps: check the last publish run, fix the cause, then dispatch publish.yml. This issue closes itself when a fresh release is out and the last run succeeded.\n' \
      "$(date -u '+%Y-%m-%d %H:%M')" "$PROBLEMS")"
    if [ -z "$open" ]; then
      gh label create "$LABEL" --repo "$REPO" --color B60205 \
        --description "The bundle feed is stale or the publisher failed" >/dev/null 2>&1 || true
      gh issue create --repo "$REPO" --title "$TITLE" --label "$LABEL" --body "$body"
    else
      # Keep the open issue current; a new failed run adds a comment so the
      # watchers are told again.
      gh issue edit "$open" --repo "$REPO" --title "$TITLE" --body "$body" >/dev/null
      if [ -n "$FAILED_URL" ] && ! gh issue view "$open" --repo "$REPO" --json comments \
           --jq '.comments[].body' | grep -qF "$FAILED_URL"; then
        gh issue comment "$open" --repo "$REPO" --body "Another publish run failed: ${FAILED_URL}"
      fi
    fi
    return 1
  fi
  if [ -n "$open" ]; then
    gh issue close "$open" --repo "$REPO" \
      --comment "Recovered: newest release ${TAG} is ${AGE_MIN} minutes old and the last publish run succeeded."
  fi
  echo "healthy: newest=${TAG} age_min=${AGE_MIN}"
}

case "${1:-check}" in
  check) cmd_check ;;
  kick) cmd_kick ;;
  alert) cmd_alert ;;
  *) echo "usage: $0 check|kick|alert" >&2; exit 2 ;;
esac
