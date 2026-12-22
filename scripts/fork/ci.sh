#!/usr/bin/env bash
# Thin client of the GitHub REST API for the CI runs of the i2z1 fork of
# openchamber (repository i2z1/openchamber): list runs, wait for the run of
# one commit, read failed-job annotations, download failed-job logs, dispatch a
# workflow, show the core quota; `scheduled [--disable]` lists the fork branch's
# `schedule:` workflows with their GitHub state and disables active ones (exit 1
# while one is active; a future upstream merge can re-enable one). Exit codes:
# 0 success; `wait` exits 1 when the run failed or was cancelled, 2 on timeout,
# 3 when no run appeared within --appear-min; other errors exit 2 with the message.
# Installed as a copy at /usr/local/bin/oc-fork-ci.sh; called by the session
# and by oc-fork-deploy.sh (as root, inside the transient systemd unit, from
# any cwd — nothing here touches the filesystem or git state).

set -euo pipefail

OC_FORK_API="${OC_FORK_API:-https://api.github.com}"
OC_FORK_REPO="${OC_FORK_REPO:-i2z1/openchamber}"
OC_FORK_BRANCH="${OC_FORK_BRANCH:-fork}"
OC_FORK_GIT_CREDENTIALS="${OC_FORK_GIT_CREDENTIALS:-/home/developer/.git-credentials}"
DEFAULT_WORKFLOW=".github/workflows/fork-checks.yml"

TOKEN="" API_CODE=0 API_BODY="" API_RATE_REMAINING="" API_RATE_RESET="" API_LOCATION="" SCHEDULED_FILES="" ACTIVE_SCHEDULED=""

warn() { printf 'ci: %s\n' "$1" >&2; }
die() { printf 'ci: %s\n' "$2" >&2; exit "$1"; }
usage() { printf 'usage: ci.sh runs|wait <branch> ... | annotations <run-id> | logs <run-id> [--job SUB] | dispatch <workflow> --ref <branch> | rate | scheduled [--disable]\n' >&2; }

# Classic token for the higher API quota. GITHUB_TOKEN wins; otherwise it
# comes from the git credential store, so it also works for root inside the
# deploy unit. Empty result means "call the API unauthenticated" (60 req/h
# still works for this public repository).
gh_token() {
  if [ -n "${GITHUB_TOKEN:-}" ]; then printf '%s' "$GITHUB_TOKEN"; return 0; fi
  [ -f "$OC_FORK_GIT_CREDENTIALS" ] || return 0
  # The store file goes through the helper's own argument (a literal `--file`
  # on `git credential` is an unknown option on this git); prompting is pinned
  # off so a miss fails instead of hanging the unit.
  printf 'protocol=https\nhost=github.com\n' \
    | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true \
      timeout 10 git -c "credential.helper=store --file=$OC_FORK_GIT_CREDENTIALS" credential fill 2>/dev/null \
    | sed -n 's/^password=//p'
}

# One API request. The token reaches curl through its config read from
# stdin, so it never lands on a command line (visible in ps) or on disk.
# Every curl carries -m 30.
api() { # METHOD PATH [QUERY] [JSON_BODY]
  local method="$1" path="$2" query="${3:-}" body="${4:-}" tmpb tmph code
  if [ -z "$TOKEN" ]; then TOKEN=$(gh_token || true); fi
  tmpb=$(mktemp); tmph=$(mktemp)
  if ! code=$(
    {
      printf 'header = "Accept: application/vnd.github+json"\n'
      if [ -n "$TOKEN" ]; then printf 'header = "Authorization: Bearer %s"\n' "$TOKEN"; fi
    } | curl -sS -m 30 -X "$method" -D "$tmph" -o "$tmpb" --config - \
      -w '%{http_code}' ${body:+--data "$body"} "$OC_FORK_API$path${query:+?$query}"
  ); then
    rm -f "$tmpb" "$tmph"
    die 2 "request to $path failed (curl or network error)"
  fi
  API_CODE=$code
  API_BODY=$(cat "$tmpb"); rm -f "$tmpb"
  API_RATE_REMAINING=$(awk 'tolower($1)=="x-ratelimit-remaining:" {gsub("\r",""); print $2; exit}' "$tmph")
  API_RATE_RESET=$(awk 'tolower($1)=="x-ratelimit-reset:" {gsub("\r",""); print $2; exit}' "$tmph")
  API_LOCATION=$(awk 'tolower($1)=="location:" {sub(/^[^:]*: */,""); sub(/\r$/,""); print; exit}' "$tmph")
  rm -f "$tmph"
}

