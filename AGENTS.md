# Agent Instructions

This project uses **bd** (beads) for issue tracking. Run `bd prime` for full workflow context.

## Quick Reference

```bash
bd ready              # Find available work
bd show <id>          # View issue details
bd update <id> --claim  # Claim work atomically
bd close <id>         # Complete work
bd dolt push          # Push beads data to remote
```

## Non-Interactive Shell Commands

**ALWAYS use non-interactive flags** with file operations to avoid hanging on confirmation prompts.

Shell commands like `cp`, `mv`, and `rm` may be aliased to include `-i` (interactive) mode on some systems, causing the agent to hang indefinitely waiting for y/n input.

**Use these forms instead:**
```bash
# Force overwrite without prompting
cp -f source dest           # NOT: cp source dest
mv -f source dest           # NOT: mv source dest
rm -f file                  # NOT: rm file

# For recursive operations
rm -rf directory            # NOT: rm -r directory
cp -rf source dest          # NOT: cp -r source dest
```

**Other commands that may prompt:**
- `scp` - use `-o BatchMode=yes` for non-interactive
- `ssh` - use `-o BatchMode=yes` to fail instead of prompting
- `apt-get` - use `-y` flag
- `brew` - use `HOMEBREW_NO_AUTO_UPDATE=1` env var

<!-- BEGIN BEADS INTEGRATION v:1 profile:minimal hash:ca08a54f -->
## Beads Issue Tracker

This project uses **bd (beads)** for issue tracking. Run `bd prime` to see full workflow context and commands.

### Quick Reference

```bash
bd ready              # Find available work
bd show <id>          # View issue details
bd update <id> --claim  # Claim work
bd close <id>         # Complete work
```

### Rules

- Use `bd` for ALL task tracking — do NOT use TodoWrite, TaskCreate, or markdown TODO lists
- Run `bd prime` for detailed command reference and session close protocol
- Use `bd remember` for persistent knowledge — do NOT use MEMORY.md files

## Session Completion

**When ending a work session**, you MUST complete ALL steps below. Work is NOT complete until `git push` succeeds.

**MANDATORY WORKFLOW:**

1. **File issues for remaining work** - Create issues for anything that needs follow-up
2. **Run quality gates** (if code changed) - Tests, linters, builds
3. **Update issue status** - Close finished work, update in-progress items
4. **PUSH TO REMOTE** - This is MANDATORY:
   ```bash
   git pull --rebase
   bd dolt push
   git push
   git status  # MUST show "up to date with origin"
   ```
5. **Clean up** - Clear stashes, prune remote branches
6. **Verify** - All changes committed AND pushed
7. **Hand off** - Provide context for next session

**CRITICAL RULES:**
- Work is NOT complete until `git push` succeeds
- NEVER stop before pushing - that leaves work stranded locally
- NEVER say "ready to push when you are" - YOU must push
- If push fails, resolve and retry until it succeeds
<!-- END BEADS INTEGRATION -->

## Build & Test

```bash
swift build                          # Debug build
swift test --parallel                # Run all tests (focused unit/integration suites + PastaE2ETests)
swift test --filter PastaE2ETests    # Headless full-stack macOS e2e suite only (~2s)
swift test --enable-code-coverage    # Serial run that writes .build/debug/codecov/*.profraw
swift run PastaApp                   # Launch the macOS app
```

The suite is deliberately small. Most behaviour is covered by flow-level and table-driven tests: `Tests/PastaE2ETests` for whole journeys, and a focused integration or unit test per target only where something can genuinely break. Examples are FTS5 search performance, migrations and backfills, sync and semantic-search privacy eligibility, detector strictness edges, sync conflicts, and Sparkle/appcast and signing contracts. Don't add tests that restate the implementation, constants, defaults, accessors or framework behaviour. Extend an existing table or flow instead. When pruning or restructuring tests, compare per-module line coverage before and after: merge the profraws with `xcrun llvm-profdata merge` and run `xcrun llvm-cov report` with every `.build/debug/*.xctest` bundle as an `-object`.

