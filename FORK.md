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
| Dictation capture that recovers from a stalled audio graph | `packages/ui/src/lib/audio-input-constraints.ts`, `lib/microphone.ts` (`open`), `lib/dictation/use-dictation-audio-source.ts`, `lib/guests/microphone.ts` | `use-dictation-audio-source.test.tsx`, `lib/microphone.test.tsx`, `useDictation.capture.test.tsx` |
| Fork build version: the upstream version plus a fork suffix | `.github/workflows/web-bundle.yml`, "Set the fork version" | the version in the asset names on the `fork-builds` release |
| Web tarball, pacman package and Android APK from every `fork` build | `web-bundle.yml`, `fork-checks.yml`, `arch/PKGBUILD`, branch `pkgrepo` | the green run |
| Scheduled upstream merge | `scripts/fork/check-upstream.sh`, `scripts/fork/ci.sh` | the daily check, whose run fails when a script is missing |
| The fork notes in `AGENTS.md` and `README.md` | `AGENTS.md` (`## Fork`, after the title), `README.md` (the note after the title) | reading both against the tag |

How to carry each one:

- **Russian.** `ru` belongs to the two extras lists and to nothing else: not to `LOCALES`, not to `UI_LOCALE_VALUES` in `settings-helpers.ts`, not to a message catalog. A partial interface locale was the first design, and it failed upstream's locale-parity tests on every merge. A locale upstream adds reaches `INTERFACE_LANGUAGE_NAMES` through upstream's own commits, so interface i18n files take upstream's side in a conflict.
- **Default language.** The remembered choice is read on every render of `useWalkthroughReview`, so a target or project switch in the same visit sees a choice made a moment earlier. The order of the chain and the `localStorage` key are in `packages/ui/src/lib/walkthrough/DOCUMENTATION.md`.
- **Budget.** Keep `240_000`, which small local models need. When upstream makes the budget configurable, move to that setting and drop the edit.
- **Dictation.** Two edits ride on upstream's capture. The watchdog rebuilds the graph when render callbacks stop or a track ends, up to 3 times per recording, and keeps the Android hold (`dictationHold.ts`) across rebuilds, because that hold cannot be taken again on a locked phone. The Android constraints sit in `open` in `lib/microphone.ts`, so every microphone that dictation and extension captures open asks for plain audio on Android; upstream's silence rescue (`rescueSilentMicrophone`, since 2.11.1) then reopens with the same constraints and never brings processing back. Upstream fails a recording with `Microphone interrupted` when a track ends; here the track ends into a rebuild, and the recording fails only when the microphone cannot be reopened. Keep both until upstream ships its own stall recovery, which shows as `lastAudioAt` in `use-dictation-audio-source.ts` on the new tag. Upstream's tests that expect processing on the first Android open, or a failure on a lost track, carry this fork's expectations.
- **Version.** Upstream's `packages/web/package.json` version, then `-fork.<date>.<run>`: pacman orders builds of one upstream version by date and run number. The version sits below the upstream release it names, so the in-app Update page offers the upstream build; installing from there writes over the pacman package outside pacman. Updates go through pacman only.
- **Packages.** The tarball is the archive `check:packed-install --keep-tarball` leaves in `packages/web`. Since 2.12.1 upstream's check packs the web package and the SDK, bundles the runtime dependencies and the SDK into its `node_modules` from `bun.lock`, and installs that archive with bun and npm, `--ignore-scripts`; upstream publishes it, and the pacman package is built from it, so an install fetches nothing from npm except the optional platform binaries. `bun pm pack` alone gives a different archive, the one the check does not verify. The tarball and the APK are assets of the rolling `fork-builds` release, marked as the latest release so Obtainium finds it with its default settings; the android job keeps only the newest APK there. The pacman repository is the `pkgrepo` branch, `Server = https://raw.githubusercontent.com/i2z1/openchamber/pkgrepo/x86_64`. The debug signing key is committed at `android/debug.keystore`, deliberately public: it exists so one build installs over the previous one and is not a trust anchor. The APK carries the official app's applicationId and replaces it.
- **Scripts.** Bash with nothing beyond git, curl, jq and vercmp, because the check runs daily in the scheduler with a 60 second budget and the session runs it as its own user.
- **Fork notes.** Upstream often rewrites `AGENTS.md` wholesale, so a conflict there takes upstream's file and puts the `## Fork` section back after the title. The section points at `CONTRIBUTING.md` and at the Pull Request Handoff section; both have to still exist in the file that comes from upstream.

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
7. Install on a server. The next `yay -Syu` there picks the package up with the rest of the system update, or `yay -S openchamber-fork` for it alone. Restart by hand, and keep the gap short: until it the server runs the old code from memory, and a module it loads for the first time after the files were replaced can fail:
   ```bash
   sudo systemctl restart openchamber
   ```
   Done when `curl -s -o /dev/null -w '%{http_code}' http://localhost:3000/health` prints `200` and `journalctl -t oc-watchdog --since -5 min` prints nothing. The restart stops the managed OpenCode and every session on the server, including the one that issues it: run this step under `sudo systemd-run`, or leave it to the person at the server.