# 2xx or die. A 403/429 with an exhausted quota sleeps until the reset and
# retries exactly once (the only retry here); any other non-2xx answer is
# fatal and carries the API's own message.
api_json() { # METHOD PATH [QUERY] [JSON_BODY]
  local method="$1" path="$2" query="${3:-}" body="${4:-}" retried=0 msg wait_s
  while :; do
    api "$method" "$path" "$query" "$body"
    if [ "$API_CODE" = 403 ] || [ "$API_CODE" = 429 ]; then
      if [ "$retried" = 0 ] && [ "$API_RATE_REMAINING" = 0 ] && [ -n "$API_RATE_RESET" ]; then
        wait_s=$((API_RATE_RESET - $(date +%s) + 1))
        if [ "$wait_s" -lt 1 ]; then wait_s=1; fi
        warn "core quota exhausted; sleeping ${wait_s}s until the reset"
        retried=1; sleep "$wait_s"; continue
      fi
    elif [[ "$API_CODE" == 2* ]]; then
      return 0
    fi
    msg=$(jq -r '.message // empty' <<<"$API_BODY" 2>/dev/null || true)
    die 2 "GitHub API $API_CODE on $path: ${msg:-no message in the answer}"
  done
}

urlenc() { jq -rn --arg s "$1" '$s | @uri'; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
opt_value() { [ $# -ge 2 ] || die 2 "missing value for $1"; printf '%s\n' "$2"; }

cmd_runs() {
  local branch="$1"; shift || true
  local sha="" workflow="" total=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --sha) sha=$(lower "$(opt_value "$@")"); shift 2 ;;
      --workflow) workflow=$(opt_value "$@"); shift 2 ;;
      *) die 2 "unknown option for runs: $1" ;;
    esac
  done
  api_json GET "/repos/$OC_FORK_REPO/actions/runs" "branch=$(urlenc "$branch")&event=push&per_page=100"
  printf '%-13s %-38s %-10s %-12s %-8s %5s  %s\n' RUN_ID WORKFLOW STATUS CONCLUSION SHA RUN CREATED_AT
  local id path status conclusion sha7 runno created
  while IFS=$'\t' read -r id path status conclusion sha7 runno created; do
    printf '%-13s %-38s %-10s %-12s %-8s %5s  %s\n' \
      "$id" "$path" "$status" "$conclusion" "$sha7" "$runno" "$created"
    total=$((total + 1))
  done < <(jq -r --arg sha "$sha" --arg wf "$workflow" '
      [.workflow_runs[]?
      | select($sha == "" or (.head_sha | ascii_downcase | startswith($sha)))
      | select($wf == "" or .path == $wf)]
      | .[:10][]
      | [.id, .path, .status, (.conclusion // "-"), (.head_sha[0:7]),
         (.run_number | tostring), .created_at] | @tsv' <<<"$API_BODY")
  [ "$total" -gt 0 ] || warn "no matching push runs on branch $branch"
}

cmd_wait() {
  local branch="$1"; shift || true
  local sha="" workflow="$DEFAULT_WORKFLOW" timeout_min=180 interval=60 appear_min=15
  local status conclusion run_id appear_deadline deadline
  while [ $# -gt 0 ]; do
    case "$1" in
      --sha) sha=$(lower "$(opt_value "$@")"); shift 2 ;;
      --workflow) workflow=$(opt_value "$@"); shift 2 ;;
      --timeout-min) timeout_min=$(opt_value "$@"); shift 2 ;;
      --interval) interval=$(opt_value "$@"); shift 2 ;;
      --appear-min) appear_min=$(opt_value "$@"); shift 2 ;;
      *) die 2 "unknown option for wait: $1" ;;
    esac
  done
  [ -n "$sha" ] || die 2 "wait needs --sha SHA"
  appear_deadline=$((SECONDS + appear_min * 60))
  # Appear phase: one list request per poll; the API answers newest-first,
  # so the first hit is the newest run of the workflow for this sha (pushed
  # or dispatched by hand).
  while :; do
    api_json GET "/repos/$OC_FORK_REPO/actions/runs" \
      "branch=$(urlenc "$branch")&per_page=50"
    run_id=$(jq -r --arg sha "$sha" --arg wf "$workflow" '
        [.workflow_runs[]?
        | select(.head_sha | ascii_downcase | startswith($sha))
        | select(.path == $wf)][0].id // empty' <<<"$API_BODY")
    if [ -n "$run_id" ]; then break; fi
    if [ "$SECONDS" -ge "$appear_deadline" ]; then
      warn "no run of $workflow for $sha appeared on $branch within ${appear_min} min"
      exit 3
    fi
    sleep "$interval"
  done
  warn "run $run_id found; polling every ${interval}s"
  # Completion phase: single-run requests only, still one per poll.
  deadline=$((SECONDS + timeout_min * 60))
  while :; do
    api_json GET "/repos/$OC_FORK_REPO/actions/runs/$run_id"
    status=$(jq -r '.status // empty' <<<"$API_BODY")
    conclusion=$(jq -r '.conclusion // empty' <<<"$API_BODY")
    if [ "$status" = "completed" ]; then
      if [ "$conclusion" = "success" ]; then exit 0; fi
      warn "run $run_id completed with conclusion: ${conclusion:-none}"
      exit 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      warn "run $run_id still '$status' after ${timeout_min} min"; exit 2
    fi
    sleep "$interval"
  done
}

