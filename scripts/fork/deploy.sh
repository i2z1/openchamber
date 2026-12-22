#!/usr/bin/env bash
# Deploy the newest openchamber-fork pacman package: wait for CI, take the matching web
# tarball from the fork-builds pre-release, wait for the pacman repo, back up package and
# config, install only the fork package by file, restart with the watchdog paused, verify
# health, roll back when unhealthy, and record an operator stop as failed instead of rolling
# back. The status file $OC_FORK_STATE_DIR/status (key=value lines, 0644) is the contract
# with oc-fork-check-upstream.sh and the session. Installed as a copy at
# /usr/local/bin/oc-fork-deploy.sh; `launch` is called by the session, `run` only by systemd
# as root (the restart kills every session on the server including its caller). Subcommands:
# launch <sha> | run <sha> | <sha> --dry-run | status | installed-version | repo-version.
# Siblings resolve from this file's directory (installed oc-fork-<name>.sh name first).

set -euo pipefail
set -E # the ERR trap must also fire inside functions: run's failure paths rely on it

OC_FORK_API="${OC_FORK_API:-https://api.github.com}" OC_FORK_REPO="${OC_FORK_REPO:-i2z1/openchamber}"
OC_FORK_BRANCH="${OC_FORK_BRANCH:-fork}" OC_FORK_PKG="${OC_FORK_PKG:-openchamber-fork}"
OC_FORK_STATE_DIR="${OC_FORK_STATE_DIR:-/var/lib/oc-fork-deploy}" OC_FORK_HEALTH_URL="${OC_FORK_HEALTH_URL:-http://127.0.0.1:3000/health}"
OC_FORK_GIT_CREDENTIALS="${OC_FORK_GIT_CREDENTIALS:-/home/developer/.git-credentials}"
OC_FORK_WATCHDOG_SERVICE="${OC_FORK_WATCHDOG_SERVICE:-oc-watchdog.service}" SERVICE_NAME="openchamber.service"
INSTALL_PATH="/usr/local/bin/oc-fork-deploy.sh" BUNDLE_WORKFLOW=".github/workflows/web-bundle.yml"

TOKEN="" API_CODE=0 API_BODY="" TAR_READER_RC=0 TAR_WRITER_RC=0
# Status fields; write_status keeps them and the file in sync.
STATE=running PHASE=start RESTARTED=0 ROLLED_BACK=0
VERSION="" PREVIOUS="" SHA="" MESSAGE="" PREV_PKGFILE=""

warn() { printf 'deploy: %s\n' "$1" >&2; }
die() { printf 'deploy: %s\n' "$2" >&2; exit "$1"; }
usage() { die 2 "usage: deploy.sh launch <sha> | run <sha> | <sha> --dry-run | status | installed-version | repo-version"; }
sibling() { # installed copies carry the oc-fork- prefix; fall back to the repo name
  local dir; dir=$(dirname "$(readlink -f "$0")")
  for name in "oc-fork-$1.sh" "$1.sh"; do [ -x "$dir/$name" ] && { printf '%s\n' "$dir/$name"; return 0; }; done
}
sha_ok() { [[ "${1:-}" =~ ^[0-9a-fA-F]{7,40}$ ]]; }
urlenc() { jq -rn --arg s "$1" '$s | @uri'; }

gh_token() {
  if [ -n "${GITHUB_TOKEN:-}" ]; then printf '%s' "$GITHUB_TOKEN"; return 0; fi
  [ -f "$OC_FORK_GIT_CREDENTIALS" ] || return 0
  # Store file via the helper's own argument (a literal `--file` on `git credential` is an unknown option); prompting pinned off, 10 s cap.
  printf 'protocol=https\nhost=github.com\n' \
    | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true \
      timeout 10 git -c "credential.helper=store --file=$OC_FORK_GIT_CREDENTIALS" credential fill 2>/dev/null \
    | sed -n 's/^password=//p'
}