`Tests/PastaE2ETests` drives the real service stack (fake pasteboard → `ClipboardMonitor` → detectors → on-disk `DatabaseManager` → `SearchService` → `PasteService` → row/preview rendering), plus legacy-schema migration and keyset history loads. It cannot import the `PastaApp` executable, so the glue `BackgroundService` performs is mirrored in `Tests/PastaE2ETests/E2EFixtures.swift` — keep the two in step. CI's launch smoke test runs the built bundle with `PASTA_CI=1` and waits for the `PASTA_CI_READY` marker `BackgroundService` emits once history has loaded and monitoring runs on durable storage (see `Sources/PastaApp/CIReadiness.swift`), then asserts a clean exit on SIGTERM. If the database or image storage fell back to volatile storage the app emits `PASTA_CI_DEGRADED reason=<why>` instead and `scripts/ci-launch-smoke.sh` fails immediately with that reason; `scripts/tests/test_ci_gates.py` drives the script against stand-in bundles for the ready, degraded and never-ready cases.

SwiftPM and the iOS Xcode workspace commit matching dependency locks. CI and
release commands enforce those pins; update both files together and require
native CI resolution before merging. See `Docs/dependency-reproducibility.md`
for provenance and the update procedure.

## Architecture Overview

- **PastaApp** (`Sources/PastaApp/`) — macOS executable: app delegate, floating panel, hotkeys, settings, Sparkle/Sentry wiring.
- **PastaCore** (`Sources/PastaCore/`) — platform-neutral models, GRDB database (FTS5 search), clipboard monitoring, import/export, commands.
- **PastaUI** (`Sources/PastaUI/`) — SwiftUI/AppKit views for the panel: list, search bar, previews, filters, settings tabs.
- **PastaDetectors** (`Sources/PastaDetectors/`) — content-type detectors (URLs, emails, colours, API keys, code, ...) and their strictness configuration.
- **PastaSync** (`Sources/PastaSync/`) — CloudKit sync shared by macOS and iOS, plus macOS-only approved tailnet pairing and file transfer; see `Sources/PastaSync/README.md`.
- **PastaIOS** (`PastaIOS/`) — Xcode project for the iOS companion app, built on PastaCore + PastaSync.

## Conventions & Patterns

- Conventional commits feed deterministic per-platform release notes. Every successful main merge goes to Alpha; Stable requires an explicit frozen-candidate approval. See `Docs/release-trains.md`.
- Privacy is opt-in only: clipboard content leaves the device only through explicitly enabled iCloud sync, approved Tailnet Sync pairings, or validated semantic search (embeddings never include secrets, Tailnet-received or iCloud-excluded entries unless the endpoint is loopback; see `Docs/semantic-search.md`). Tailnet forwarding, onward iCloud publication and clipboard replacement are separate per-peer controls, off by default. File payloads remain tailnet-only.
- `AGENTS.md` is the single source of agent instructions. `CLAUDE.md` imports it with `@AGENTS.md`, and `.github/copilot-instructions.md` holds code patterns and signing notes that defer to this file for build, test, release and merge rules; edit here rather than copying sections.

## PostHog maintenance