cmd_annotations() {
  local run_id="${1:-}"
  [ -n "$run_id" ] || die 2 "usage: annotations <run-id>"
  api_json GET "/repos/$OC_FORK_REPO/actions/runs/$run_id/jobs" "per_page=100"
  local found=0
  # Job id doubles as the check-run id for Actions jobs; at most 15
  # annotations per job, as GitHub keeps them after the first few anyway.
  while IFS=$'\t' read -r job_id job_name job_concl; do
    [ -n "$job_id" ] || continue
    found=1
    printf 'job: %s (%s)\n' "$job_name" "$job_concl"
    api_json GET "/repos/$OC_FORK_REPO/check-runs/$job_id/annotations" "per_page=15"
    if [ "$(jq 'length' <<<"$API_BODY")" -eq 0 ]; then printf '  (no annotations)\n'; continue; fi
    jq -r '.[] | "  \(.annotation_level // .level // "-") \(.path // "-"):\(.start_line // 0) \(.message | gsub("[\\r\\n]+"; " "))"' <<<"$API_BODY"
  done < <(jq -r '.jobs[]? | select((.conclusion // "") != "success" and (.conclusion // "") != "skipped" and (.conclusion // "") != "neutral") | [.id, .name, (.conclusion // "-")] | @tsv' <<<"$API_BODY")
  [ "$found" = 1 ] || warn "no failed (non-success) jobs in run $run_id"
}

cmd_logs() {
  local run_id="${1:-}"
  [ -n "$run_id" ] || die 2 "usage: logs <run-id> [--job SUBSTRING]"
  shift || true
  local job_sub="" jobs
  while [ $# -gt 0 ]; do
    case "$1" in
      --job) job_sub=$(opt_value "$@"); shift 2 ;;
      *) die 2 "unknown option for logs: $1" ;;
    esac
  done
  api_json GET "/repos/$OC_FORK_REPO/actions/runs/$run_id/jobs" "per_page=100"
  if [ -n "$job_sub" ]; then
    jobs=$(jq -r --arg s "$job_sub" '.jobs[]? | select(.name | contains($s)) | [.id, .name] | @tsv' <<<"$API_BODY")
  else
    jobs=$(jq -r '.jobs[]? | select((.conclusion // "") != "success") | [.id, .name] | @tsv' <<<"$API_BODY")
  fi
  [ -n "$jobs" ] || die 2 "no matching jobs in run $run_id"
  while IFS=$'\t' read -r job_id job_name; do
    [ -n "$job_id" ] || continue
    printf '===== %s =====\n' "$job_name"
    # The logs endpoint answers 302 with a signed URL on another host; the
    # Authorization header must not travel there, so the redirect is followed
    # by hand: authenticated request first, unauthenticated download second.
    api GET "/repos/$OC_FORK_REPO/actions/jobs/$job_id/logs"
    if [ "$API_CODE" = 302 ] && [ -n "$API_LOCATION" ]; then
      curl -sS -m 120 -L "$API_LOCATION" || die 2 "cannot download the log of job $job_id"
    elif [ "$API_CODE" = 200 ]; then
      printf '%s\n' "$API_BODY"
    else
      die 2 "logs of job $job_id: HTTP $API_CODE $(jq -r '.message // empty' <<<"$API_BODY" 2>/dev/null || true)"
    fi
  done <<<"$jobs"
}

