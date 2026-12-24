#!/usr/bin/env bash
# Daily gate of the OpenChamber scheduled task for the i2z1 fork of
# openchamber: does a session have work to do today? Reasons are printed as
# KEY=VALUE lines, one per line:
#   UPSTREAM_TAG=vX.Y.Z         a newer odd-patch upstream release than the fork carries
#   OPEN_MERGE_BRANCHES=<names> merge/upstream-vX.Y.Z branches still open on origin
# Contract: exit 0 with reasons on stdout when there is work, exit 1 with no
# stdout when there is none, exit 2 on any error. --json swaps the reason
# lines for one JSON object with only the keys that are reasons (the branch
# list becomes an array).
#
# Installed as a copy at /usr/local/bin/oc-fork-check-upstream.sh; called
# once a day by the scheduler with the repository checkout as cwd. It has no
# companion scripts: oc-fork-ci.sh belongs to the session, not to this probe.

set -euo pipefail

OC_FORK_UPSTREAM_URL="${OC_FORK_UPSTREAM_URL:-https://github.com/openchamber/openchamber.git}"
OC_FORK_BRANCH="${OC_FORK_BRANCH:-fork}"

die() { printf 'check-upstream: %s\n' "$1" >&2; exit 2; }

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

# 3. Open merge branches: merge/upstream-vX.Y.Z still on origin means a run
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
  jq -cn \
    --arg up "$UPSTREAM_REASON" \
    --argjson om "$branches_json" '
    {}
    + (if $up != "" then {UPSTREAM_TAG: $up} else {} end)
    + (if ($om | length) > 0 then {OPEN_MERGE_BRANCHES: $om} else {} end)'
else
  printf '%s' "$REASONS"
fi
exit 0
