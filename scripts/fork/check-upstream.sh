#!/usr/bin/env bash
# Daily fork bookkeeping probe for the i2z1 fork of openchamber.
#
# Answers one question for the OpenChamber scheduler: does a session have
# work to do today? Reasons are printed as KEY=VALUE lines, one per line:
# a newer odd-patch upstream tag, a failed or wedged deploy, a pacman package
# waiting to be installed, an interrupted upstream merge branch. Contract:
# exit 0 with reasons on stdout when there is work, exit 1 with no stdout
# when there is none, exit 2 on any error. --json swaps the reason lines for
# one JSON object with the same keys (the branch list becomes an array).
#
# Installed as a copy at /usr/local/bin/oc-fork-check-upstream.sh; called
# once a day by the scheduler with the repository checkout as cwd. Siblings
# are resolved from this file's directory (installed oc-fork-<name>.sh name
# first), so the copy in /usr/local/bin and the copy in the repo both work.

set -euo pipefail

OC_FORK_UPSTREAM_URL="${OC_FORK_UPSTREAM_URL:-https://github.com/openchamber/openchamber.git}"
OC_FORK_BRANCH="${OC_FORK_BRANCH:-fork}"
# The pacman versions come from the sibling deploy script, which owns
# OC_FORK_PKG and OC_FORK_STATE_DIR; this script never reads them directly.

die() { printf 'check-upstream: %s\n' "$1" >&2; exit 2; }

# A sibling script: installed copies are renamed to oc-fork-<name>.sh, so try
# that name first and fall back to the repository name.
sibling() {
  local dir
  dir=$(dirname "$(readlink -f "$0")")
  if [ -x "$dir/oc-fork-$1.sh" ]; then printf '%s\n' "$dir/oc-fork-$1.sh"
  elif [ -x "$dir/$1.sh" ]; then printf '%s\n' "$dir/$1.sh"
  else return 1; fi
}

JSON_FLAG=0
for arg in "$@"; do
  case "$arg" in
    --json) JSON_FLAG=1 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

REASONS=""
UPSTREAM_TAG=""
UPSTREAM_REASON=""
LAST_DEPLOY=""
LAST_DEPLOY_INFO=""
DEPLOY_PENDING=""
OPEN_MERGE_BRANCHES=()

reason() { REASONS+="$1"$'\n'; }

# 1. Newest upstream release with an odd patch number, the owner's merge rule: a `.0` release and an even patch are skipped.
raw_tags=$(timeout 10 git ls-remote --tags --refs "$OC_FORK_UPSTREAM_URL" 'v[0-9]*') \
  || die "cannot list tags of $OC_FORK_UPSTREAM_URL"
UPSTREAM_TAG=$(printf '%s\n' "$raw_tags" \
  | awk '{print $2}' | sed 's#^refs/tags/##' \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
  | awk -F. '$3 % 2 == 1' \
  | sort -V | tail -n 1) || true

# 2. Version carried by the fork branch: a higher tag means "merge upstream".
timeout 10 git fetch -q --no-tags origin \
  "+refs/heads/$OC_FORK_BRANCH:refs/remotes/origin/$OC_FORK_BRANCH" \
  || die "cannot fetch origin/$OC_FORK_BRANCH (branch missing on origin, or network)"
FORK_VERSION=$(git show "refs/remotes/origin/$OC_FORK_BRANCH:packages/web/package.json" \
  | jq -r '.version') || die "cannot read the version on origin/$OC_FORK_BRANCH"