cmd_dispatch() {
  local wf="${1:-}"
  [ -n "$wf" ] || die 2 "usage: dispatch <workflow-path> --ref <branch>"
  shift || true
  local ref=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --ref) ref=$(opt_value "$@"); shift 2 ;;
      *) die 2 "unknown option for dispatch: $1" ;;
    esac
  done
  [ -n "$ref" ] || die 2 "dispatch needs --ref <branch>"
  api_json POST "/repos/$OC_FORK_REPO/actions/workflows/$(urlenc "$wf")/dispatches" \
    "" "$(jq -cn --arg r "$ref" '{ref: $r}')"
  printf 'dispatched %s on ref %s (HTTP %s)\n' "$wf" "$ref" "$API_CODE"
}

cmd_rate() {
  api_json GET "/rate_limit"
  jq -r '.resources.core | "core remaining=\(.remaining) limit=\(.limit) reset=\(.reset | strftime("%Y-%m-%dT%H:%M:%SZ")) (UTC)"' <<<"$API_BODY"
}

# Print "<state> <path> <id>" per scheduled file (missing = not on GitHub); fills ACTIVE_SCHEDULED with "path id" lines of the active ones.
report_scheduled() {
  ACTIVE_SCHEDULED=""
  local path state id
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    read -r state id < <(jq -r --arg p "$path" '(.workflows[]? | select(.path == $p) | "\(.state // "-") \(.id)") // "missing -"' <<<"$1")
    if [ "$state" = "missing" ]; then printf 'missing %s -\n' "$path"; continue; fi
    printf '%s %s %s\n' "$state" "$path" "$id"
    if [ "$state" = "active" ]; then ACTIVE_SCHEDULED+="$path $id"$'\n'; fi
  done <<<"$SCHEDULED_FILES"
}

cmd_scheduled() { # [--disable]
  local disable=0
  while [ $# -gt 0 ]; do case "$1" in --disable) disable=1 ;; *) die 2 "unknown option for scheduled: $1" ;; esac; shift; done
  [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || echo false)" = true ] || die 2 "scheduled needs a repository as the working directory"
  local ref="refs/remotes/origin/$OC_FORK_BRANCH" tree path state id
  tree=$(git ls-tree -r --name-only "$ref" -- .github/workflows) || die 2 "cannot list workflows in $ref (fetch origin/$OC_FORK_BRANCH first)"
  # schedule: at the top level or under a job makes GitHub run the workflow.
  SCHEDULED_FILES=""; while IFS= read -r path; do
    if git show "$ref:$path" 2>/dev/null | grep -Eq '^[[:space:]]*schedule:'; then SCHEDULED_FILES+="$path"$'\n'; fi
  done <<<"$tree"
  api_json GET "/repos/$OC_FORK_REPO/actions/workflows" "per_page=100"
  report_scheduled "$API_BODY"
  [ "$disable" = 0 ] && { [ -n "$ACTIVE_SCHEDULED" ] && exit 1; exit 0; } || true
  [ -n "$ACTIVE_SCHEDULED" ] || { warn "no active scheduled workflows to disable"; exit 0; }
  while read -r path id; do
    [ -n "$path" ] || continue
    api_json PUT "/repos/$OC_FORK_REPO/actions/workflows/$id/disable" && printf 'disabled %s\n' "$path"
  done <<<"$ACTIVE_SCHEDULED"
  api_json GET "/repos/$OC_FORK_REPO/actions/workflows" "per_page=100" # confirm they stuck
  report_scheduled "$API_BODY"
  [ -n "$ACTIVE_SCHEDULED" ] && { warn "scheduled workflows still active after --disable"; exit 1; } || true
}

main() {
  [ $# -ge 1 ] || { usage; exit 2; }
  local cmd="$1"; shift || true
  case "$cmd" in
    runs) cmd_runs "${1:-$OC_FORK_BRANCH}" "${@:2}" ;;
    wait) cmd_wait "${1:-$OC_FORK_BRANCH}" "${@:2}" ;;
    annotations) cmd_annotations "$@" ;;
    logs) cmd_logs "$@" ;;
    dispatch) cmd_dispatch "$@" ;;
    rate) cmd_rate ;;
    scheduled) cmd_scheduled "$@" ;;
    *) usage; exit 2 ;;
  esac
}
main "$@"