# GET an API path and demand 2xx. The token reaches curl through its config on stdin: never
# on a command line (ps) or on disk. A non-2xx answer dies with the API's message.
api_get() { # PATH [QUERY]
  local path="$1" query="${2:-}" tmpb tmph code
  if [ -z "$TOKEN" ]; then TOKEN=$(gh_token || true); fi
  tmpb=$(mktemp); tmph=$(mktemp)
  if ! code=$(
    {
      printf 'header = "Accept: application/vnd.github+json"\n'
      if [ -n "$TOKEN" ]; then printf 'header = "Authorization: Bearer %s"\n' "$TOKEN"; fi
    } | curl -sS -m 30 -D "$tmph" -o "$tmpb" --config - -w '%{http_code}' "$OC_FORK_API$path${query:+?$query}"
  ); then
    rm -f "$tmpb" "$tmph"; die 2 "request to $path failed (curl or network error)"
  fi
  API_CODE=$code; API_BODY=$(cat "$tmpb"); rm -f "$tmpb" "$tmph"
  [[ "$API_CODE" == 2* ]] || die 2 "GitHub API $API_CODE on $path: $(jq -r '.message // "no message in the answer"' <<<"$API_BODY" 2>/dev/null || echo unknown)"
}

installed_version() { # echoes pkgver (no pkgrel); rc 1 when not installed
  local full
  full=$(pacman -Qi "$OC_FORK_PKG" 2>/dev/null | sed -n 's/^Version *: //p' | head -n 1)
  [ -n "$full" ] || return 1
  # pkgver has no dash itself (dashes became underscores): the one dash separates pkgrel.
  printf '%s\n' "${full%-*}"
}

# Download the pacman repo db once and print the three desc fields the upgrade needs, one per
# line in this order: VERSION (with pkgrel), FILENAME, SHA256SUM. One copy on purpose: the CDN
# may serve a different release to a later read.
repo_db_meta() {
  local tmp member desc ver fname sha; tmp=$(mktemp -d)
  curl -fsSL -m 15 "https://raw.githubusercontent.com/$OC_FORK_REPO/pkgrepo/x86_64/$OC_FORK_PKG.db" \
    -o "$tmp/db" || { rm -rf "$tmp"; return 1; }
  member=$(tar -tzf "$tmp/db" 2>/dev/null | sed -n 's#^[^/]*/desc$#&#p' | head -n 1)
  if [ -z "$member" ]; then rm -rf "$tmp"; return 1; fi
  desc=$(tar -xOzf "$tmp/db" "$member") || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  ver=$(sed -n '/^%VERSION%$/{n;p;q}' <<<"$desc"); fname=$(sed -n '/^%FILENAME%$/{n;p;q}' <<<"$desc")
  sha=$(sed -n '/^%SHA256SUM%$/{n;p;q}' <<<"$desc")
  [ -n "$ver" ] && [ -n "$fname" ] && [ -n "$sha" ] || return 1
  printf '%s\n%s\n%s\n' "$ver" "$fname" "$sha"
}

repo_db_version() { # echoes the pkgver (no pkgrel) in the pacman repo db; rc 1 when absent
  local ver
  ver=$(repo_db_meta) || return 1
  ver=${ver%%$'\n'*}
  # repo-add writes `pkgver-pkgrel` into %VERSION%; pkgver itself has no dash, so the one dash is pkgrel.
  printf '%s\n' "${ver%-*}"
}