if [ -n "$UPSTREAM_TAG" ] && [ "$(vercmp "${UPSTREAM_TAG#v}" "$FORK_VERSION")" -gt 0 ]; then
  # Only a greater tag is a reason; --json must not emit the key otherwise.
  UPSTREAM_REASON="$UPSTREAM_TAG"
  reason "UPSTREAM_TAG=$UPSTREAM_TAG"
fi

# 3. Last deploy from the sibling's status file: a failed deploy, or one that
#    claims to still be running but stopped touching its status file hours
#    ago (killed unit, wedged server), must be reported, not re-deployed.
deploy=$(sibling deploy) || die "sibling deploy script not found next to $0"
status_out=$("$deploy" status 2>/dev/null || true)
st_field() { sed -n "s/^$1=//p" <<<"$status_out" | head -n 1; }
deploy_state=$(st_field state)
f_phase=$(st_field phase)
f_version=$(st_field version)
f_at=$(st_field at)
f_message=$(st_field message)
report_deploy=0
if [ "$deploy_state" = failed ]; then
  report_deploy=1
elif [ "$deploy_state" = running ]; then
  at_epoch=$(date -d "$f_at" +%s 2>/dev/null || echo 0)
  # Missing/unparsable at counts as stale: an honest run keeps it fresh.
  if [ "$(( $(date +%s) - at_epoch ))" -ge "$((3 * 3600))" ]; then
    report_deploy=1
  fi
fi
skip_pending=0
if [ "$report_deploy" = 1 ]; then
  LAST_DEPLOY="$deploy_state"
  LAST_DEPLOY_INFO="${f_phase:--} ${f_version:--} ${f_at:--} ${f_message:--}"
  reason "LAST_DEPLOY=$LAST_DEPLOY"
  reason "LAST_DEPLOY_INFO=$LAST_DEPLOY_INFO"
  skip_pending=1
fi

# 4. A build sitting in the pacman repository but newer than the installed
#    package wants a deploy. Skipped when step 3 already reports a problem,
#    because the session must report instead of deploying again.
if [ "$skip_pending" = 0 ]; then
  repo_ver=$("$deploy" repo-version 2>/dev/null || true)
  inst_ver=$("$deploy" installed-version 2>/dev/null || true)
  if [ -n "$repo_ver" ] && [ -n "$inst_ver" ] \
    && [ "$(vercmp "$repo_ver" "$inst_ver")" -gt 0 ]; then
    DEPLOY_PENDING="$repo_ver"
    reason "DEPLOY_PENDING=$DEPLOY_PENDING"
  fi
fi

# 5. Open merge branches: merge/upstream-vX.Y.Z still on origin means a run
#    was interrupted before it merged. Versions already carried by fork are
#    finished merges and ignored.
heads_raw=$(timeout 10 git ls-remote --heads origin 'refs/heads/merge/upstream-*') \
  || die "cannot list merge branches on origin"
while IFS=$'\t' read -r _sha ref; do
  [ -n "${ref:-}" ] || continue
  name=${ref#refs/heads/}
  case "$name" in merge/upstream-v[0-9]*.[0-9]*.[0-9]) ;; *) continue ;; esac
  branch_ver=${name#merge/upstream-v}
  if [ "$(vercmp "$branch_ver" "$FORK_VERSION")" -gt 0 ]; then
    OPEN_MERGE_BRANCHES+=("$name")
  fi
done <<<"$heads_raw"
if [ "${#OPEN_MERGE_BRANCHES[@]}" -gt 0 ]; then
  reason "OPEN_MERGE_BRANCHES=${OPEN_MERGE_BRANCHES[*]}"
fi

if [ -z "$REASONS" ]; then
  exit 1
fi

if [ "$JSON_FLAG" = 1 ]; then
  # printf on an empty array emits one empty line; the filter drops it, so
  # the branch list is always a proper (possibly empty) JSON array.
  branches_json=$(printf '%s\n' "${OPEN_MERGE_BRANCHES[@]}" \
    | jq -Rs 'split("\n") | map(select(length > 0))')
  jq -n \
    --arg up "$UPSTREAM_REASON" \
    --arg ld "$LAST_DEPLOY" \
    --arg ldi "$LAST_DEPLOY_INFO" \
    --arg dp "$DEPLOY_PENDING" \
    --argjson om "$branches_json" '
    {}
    + (if $up != "" then {UPSTREAM_TAG: $up} else {} end)
    + (if $ld != "" then {LAST_DEPLOY: $ld} else {} end)
    + (if $ldi != "" then {LAST_DEPLOY_INFO: $ldi} else {} end)
    + (if $dp != "" then {DEPLOY_PENDING: $dp} else {} end)
    + (if ($om | length) > 0 then {OPEN_MERGE_BRANCHES: $om} else {} end)'
else
  printf '%s' "$REASONS"
fi
exit 0
