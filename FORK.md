# Fork notes

This is the `i2z1` fork of [openchamber/openchamber], a private fork. Upstream is the source of releases to merge from, and nothing goes the other way: no pull request, issue or feature request there, until the owner says a pull request is being prepared. `CONTRIBUTING.md` describes upstream's own process.

It follows upstream releases and carries a small, deliberate delta. Every difference from upstream is listed here; anything unlisted is upstream's.

`main` mirrors upstream to the newest release tag merged here and moves by fast-forward only, so it carries no fork change. `fork` is `main` plus the delta: feature branches start from it and merge back into it, and `git diff main...fork` is the delta.

Sections: [must survive every upstream merge](#must-survive-every-upstream-merge), [upstream merge procedure](#upstream-merge-procedure), [scheduled upstream merge](#scheduled-upstream-merge), [server invariants](#server-invariants), [upstream behavior that shapes this fork](#upstream-behavior-that-shapes-this-fork), [outside this repository](#outside-this-repository).

Builds and tests run in CI. `fork-checks.yml` runs on a push to every branch except `main` and `fork`; a push to `fork` runs it once, through `web-bundle.yml`, which builds the packages from `fork`. A workstation runs none of them. `changelog/` stays upstream's: a fork change is recorded here.

## Must survive every upstream merge

| Change | Lives in | Pinned by |
|---|---|---|
| Walkthrough prose in Russian, with no Russian interface locale | `packages/ui/src/lib/walkthrough/languages.ts` (`EXTRA_WALKTHROUGH_LANGUAGES`), `packages/web/server/lib/walkthrough/languages.ts` (`EXTRA_LANGUAGE_NAMES`) | `languages.test.ts` in the UI module, `languages.test.js` on the server |
| Walkthrough language default and the remembered choice | `useWalkthroughReview.ts`, `WalkthroughControls.tsx`, `useWalkthroughStore.ts`, `walkthrough/export.ts` | the tests beside them in `packages/ui/src` |
| Walkthrough generation budget, 240 s base | `packages/web/server/lib/walkthrough/index.ts`, `GENERATION_TIMEOUT_BASE_MS` | reading the constant |
| Dictation capture that recovers from a stalled audio graph | `packages/ui/src/lib/audio-input-constraints.ts`, `lib/dictation/use-dictation-audio-source.ts`, `lib/guests/microphone.ts` | `use-dictation-audio-source.test.tsx`, `useDictation*.test.*` |
| Fork version above the newest upstream release | `.github/workflows/web-bundle.yml`, "Set the fork version" | the version in the asset names on the `fork-builds` release |
| Web tarball, pacman package and Android APK from every `fork` build | `web-bundle.yml`, `fork-checks.yml`, `arch/PKGBUILD`, branch `pkgrepo` | the green run |
| Scheduled upstream merge and deploy | `scripts/fork/check-upstream.sh`, `scripts/fork/ci.sh`, `scripts/fork/deploy.sh` | the daily check and the deploy unit: each fails without its script |

How to carry each one:

- **Russian.** `ru` belongs to the two extras lists and to nothing else: not to `LOCALES`, not to `UI_LOCALE_VALUES` in `settings-helpers.ts`, not to a message catalog. A partial interface locale was the first design, and it failed upstream's locale-parity tests on every merge. A locale upstream adds reaches `INTERFACE_LANGUAGE_NAMES` through upstream's own commits, so interface i18n files take upstream's side in a conflict.
- **Default language.** The remembered choice is read on every render of `useWalkthroughReview`, so a target or project switch in the same visit sees a choice made a moment earlier. The order of the chain and the `localStorage` key are in `packages/ui/src/lib/walkthrough/DOCUMENTATION.md`.
- **Budget.** Keep `240_000`, which small local models need. When upstream makes the budget configurable, move to that setting and drop the edit.
- **Dictation.** Keep the watchdog and the Android constraints until upstream ships its own stall recovery, which shows as `lastAudioAt` in `use-dictation-audio-source.ts` on the new tag.
- **Version.** Upstream's `packages/web/package.json` patch plus one, then `-fork.<date>.<run>`. Below the newest upstream release the in-app updater offers the upstream build, and its package-manager detector does not know pacman, so nothing blocks the Update button.
- **Packages.** The tarball and the APK are assets of the `fork-builds` pre-release; the android job keeps only the newest APK there. The pacman repository is the `pkgrepo` branch, `Server = https://raw.githubusercontent.com/i2z1/openchamber/pkgrepo/x86_64`. The debug signing key is committed at `android/debug.keystore`, deliberately public: it exists so one build installs over the previous one and is not a trust anchor. The APK carries the official app's applicationId and replaces it.
- **Scripts.** Bash with nothing beyond git, curl, jq, tar, pacman and systemd, because `deploy.sh` also runs as root in a detached unit with no repository around. Each finds the others through its own directory, under the repository name or the installed `oc-fork-` name.

## Upstream merge procedure

1. Fetch the tag and see the conflicts before touching anything:
   ```bash
   git fetch https://github.com/openchamber/openchamber.git refs/tags/vX.Y.Z:refs/tags/vX.Y.Z
   git merge-tree --write-tree --name-only vX.Y.Z fork
   ```
   No `upstream` remote is configured, and upstream's tags stay off this fork: `release.yml` runs on a `v*` tag push.
2. `git checkout -b merge/upstream-vX.Y.Z fork && git merge vX.Y.Z`.
3. Resolve by the list above: interface files to upstream's side, the fork delta kept by hand. Done when `git diff --name-only --diff-filter=U` prints nothing and `git grep -n "'ru'" packages/ui/src/lib/i18n` prints nothing.
4. Read the release's `changelog/X.Y.Z.md` against the server invariants below.
5. Move `main` to the tag, then push the branch. `git push origin "$(git rev-parse vX.Y.Z^{commit}):refs/heads/main"` has to be a fast-forward; a refusal means someone pushed to `main`. The order matters: the change gate in CI diffs a branch against its merge base with `origin/main`, so with `main` on the new tag it measures the fork delta alone, and on the previous tag it would judge upstream's own changes. `fork-checks.yml` runs on the branch; read a red run with `/usr/local/bin/oc-fork-ci.sh annotations <run id>` and push again until it is green.
6. Merge into `fork` with a merge commit and push: `git push origin merge/upstream-vX.Y.Z:fork`. The package workflows build from `fork` only. Delete the merge branch afterwards: one for a version above `fork` left on origin reads as a merge that stopped, and the scheduled check resumes it.
7. Install on a server and restart. Unattended, `/usr/local/bin/oc-fork-deploy.sh launch <fork head sha>` does it in a detached unit. By hand:
   ```bash
   sudo pacman -Syu openchamber-fork && sudo systemctl restart openchamber
   ```
   Done when `curl -s -o /dev/null -w '%{http_code}' http://localhost:3000/health` prints `200` and `journalctl -t oc-watchdog --since -5 min` prints nothing. The restart stops the managed OpenCode and every session on the server, including the one that issues it: run this step under `sudo systemd-run`, or leave it to the person at the server.
8. Rollback: `pacman -U /var/cache/pacman/pkg/openchamber-fork-<previous>` and restart; the deploy script also keeps a copy under `/var/lib/oc-fork-deploy/rollback/`. Copy `~/.config/openchamber` without `speech-models` before step 7; the settings are JSON files there.

## Scheduled upstream merge

An OpenChamber scheduled task on `chamber` runs daily at 16:00 UTC, in a session on `zai-coding-plan/glm-5.4` that merges, decides and plans, with code written by a `general` subagent on `zai-coding-plan/glm-5.3-flash`. Before each run `/usr/local/bin/oc-fork-check-upstream.sh` decides whether there is anything to do. It exits 1 and no session starts, unless:

- a newer upstream tag with an odd patch number exists (`v2.11.1`, `v2.11.3`), higher than the version in `packages/web/package.json` on `fork`. A `.0` release and an even patch are skipped.
- the pacman repository holds a build newer than the installed one (`DEPLOY_PENDING`).
- a `merge/upstream-*` branch for a version above `fork` is still on origin (`OPEN_MERGE_BRANCHES`).
- the last deploy failed, or has been running for more than three hours (`LAST_DEPLOY`).

The session follows the merge procedure above and stops instead of guessing: a conflict outside the rules, a red check after three rounds of fixes, a broken server invariant or `main` refusing the fast-forward ends the run with the branch left on origin and nothing deployed. A failed deploy holds new merges back until a person has looked, because the check keeps reporting it.

`scripts/fork/deploy.sh launch <fork head sha>` starts a detached systemd unit, because the restart stops every session on the server, the one that launches it included. The unit waits for the `web-bundle` run of that sha, reads the version from the tarball asset on `fork-builds`, waits for the pacman database to carry it (the CDN caches it for up to 300 s), and saves the installed package file and a copy of `~/.config/openchamber` without `speech-models`. Then it installs the fork package alone: the package file named in the database is downloaded, checked against the database's sha256 and installed with `pacman -U`, so no other package on the server moves and a rollback restores the old package on the same runtime. For the restart it stops `oc-watchdog.service`, which would cut short a start slower than about 45 s, and starts it again on every exit. Health is `/health` answering 200 within 180 s and staying 200 for 90 s. When health fails it reinstalls the saved package and restarts. A unit stopped by hand records `stopped by signal` in the status file, leaves the package as it is at that moment and still resumes the watchdog. Every phase lands in `/var/lib/oc-fork-deploy/status`, where `state` is `running`, `ok` or `failed`. `oc-fork-deploy.sh <sha> --dry-run` makes the same lookups without changing anything.

## Server invariants

The servers install `openchamber-fork` from `pkgrepo` and run `/usr/bin/openchamber serve --foreground --lan --port 3000 --ui-password <password>` under systemd as a local user. A release that breaks one of these takes the server down, so each merge checks them under `packages/web/server` and `packages/web/bin`:

- The `serve` flags in `server-frame/cli-options.ts`.
- `GET /health` answering `200` without authentication. `oc-watchdog` restarts the service after three failures 15 s apart, and its timeout matches `HEALTH_WAIT_MAX_MS` of 8 s in `opencode/health-wait.ts`.
- The environment the servers set: `OPENCHAMBER_ALLOW_REMOTE_OPENAI_COMPAT_URLS` for speech to text on a remote OpenAI-compatible server, `OPENCHAMBER_LAN_URL`, `OPENCHAMBER_UI_SESSION_TTL_HOURS`, `OPENCHAMBER_UI_TRUSTED_SESSION_TTL_DAYS`, `OPENCODE_DISABLE_MODELS_FETCH`.
- `MESSAGE_SEARCH_SCHEMA_VERSION` in `message-search/store.ts`: a bump rebuilds the index on rollback.
- Native modules arrive as prebuilt binaries and install with `npm install --ignore-scripts` (`arch/PKGBUILD`). A dependency that needs an install script breaks the package; `check:packed-install` in CI catches it first.

## Upstream behavior that shapes this fork

- `settings-helpers.test.js`, "imports from the packed @openchamber/web tarball", fails under bun's isolated `node_modules` layout: vite cannot resolve `zod` from the extracted tarball. `fork-checks.yml` therefore runs selected `packages/web` suites, and `check:packed-install` covers the packed install.
- The dead-code check walks the whole workspace and needs `NODE_OPTIONS=--max-old-space-size=12288` on a 16 GB runner.
- Upstream's scheduled workflows (Canary, behavior net, stale) are disabled here, as a repository setting. Left active, behavior net ran on this fork for 15 to 19 hours a day until it was cancelled, and GitHub then switched Actions off for the whole fork ("Workflows are not currently being run on this fork due to the scale of GitHub Actions usage"); a maintainer turns it back on from the Actions tab. The setting follows the file path, so a merge that adds or renames a `schedule:` workflow leaves the new file active: disable it the same day.

## Outside this repository

- The systemd units `openchamber.service` and `oc-watchdog.service`, and `/usr/local/bin/oc-watchdog.sh`, live on the servers.
- `/usr/local/bin/oc-fork-check-upstream.sh`, `oc-fork-ci.sh` and `oc-fork-deploy.sh` on the servers are copies of `scripts/fork/`; the scheduled session installs them from `fork` at the start of each run. Their status file and backups live in `/var/lib/oc-fork-deploy/`.
- `Openchamber_GigaAM`, a separate repository, patches three files of an installed package to add a GigaAM speech model, through a pacman hook. It is not installed on the servers, and dictation uses a remote STT server. If it returns, its patch needs a re-check after every upgrade.
