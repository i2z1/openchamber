# Fork notes

This is the `i2z1` fork of [openchamber/openchamber], a private fork. Upstream is the source of releases to merge from, and nothing goes the other way: no pull request, issue or feature request there, until the owner says a pull request is being prepared. `CONTRIBUTING.md` describes upstream's own process.

It follows upstream releases and carries a small, deliberate delta. Every difference from upstream is listed here; anything unlisted is upstream's.

Sections: [must survive every upstream merge](#must-survive-every-upstream-merge), [upstream merge procedure](#upstream-merge-procedure), [server invariants](#server-invariants), [upstream behavior that shapes this fork](#upstream-behavior-that-shapes-this-fork), [outside this repository](#outside-this-repository).

Builds and tests run in CI: `fork-checks.yml` on every branch and on `main`, then `web-bundle.yml` for the packages. A workstation runs none of them. `changelog/` stays upstream's: a fork change is recorded here.

## Must survive every upstream merge

| Change | Lives in | Pinned by |
|---|---|---|
| Walkthrough prose in Russian, with no Russian interface locale | `packages/ui/src/lib/walkthrough/languages.ts` (`EXTRA_WALKTHROUGH_LANGUAGES`), `packages/web/server/lib/walkthrough/languages.ts` (`EXTRA_LANGUAGE_NAMES`) | `languages.test.ts` in the UI module, `languages.test.js` on the server |
| Walkthrough language default and the remembered choice | `useWalkthroughReview.ts`, `WalkthroughControls.tsx`, `useWalkthroughStore.ts`, `walkthrough/export.ts` | the tests beside them in `packages/ui/src` |
| Walkthrough generation budget, 240 s base | `packages/web/server/lib/walkthrough/index.ts`, `GENERATION_TIMEOUT_BASE_MS` | reading the constant |
| Dictation capture that recovers from a stalled audio graph | `packages/ui/src/lib/audio-input-constraints.ts`, `lib/dictation/use-dictation-audio-source.ts`, `lib/guests/microphone.ts` | `use-dictation-audio-source.test.tsx`, `useDictation*.test.*` |
| Fork version above the newest upstream release | `.github/workflows/web-bundle.yml`, "Set the fork version" | the version in the asset names on the `fork-builds` release |
| Web tarball, pacman package and Android APK from every `main` build | `web-bundle.yml`, `fork-checks.yml`, `arch/PKGBUILD`, branch `pkgrepo` | the green run |

How to carry each one:

- **Russian.** `ru` belongs to the two extras lists and to nothing else: not to `LOCALES`, not to `UI_LOCALE_VALUES` in `settings-helpers.ts`, not to a message catalog. A partial interface locale was the first design, and it failed upstream's locale-parity tests on every merge. A locale upstream adds reaches `INTERFACE_LANGUAGE_NAMES` through upstream's own commits, so interface i18n files take upstream's side in a conflict.
- **Default language.** The remembered choice is read on every render of `useWalkthroughReview`, so a target or project switch in the same visit sees a choice made a moment earlier. The order of the chain and the `localStorage` key are in `packages/ui/src/lib/walkthrough/DOCUMENTATION.md`.
- **Budget.** Keep `240_000`, which small local models need. When upstream makes the budget configurable, move to that setting and drop the edit.
- **Dictation.** Keep the watchdog and the Android constraints until upstream ships its own stall recovery, which shows as `lastAudioAt` in `use-dictation-audio-source.ts` on the new tag.
- **Version.** Upstream's `packages/web/package.json` patch plus one, then `-fork.<date>.<run>`. Below the newest upstream release the in-app updater offers the upstream build, and its package-manager detector does not know pacman, so nothing blocks the Update button.
- **Packages.** The tarball and the APK are assets of the `fork-builds` pre-release; the android job keeps only the newest APK there. The pacman repository is the `pkgrepo` branch, `Server = https://raw.githubusercontent.com/i2z1/openchamber/pkgrepo/x86_64`. The debug signing key is committed at `android/debug.keystore`, deliberately public: it exists so one build installs over the previous one and is not a trust anchor. The APK carries the official app's applicationId and replaces it.

## Upstream merge procedure

1. Fetch the tag and see the conflicts before touching anything:
   ```bash
   git fetch https://github.com/openchamber/openchamber.git refs/tags/vX.Y.Z:refs/tags/vX.Y.Z
   git merge-tree --write-tree --name-only vX.Y.Z main
   ```
   No `upstream` remote is configured.
2. `git checkout -b merge/upstream-vX.Y.Z main && git merge vX.Y.Z`.
3. Resolve by the list above: interface files to upstream's side, the fork delta kept by hand. Done when `git diff --name-only --diff-filter=U` prints nothing and `git grep -n "'ru'" packages/ui/src/lib/i18n` prints nothing.
4. Read the release's `changelog/X.Y.Z.md` against the server invariants below.
5. Push the branch. `fork-checks.yml` runs on it; fix from its logs and push again until it is green.
6. Merge into `main` with a merge commit and push. The package workflows build from `main` only.
7. Install on a server and restart:
   ```bash
   sudo pacman -Syu openchamber-fork && sudo systemctl restart openchamber
   ```
   Done when `curl -s -o /dev/null -w '%{http_code}' http://localhost:3000/health` prints `200` and `journalctl -t oc-watchdog --since -5 min` prints nothing. The restart stops the managed OpenCode and every session on the server, including the one that issues it: run this step under `sudo systemd-run`, or leave it to the person at the server.
8. Rollback: `pacman -U /var/cache/pacman/pkg/openchamber-fork-<previous>` and restart. Copy `~/.config/openchamber` without `speech-models` before step 7; the settings are JSON files there.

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
- Upstream's scheduled workflows (Canary, behavior net, stale) fire on the fork and fail for lack of secrets.

## Outside this repository

- The systemd units `openchamber.service` and `oc-watchdog.service`, and `/usr/local/bin/oc-watchdog.sh`, live on the servers.
- `Openchamber_GigaAM`, a separate repository, patches three files of an installed package to add a GigaAM speech model, through a pacman hook. It is not installed on the servers, and dictation uses a remote STT server. If it returns, its patch needs a re-check after every upgrade.