8. Rollback: `pacman -U /var/cache/pacman/pkg/openchamber-fork-<previous>` and restart. Copy `~/.config/openchamber` without `speech-models` before step 7; the settings are JSON files there.

## Scheduled upstream merge

An OpenChamber scheduled task on `chamber` runs daily at 16:00 UTC, in a session on `zai-coding-plan/glm-5.4` that merges, decides and plans, with code written by a `general` subagent on `zai-coding-plan/glm-5.3-flash`. Before each run `/usr/local/bin/oc-fork-check-upstream.sh` decides whether there is anything to do. It exits 1 and no session starts, unless:

- a newer upstream tag with an odd patch number exists (`v2.11.1`, `v2.11.3`), higher than the version in `packages/web/package.json` on `fork`. A `.0` release and an even patch are skipped.
- a `merge/upstream-*` branch for a version above `fork` is still on origin (`OPEN_MERGE_BRANCHES`).

The session follows the merge procedure above and stops instead of guessing: a conflict outside the rules, a red check after three rounds of fixes, a broken server invariant or `main` refusing the fast-forward ends the run with the branch left on origin and nothing built. After pushing to `fork` it waits for the `web-bundle` run and reports the package version that landed in the pacman repository. The task touches no server: the package reaches the servers through the next `yay -Syu` there, and the restart after it is by hand.

## Server invariants

The servers install `openchamber-fork` from `pkgrepo` and run `/usr/bin/openchamber serve --foreground --lan --port 3000 --ui-password <password>` under systemd as a local user. A release that breaks one of these takes the server down, so each merge checks them under `packages/web/server` and `packages/web/bin`:

- The `serve` flags in `server-frame/cli-options.ts`.
- `GET /health` answering `200` without authentication. `oc-watchdog` restarts the service after three failures 15 s apart, and its timeout matches `HEALTH_WAIT_MAX_MS` of 8 s in `opencode/health-wait.ts`.
- The environment the servers set: `OPENCHAMBER_ALLOW_REMOTE_OPENAI_COMPAT_URLS` for speech to text on a remote OpenAI-compatible server, `OPENCHAMBER_LAN_URL`, `OPENCHAMBER_UI_SESSION_TTL_HOURS`, `OPENCHAMBER_UI_TRUSTED_SESSION_TTL_DAYS`, `OPENCODE_DISABLE_MODELS_FETCH`.
- `MESSAGE_SEARCH_SCHEMA_VERSION` in `message-search/store.ts`: a bump rebuilds the index on rollback.
- Native modules arrive as prebuilt binaries and install with `npm install --ignore-scripts` (`arch/PKGBUILD`). A dependency that needs an install script breaks the package; `check:packed-install` in CI catches it first.

## Upstream behavior that shapes this fork

- `settings-helpers.test.js`, "imports from the packed @openchamber/web tarball", fails under bun's isolated `node_modules` layout: vite cannot resolve `zod` from the extracted tarball. `fork-checks.yml` therefore runs selected `packages/web` suites, and `check:packed-install` covers the packed install.
- The dead-code check walks the whole workspace and needs `NODE_OPTIONS=--max-old-space-size=12288` on a 16 GB runner. Since 2.12.1 it is `scripts/dead-code.mjs` with the knip from `bun.lock`, and the gate runs it at the same time as type-check and lint. `fork-checks.yml` reads a red gate's findings from `bun run dead-code`, the same tool, so the annotations match what failed.
- Upstream's scheduled workflows (Canary, behavior net, stale) are disabled here, as a repository setting. Left active, behavior net ran on this fork for 15 to 19 hours a day until it was cancelled, and GitHub then switched Actions off for the whole fork ("Workflows are not currently being run on this fork due to the scale of GitHub Actions usage"); a maintainer turns it back on from the Actions tab. The setting follows the file path, so a merge that adds or renames a `schedule:` workflow leaves the new file active: disable it the same day.
- `release.yml` and `vscode-extension.yml` are disabled here too: both run on a `v*` tag push, and fetched upstream tags sit in local checkouts, where a stray `git push --tags` would fire a full release on this fork.

## Outside this repository

- The systemd units `openchamber.service` and `oc-watchdog.service`, and `/usr/local/bin/oc-watchdog.sh`, live on the servers.
- `/usr/local/bin/oc-fork-check-upstream.sh` and `oc-fork-ci.sh` on the server are copies of `scripts/fork/`; the scheduled session installs them from `fork` at the start of each run.
- `Openchamber_GigaAM`, a separate repository, patches three files of an installed package to add a GigaAM speech model, through a pacman hook. It is not installed on the servers, and dictation uses a remote STT server. If it returns, its patch needs a re-check after every upgrade.