VS Code Copilot and Claude Code have a project-scoped HTTP server named
`posthog`. Connect with OAuth and select the Pasta project. PostHog routes
the account to its US or EU region automatically. For a client that requires
a personal API key, supply a least-privilege read-only key as a Bearer token
from its secret store. Keep credentials out of repository files and logs.
See [PostHog MCP setup](https://posthog.com/docs/model-context-protocol).

After a release, use read-only, non-AI MCP tools for these checks:

- Review the top error groups and newly seen exceptions since the previous
  release. Check affected versions and counts. Search existing issues before
  opening a fix issue with a sanitized summary and a link to the error group.
- Review stale and fully rolled-out feature flags. Check code references and
  active client versions before proposing removal in an issue.
- Compare existing key event counts and saved insight trends with an equal
  pre-release window. Record the time windows, release version, and any
  collection gaps before attributing a change to the release.

Some MCP tools invoke LLMs and may incur PostHog AI spend. Skip any tool
whose billing is unclear. Use existing telemetry and leave AI processing,
billing settings, event collection, and live flags unchanged.

## Apple documentation (Sosumi)

Apple Developer documentation needs JavaScript, so agents can't read
`developer.apple.com` directly. Use [Sosumi](https://sosumi.ai) instead, and
check Apple APIs against it rather than relying on memory. That covers Swift,
SwiftUI, UIKit, AppKit and Foundation, along with API availability, the Human
Interface Guidelines and WWDC sessions.

- **MCP:** `https://sosumi.ai/mcp` (Streamable HTTP). Tools:
  `searchAppleDocumentation`, `fetchAppleDocumentation`,
  `fetchAppleVideoTranscript` and `fetchExternalDocumentation`.
- **HTTP:** swap the host, so `https://developer.apple.com/documentation/swiftui/view`
  becomes `https://sosumi.ai/documentation/swiftui/view`. Use
  `https://sosumi.ai/external/<url>` for other Swift-DocC sites.
- **CLI:** `npx @nshipster/sosumi search "SwiftData"`, or
  `npx @nshipster/sosumi fetch /documentation/swift/array`.
- **Skill:** `https://sosumi.ai/SKILL.md`, installed in `~/.agents/skills/sosumi`
  and `~/.claude/skills/sosumi`.

## Audience and release cadence

Stable has a small circle of regular users. Prefer frequent, focused changes. Run the relevant tests and smoke-check the affected flow, including clipboard history, paste or sync when touched. Use synthetic clipboard contents. Identify the previous working build and verify the existing withdrawal or recovery path for each affected surface.

Internal Alpha is for the owner's hands-on review. Start eligible builds and distribution through the normal green main CI pipeline without waiting for Chris to initiate them. Verify the intended group in the receipt. The regular Alpha also has a public prerelease feed and an external TestFlight path. Chris reviews the Alpha before selecting its source for Stable and approving the frozen candidate. Keep the signing, store, exact-source and post-publication gates below.

## Release gates

The rule is simple: **nothing reaches users unless every e2e suite on every surface is green on the exact commit being published, and what was published is re-verified from the outside.** PRs get a fast gate. The full native suites run on `main` after merge, and the Alpha that a green main produces is the verification step before owner-approved Stable. Never add a `needs:`/`if:` bypass to these jobs; fix the red suite instead.

1. **A PR merges to `main`** only when the fast PR gate in `.github/workflows/ci.yml` is green:
   - `test` (`Build & Test`): `swift build` plus `swift test --parallel`, which runs every Swift suite including `Tests/PastaE2ETests`, and the entitlement and tooling checks.
   - `appcast-contract`: the appcast and Cloudflare contract.
   - `landing-e2e`: Playwright, path-filtered.

   The `landing-changes` job also routes the heavy native suites:
   - the release-built, ad-hoc-signed bundle with the `scripts/ci-launch-smoke.sh` readiness smoke, which runs as steps inside `test`;
   - `ios-e2e`, the XCUITests on a simulator via `scripts/ci-ios-e2e.sh`.

   On a PR these run only when it touches `PastaIOS/**`, `Package.swift`/`Package.resolved`, `Resources/**` or the native CI scripts, or when it carries the `ci:full` label. Add that label for workflow, signing or release-tooling changes. Every push to `main`, and every manual dispatch, always runs everything; that run is the full verification.

   Build & Test may also skip on a PR when the complete diff contains only explicitly allowlisted documentation or MCP client configuration and the full lane is inactive. CI gate validates that skip.

   The always-running `ci-gate` job (`CI gate`) is green only when every suite that ran succeeded. It accepts a skipped Playwright run only when path detection proved the landing page untouched, and a skipped iOS run only on a PR routed to the fast lane.

   GitHub enforces this through a repository **ruleset** on `main`. It requires a pull request plus the checks `CI gate`, `Build & Test` and `Appcast & Cloudflare config contract`, with an admin bypass so release.yml's appcast commit-back can land. The routed jobs are not required directly: a job skipped by its `if:` reports success, so `CI gate` enforces them instead.

   The ruleset is created and updated by `scripts/owner-require-status-checks.sh`, which needs repo admin; `scripts/tests/ci-auto-release-condition.test.mjs` keeps its contexts in step with `ci.yml`. As of 2026-09-08 the active `Release gates` ruleset (22550707) requires PRs and four checks, including the older `iOS E2E (XCUITest)`. That check is still satisfied because a skipped job reports success, so the owner reruns the script to drop it. Never merge a PR with a red or missing gate check by hand.

   **After merge**, a red main CI run never publishes, because Alpha allocates only from a successful main push run.
   - `.github/workflows/main-ci-responder.yml` (`scripts/ci-red-main.mjs`) opens or updates one assigned "CI failing on main" issue. The issue names the failed jobs and the suspect PRs since the last green run. The responder comments once on each suspect PR, and closes the issue when a later main run is green.
   - It never reruns, reverts or pushes. A revert is an ordinary PR through the same gate.
   - While main is red, `scripts/ci-merge-after-release.mjs` refuses other merges. Only the fix lands, with `--fix-forward`.
2. **Alpha/Stable allocation and publication:** `alpha-release.yml` creates immutable Alpha manifests only after successful main CI; `prepare-stable.yml` selects a verified Alpha source and cumulative per-surface notes. Reusable workers stage signed/notarised/launch-tested artefacts and verify exact train identities. Alpha publishes only prereleases and its separate pointer. Only owner-approved `publish-stable.yml` may promote a frozen candidate to GitHub Latest, website, Homebrew and Apple review. Stable preparation and publication gate only on the direct Mac (Sparkle) surface; iOS builds queue behind it and App Store submission happens asynchronously (`release-apple.rb submit-if-ready`, retried by the hourly Apple reconciler once approval is recorded, the direct release is public and the build is `VALID`). Automatic Alpha allocation is enabled in `Config/ReleasePipeline.json`. Use the archive, device and update receipts to establish delivery on each surface. See `Docs/release-trains.md`. Manual legacy tags do not publish.
3. **A TestFlight upload** happens in `.github/workflows/release-ios.yml` only after its `preflight` job has run the XCUITest suite (`scripts/ci-ios-e2e.sh`, identical to ci.yml's `ios-e2e`) on the ref being released. The driver requires xcodebuild exit 0 and a nonempty result bundle with every test passing and none skipped; it does not retry failures into a pass. That script's `build-for-testing` first asserts the app target's Release configuration carries the `PASTA_IOS_CLOUDKIT_PROVISIONED` compile flag (the host approval explicitly passed to `SyncManager`; SwiftPM targets do not inherit app compilation conditions); without it a build would ship with iCloud sync silently disabled. The flag must live in the project's Release build settings — never on the `xcodebuild` command line, where it also hits SwiftPM targets and breaks GRDB. The signed archive must also pass `scripts/ci-verify-cloudkit-entitlements.py`, requiring the exact train CloudKit container in `Production`; exported dry-run IPAs pass the same check. Immediately before uploading (including manual runs/tags), the shared publication gate also requires successful exact-commit main CI across every surface and accepts the immutable tested source; the website deploy independently rejects superseded page source. Dry runs retain native preflight but can export without this upload gate. After the upload, `scripts/ci-asc-wait-for-build.sh` polls App Store Connect (≤45 min; processing has taken over 20) until the build is `VALID`; `INVALID`/`FAILED` and an unverified timeout fail the job; a timeout does not undo the upload, so inspect the existing build or rerun only the polling script.
4. **Post-publish verification** (`verify-release` in release.yml, `scripts/ci-verify-release.sh`) treats the live world as the source of truth: fetches `https://pasta-app.com/appcast.xml`, asserts the top item is the tag, that its enclosure is the just-published DMG returning HTTP 200 with a matching `Content-Length`, downloads it, mounts it, runs `stapler validate`, `spctl --assess --type execute`, `codesign --verify --deep --strict`, checks the bundle's version/build/`SUFeedURL` and signed CloudKit container/Production environment with `scripts/ci-verify-cloudkit-entitlements.py`, verifies the enclosure's `sparkle:edSignature` is a valid Ed25519 signature of the DMG under the shipped app's `SUPublicEDKey` (`scripts/ci-verify-eddsa.sh`; a mismatch makes every installed copy silently refuse the update), and re-runs the readiness smoke on a copy. On failure it converts the GitHub release to a **draft** (Sparkle can no longer download it) and fails with a `::error::` telling you what to roll back.
5. **The appcast in git tracks the live feed.** After deploying the regenerated `appcast.xml`, release.yml commits it back to `main` (`scripts/ci-commit-appcast.sh`, `[skip ci]`, falling back to a `release/appcast-v*` branch + PR if `main` refuses the push), and ci.yml's `appcast-contract` runs with `APPCAST_REQUIRE_LATEST=1`, so a `landing-page/appcast.xml` that lags the newest **published** release fails CI instead of silently rolling Sparkle clients back on the next landing-page deploy. The reference is the newest published (non-draft, non-prerelease) GitHub release, resolved with `gh release list` into `APPCAST_LATEST_PUBLISHED`, never the newest tag: a tag whose release failed before publication is not expected in the feed, and a feed that is *ahead* of the newest published release (release drafted or pulled) fails too. `landing-page/tests/contract/freshness.test.mjs` pins these scenarios.
6. **A landing-page deployment** waits for completed CI and checks out its exact SHA. `scripts/ci-verify-landing-deploy.mjs` independently requires successful macOS (including its `Launch smoke test` step), iOS, appcast, path-detection and Playwright jobs before Cloudflare publication; missing/skipped browser evidence cannot authorize a deployment. An automatic CI run with a verified irrelevant-path skip makes no deployment. Manual deployment requires successful CI/browser evidence on the selected main SHA. Before publishing, main must still match or be an appcast-only descendant (release commit-back); other superseding changes fail closed. This applies to deploy-landing-page.yml. release.yml independently applies the shared surface gate to the exact tagged commit before GitHub publication, including manually created tags; it permits a push-only browser path skip after successful path detection. Required jobs must have finished successfully even when the CI run is still completing auto-release. Both publishers reject superseded landing source before deploying and share a workflow-level concurrency group held through release verification. A failure or cancellation after GitHub publication was attempted queries the release and drafts it if public, including a partially failed asset upload; only a 404 is treated as absent. Homebrew publication is safe to retry when its cask already matches. Publication across GitHub, Pages and Homebrew is not atomic; see TESTING.md.
7. **Production is re-probed every six hours** by `.github/workflows/monitor.yml` (`npm run test:live`): landing page and security headers, the `/download` redirect, the live appcast parsing/signature/DMG reachability, and the feed advertising the newest published release. A red run creates or updates an incident issue assigned to the repository owner, with the failing run and recovery steps; a subsequent healthy probe closes it. This does not depend on the scheduled actor's personal email settings.

Several reviewed PRs may share one tested Alpha. Build a same-repository batch branch from current main, merge the chosen member heads, and list every PR number and full SHA in the batch PR. Run required checks on the combined revision. If a member changes, refresh or exclude it before landing. Preserve issue-closing references. After the batch lands, verify the Alpha receipt against its main SHA and close only members whose included heads still match.

Land each batch (or standalone PR) through `scripts/ci-merge-after-release.mjs <PR>`. The publication window applies once to the combined merge. The gate refuses:
- while main CI, either release lane or landing deployment is queued or running;
- while the newest completed main CI run is red, unless `--fix-forward` is passed for the fix itself. After a merge, wait for active build/publication jobs and live verification before merging again. Apple review can remain pending while Alpha continues. Never use `--admin` or auto-merge to sidestep that wait. Commit type does not establish safe supersession.

The shared scripts live in `scripts/ci-*.sh` and are the single source of truth — edit them, not the workflow steps. They all run locally: `scripts/ci-launch-smoke.sh <Pasta.app>`, `scripts/ci-ios-e2e.sh build-for-testing` (no simulator needed), `scripts/ci-verify-release.sh <version>` (against the live release), `scripts/ci-verify-eddsa.sh <file> <sig> <pubkey>`; `scripts/tests/ci-verify-eddsa.test.sh` round-trips the signature check and runs in the `test` job.