# write_status <state> <phase> <restarted> <rolled_back> <version> <previous> <message>; atomic rewrite, 0644.
write_status() {
  STATE=$1 PHASE=$2 RESTARTED=$3 ROLLED_BACK=$4 VERSION=$5 PREVIOUS=$6 MESSAGE=${7//[$'\t\r\n']/ }
  local tmp="$OC_FORK_STATE_DIR/.status.$$"
  mkdir -p "$OC_FORK_STATE_DIR"; chmod 0755 "$OC_FORK_STATE_DIR" 2>/dev/null || true
  printf 'state=%s\nphase=%s\nrestarted=%s\nrolled_back=%s\nversion=%s\nprevious=%s\nsha=%s\nat=%s\nmessage=%s\n' \
    "$STATE" "$PHASE" "$RESTARTED" "$ROLLED_BACK" "$VERSION" "$PREVIOUS" "$SHA" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MESSAGE" >"$tmp"
  mv "$tmp" "$OC_FORK_STATE_DIR/status"; chmod 0644 "$OC_FORK_STATE_DIR/status"
}
set_phase() { write_status running "$1" "$RESTARTED" "$ROLLED_BACK" "$VERSION" "$PREVIOUS" "${2:-}"; }
fail() { write_status failed "$1" 0 0 "$VERSION" "$PREVIOUS" "$2"; exit 1; } # pre-restart stop

find_asset() { # sha7 -> asset name on the fork-builds pre-release, or empty
  local sha7="$1"
  api_get "/repos/$OC_FORK_REPO/releases/tags/fork-builds"
  jq -r --arg re "^openchamber-web-.*-${sha7}\\.tgz$" '.assets[]?.name | select(test($re))' <<<"$API_BODY" | sed -n '1p'
}
version_from_asset() { # <asset name> <sha7> -> <VERSION>
  local v="${1#openchamber-web-}"; printf '%s\n' "${v%-"$2.tgz"}"
}

# A hanging /health must fail fast (it answers in 8 s, the watchdog probes with 9 s), not block the probe loop.
health_ok() { [ "$(curl -sS -m 9 -o /dev/null -w '%{http_code}' "$OC_FORK_HEALTH_URL" 2>/dev/null || true)" = 200 ]; }

# The deploy owns its restarts: the watchdog would kill a start slower than ~45 s, and the stability window would read that as a failed upgrade.
pause_watchdog() {
  if ! systemctl cat "$OC_FORK_WATCHDOG_SERVICE" >/dev/null 2>&1; then warn "$OC_FORK_WATCHDOG_SERVICE not found; continuing without pausing the watchdog"; return 0; fi
  # Armed before the stop: a stop that fails after taking effect, or a TERM landing in between, must still resume the watchdog.
  trap 'systemctl start "$OC_FORK_WATCHDOG_SERVICE" >/dev/null 2>&1 || warn "could not resume $OC_FORK_WATCHDOG_SERVICE; start it by hand"' EXIT
  if systemctl stop "$OC_FORK_WATCHDOG_SERVICE"; then
    # systemd stops the unit with SIGTERM and bash runs no EXIT trap on an untrapped signal: signals route to on_stop, which records the stop and exits.
    trap on_stop TERM; trap on_stop HUP
    warn "$OC_FORK_WATCHDOG_SERVICE paused; it resumes when this deploy exits"
  else
    warn "cannot stop $OC_FORK_WATCHDOG_SERVICE; continuing without pausing"
  fi
}

# Up to 180 s until /health answers 200, then a 90 s window with a probe every 15 s. The
# watchdog is paused, so slow starts are not cut short and no journal lines are expected.
wait_healthy_and_stable() {
  local deadline=$((SECONDS + 180)) quiet_start; until health_ok; do
    [ "$SECONDS" -lt "$deadline" ] || { warn "health did not answer 200 within 180s"; return 1; }
    sleep 5
  done
  quiet_start=$SECONDS; while [ "$((SECONDS - quiet_start))" -lt 90 ]; do
    sleep 15
    health_ok || { warn "health probe failed during the stability window"; return 1; }
  done
}

# An operator stopping the unit is a decision, not a failure: record the stop and exit at once — no rollback, and the EXIT trap still resumes the watchdog.
on_stop() {
  write_status failed "${PHASE:-start}" "${RESTARTED:-0}" 0 "$VERSION" "$PREVIOUS" "stopped by signal at phase ${PHASE:-start}"
  exit 143
}

# Backstop for anything the flow did not expect: after a restart it rolls back (do_rollback exits),
# before one it marks the phase failed — no path may leave state=running behind.
on_err() {
  local code=$?
  # 143/129 means the signal arrived (the unit was stopped on purpose), not a failed command: record the stop instead of a rollback we cannot finish.
  if [ "$code" = 143 ] || [ "$code" = 129 ]; then on_stop; fi
  trap - ERR
  set +e
  # A failure inside a command substitution surfaces here in its subshell first; exit it and let the outer shell's own trap handle it.
  [ "${BASH_SUBSHELL:-0}" -gt 0 ] && exit "$code"
  local reason="command failed (exit $code): ${BASH_COMMAND:-unknown}"
  if [ "${RESTARTED:-0}" = 1 ]; then do_rollback "$reason"; fi
  write_status failed "${PHASE:-start}" 0 0 "$VERSION" "$PREVIOUS" "$reason"
  exit 1
}

backup_config() {
  local user home cfg ts
  user=$(systemctl show "$SERVICE_NAME" -p User --value)
  home=$(getent passwd "$user" | cut -d: -f6)
  cfg="$home/.config/openchamber"
  if [ ! -d "$cfg" ]; then warn "$cfg missing; skipping config backup"; return 0; fi
  ts=$(date -u +%Y%m%d-%H%M%S)
  mkdir -p "$OC_FORK_STATE_DIR/backups/$ts"; chmod 700 "$OC_FORK_STATE_DIR/backups/$ts"
  # speech-models holds huge model weights; the settings JSON is what a rollback needs. GNU tar
  # exits 1 on files that change while read (live sqlite WAL, logs): accept reader 0/1, writer 0.
  set +e; trap - ERR
  tar -C "$home/.config" --exclude='openchamber/speech-models' -cpf - openchamber | tar -C "$OC_FORK_STATE_DIR/backups/$ts" -xpf -
  TAR_READER_RC=${PIPESTATUS[0]} TAR_WRITER_RC=${PIPESTATUS[1]}
  set -e; trap on_err ERR
  if { [ "$TAR_READER_RC" != 0 ] && [ "$TAR_READER_RC" != 1 ]; } || [ "$TAR_WRITER_RC" != 0 ]; then
    warn "config backup failed (tar reader exit $TAR_READER_RC, writer exit $TAR_WRITER_RC)"
    rm -rf -- "$OC_FORK_STATE_DIR/backups/$ts"; return 1
  fi
  ls -1t "$OC_FORK_STATE_DIR/backups" | tail -n +4 | while IFS= read -r d; do rm -rf -- "$OC_FORK_STATE_DIR/backups/$d"; done
}

cmd_launch() {
  local sha="$1"
  sha_ok "$sha" || die 2 "not a commit sha: $sha"
  # Detached transient unit running the installed copy (the restart kills the calling session); short stop timeout, on_stop exits at once.
  local unit="oc-fork-deploy-$(date +%Y%m%d-%H%M%S)"
  exec sudo systemd-run --unit="$unit" --description="OpenChamber fork deploy" \
    --property=TimeoutStopSec=20 "$INSTALL_PATH" run "$sha"
}

run_deploy() {
  local sha="$1"
  sha_ok "$sha" || die 2 "not a commit sha: $sha"
  trap on_err ERR; SHA="$sha"; mkdir -p "$OC_FORK_STATE_DIR"
  local old_full inst_now ci ci_rc=0 sha7 asset="" version expected_pkgver repo_ver="" db_meta="" db_ver pkg_name pkg_sig pkg_file
  old_full=$(pacman -Qi "$OC_FORK_PKG" 2>/dev/null | sed -n 's/^Version *: //p' | head -n 1 || true)
  PREVIOUS="${old_full%-*}"; write_status running start 0 0 "" "$PREVIOUS" "deploy of $sha queued"

  # phase ci: the packages build only from a green web-bundle run.
  set_phase ci "waiting for CI on $sha"
  ci=$(sibling ci) || fail ci "sibling ci script not found"
  "$ci" wait "$OC_FORK_BRANCH" --sha "$sha" --workflow "$BUNDLE_WORKFLOW" || ci_rc=$?
  [ "$ci_rc" = 0 ] || fail ci "CI did not succeed for $sha (wait exit $ci_rc)"

  # phase assets: tarball named for this sha; retry 10 min for the upload.
  sha7="${sha:0:7}"; set_phase assets "looking for openchamber-web-*-${sha7}.tgz"
  local asset_deadline=$((SECONDS + 600)); asset=$(find_asset "$sha7")
  until [ -n "$asset" ] || [ "$SECONDS" -ge "$asset_deadline" ]; do
    sleep 20; asset=$(find_asset "$sha7")
  done
  [ -n "$asset" ] || fail assets "asset openchamber-web-*-${sha7}.tgz absent after 10 min"
  version=$(version_from_asset "$asset" "$sha7"); expected_pkgver="${version//-/_}"; VERSION="$expected_pkgver"
  set_phase assets "asset $asset ready (version $version)"

  # phase pkgrepo: the pacman db catching up with the CDN (caches 300 s).
  local repo_deadline=$((SECONDS + 1800)); repo_ver=$(repo_db_version || true)
  until [ "$repo_ver" = "$expected_pkgver" ] || [ "$SECONDS" -ge "$repo_deadline" ]; do
    sleep 30; repo_ver=$(repo_db_version || true)
  done
  [ "$repo_ver" = "$expected_pkgver" ] || fail pkgrepo "pacman db did not reach $expected_pkgver within 30 min"
  set_phase pkgrepo "pacman repository has $expected_pkgver"
  inst_now=$(installed_version || true)
  if [ "$inst_now" = "$expected_pkgver" ]; then
    write_status ok done 0 0 "$expected_pkgver" "$inst_now" "already installed"; exit 0
  fi

  # phase backup: previous package file + service config, 3 newest kept.
  set_phase backup "backing up the current package and config"
  local cached="/var/cache/pacman/pkg/$OC_FORK_PKG-${old_full}-x86_64.pkg.tar.zst"
  if [ -n "$old_full" ] && [ -f "$cached" ]; then
    mkdir -p "$OC_FORK_STATE_DIR/rollback"
    cp -p "$cached" "$OC_FORK_STATE_DIR/rollback/"
    PREV_PKGFILE="$OC_FORK_STATE_DIR/rollback/$(basename "$cached")"
    ls -1t "$OC_FORK_STATE_DIR/rollback" | tail -n +4 | while IFS= read -r f; do rm -rf -- "$OC_FORK_STATE_DIR/rollback/$f"; done
  else
    warn "no installed package file in the pacman cache; the package cannot be rolled back"
  fi
  backup_config

  # phase upgrade: install only the fork package, by file from the repository — an unattended
  # -Syu would drag the whole system along, which no rollback undoes.
  set_phase upgrade "installing $expected_pkgver from the pacman repository"
  # One db copy for all three fields; the CDN could answer later reads with a different
  # release than the one the pkgrepo phase waited for.
  db_meta=$(repo_db_meta) || fail upgrade "cannot read the pacman db"
  db_ver=$(sed -n '1p' <<<"$db_meta"); pkg_name=$(sed -n '2p' <<<"$db_meta"); pkg_sig=$(sed -n '3p' <<<"$db_meta")
  [ "${db_ver%-*}" = "$expected_pkgver" ] || fail upgrade "pacman db changed under the deploy: ${db_ver%-*}"
  mkdir -p "$OC_FORK_STATE_DIR/packages"; pkg_file="$OC_FORK_STATE_DIR/packages/$pkg_name"
  curl -fsSL -m 300 "https://raw.githubusercontent.com/$OC_FORK_REPO/pkgrepo/x86_64/$pkg_name" -o "$pkg_file" \
    || fail upgrade "cannot download $pkg_name from the pacman repository"
  printf '%s  %s\n' "$pkg_sig" "$pkg_file" | sha256sum -c --status || fail upgrade "sha256 mismatch for $pkg_name"
  ls -1t "$OC_FORK_STATE_DIR/packages" | tail -n +3 | while IFS= read -r f; do rm -rf -- "$OC_FORK_STATE_DIR/packages/$f"; done
  pacman -U --noconfirm "$pkg_file"
  inst_now=$(installed_version) || fail upgrade "package missing after upgrade"
  [ "$inst_now" = "$expected_pkgver" ] || fail upgrade "installed $inst_now, expected $expected_pkgver"

  # phase health: the watchdog pauses first (slow starts are not cut short), then a stability window.
  RESTARTED=1
  set_phase health "restarting $SERVICE_NAME"
  pause_watchdog
  systemctl restart "$SERVICE_NAME" # failure -> ERR trap -> rollback
  wait_healthy_and_stable || do_rollback "health check failed after upgrade to $expected_pkgver"
  write_status ok done 1 0 "$expected_pkgver" "$PREVIOUS" "deployed $expected_pkgver"
  exit 0
}

cmd_dry_run() {
  local sha="$1" sha7 asset="" version="" repo_ver inst_ver st conc verdict run_json
  sha_ok "$sha" || die 2 "not a commit sha: $sha"; sha7="${sha:0:7}"
  api_get "/repos/$OC_FORK_REPO/actions/runs" \
    "branch=$(urlenc "$OC_FORK_BRANCH")&per_page=50" # one runs query, no waiting
  run_json=$(jq -c --arg sha "$sha" --arg wf "$BUNDLE_WORKFLOW" \
    '([.workflow_runs[]? | select(.head_sha | ascii_downcase | startswith($sha)) | select(.path == $wf)][0] // {status: "none", conclusion: "none"}) | {status, conclusion}' <<<"$API_BODY")
  st=$(jq -r '.status' <<<"$run_json"); conc=$(jq -r '.conclusion' <<<"$run_json"); printf 'CI_RUN=%s %s\n' "$st" "$conc"
  asset=$(find_asset "$sha7")
  if [ -n "$asset" ]; then
    version=$(version_from_asset "$asset" "$sha7"); printf 'VERSION=%s\n' "$version"
  fi
  repo_ver=$(repo_db_version || true); inst_ver=$(installed_version || true)
  printf 'REPO_VERSION=%s\nINSTALLED_VERSION=%s\n' "${repo_ver:-(unavailable)}" "${inst_ver:-(not installed)}"
  if [ -n "$version" ]; then
    if [ "$inst_ver" = "${version//-/_}" ]; then verdict=ALREADY_INSTALLED; else verdict=WOULD_UPGRADE; fi
  elif [ "$st" = "completed" ] && [ "$conc" != "success" ] && [ "$conc" != "none" ]; then verdict=FAILED
  else verdict=WAITING_FOR_CI
  fi
  printf 'VERDICT=%s\n' "$verdict"
}

cmd_status() { cat "$OC_FORK_STATE_DIR/status" 2>/dev/null || printf 'state=none\n'; }

main() {
  local cmd="${1:-}"
  case "$cmd" in
    launch) [ $# -ge 2 ] || usage; cmd_launch "$2" ;;
    run) [ $# -ge 2 ] || usage; run_deploy "$2" ;;
    status) cmd_status ;;
    installed-version) installed_version || die 1 "$OC_FORK_PKG is not installed" ;;
    repo-version) repo_db_version || die 1 "the pacman repository db is unavailable" ;;
    *)
      local dry=0 arg sha=""
      for arg in "$@"; do case "$arg" in --dry-run) dry=1 ;; *) sha="$arg" ;; esac; done
      if [ "$dry" = 1 ] && [ -n "$sha" ]; then cmd_dry_run "$sha"; else usage; fi
      ;;
  esac
}
main "$@"
