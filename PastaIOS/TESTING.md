# Testing PastaIOS

The iOS companion app has an end-to-end XCUITest suite, `PastaIOSUITests`, that
drives the real app on an iPhone simulator. It runs in CI on every push to `main`
and on pull requests that touch `PastaIOS/**`, packaging paths or carry the `ci:full` label
(`ios-e2e` job in `.github/workflows/ci.yml`), to detect launch, navigation, capture, persistence, and search regressions.
Passing these tests supports those paths; it does not prove every production
journey. See [the cross-surface coverage map](../TESTING.md).

The suite needs **no iCloud account** and starts every test from an **empty
database and pasteboard**, so it behaves the same on a fresh CI runner and on your Mac.

## Running locally

```bash
# From the repository root. Any iPhone simulator on the latest runtime works.
xcodebuild test \
  -project PastaIOS/PastaIOS.xcodeproj -scheme PastaIOS \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' \
  -resultBundlePath .build/ios-e2e/PastaIOSUITests.xcresult \
  CODE_SIGNING_ALLOWED=NO
```

Or open `PastaIOS/PastaIOS.xcodeproj` in Xcode, pick an iPhone simulator, and
press Cmd-U. The `PastaIOS` scheme's Test action runs `PastaIOSUITests`.

Useful variants:

```bash
# Compile everything without running (works with no simulator device present)
xcodebuild build-for-testing -project PastaIOS/PastaIOS.xcodeproj -scheme PastaIOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO

# Run a single test
xcodebuild test -project PastaIOS/PastaIOS.xcodeproj -scheme PastaIOS \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' \
  -only-testing:PastaIOSUITests/PastaIOSUITests/testFreshLaunchOnboardingEmptyHistoryAndLifecycle \
  CODE_SIGNING_ALLOWED=NO
```

If `typeText` fails with "Neither element nor any descendant has keyboard
focus", the simulator has a hardware keyboard attached. Run
`defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false`
and relaunch the simulator (CI does this before booting its device).

If `xcrun simctl create` reports "Device was allocated but was stuck in creation
state" (NSPOSIXErrorDomain 22), CoreSimulator on that Mac is broken; use
`build-for-testing` to type-check locally and let CI run the suite.

## Reading results

```bash
xcrun xcresulttool get test-results summary --path .build/ios-e2e/PastaIOSUITests.xcresult
xcrun xcresulttool get test-results tests   --path .build/ios-e2e/PastaIOSUITests.xcresult
open .build/ios-e2e/PastaIOSUITests.xcresult   # full report in Xcode, incl. crash logs and screenshots
```

When a test fails in CI the job uploads an `ios-e2e-diagnostics` artifact with
the `.xcresult`, any `PastaIOS*` crash reports from the runner and the
simulator, and a `log show` capture of the app process. A launch crash shows up
as `testFreshLaunchOnboardingEmptyHistoryAndLifecycle` failing with the app state, plus an `.ips`
crash report whose `exception`/`termination` fields name the trap.

## What is covered

Each test is one journey, so a launch costs coverage rather than a single assertion.

| Test | Checks |
| --- | --- |
| `testFreshLaunchOnboardingEmptyHistoryAndLifecycle` | **The launch-crash guard**: the first launch shows onboarding and Get Started reaches the tab bar. The fresh History is exactly empty, and the Search field is hittable as soon as the tab opens (#74). Completing onboarding does not grant sync consent. The app survives background/foreground, completed onboarding persists across a relaunch, and the replayed walkthrough returns to Settings. |
| `testCaptureDetailAndSearch` | Clipboard text is captured exactly once, opens in detail, and appears in matching searches. Unmatched and cleared queries remove the result. |
| `testPersistedCaptureAndURLDeletionAcrossRelaunch` | Relaunch with a different URL, verify both entries, delete only the URL, and open the persisted text from search. |
| `testSyncDiagnosticsAndResetKeepOfflineHistoryWithoutGrantingConsent` | Diagnostics and Reset Sync work without consent or an iCloud account. They never leak clipboard contents, replace the pasteboard, grant consent or delete local history. |
| `testSyncConsentAndRetryKeepOfflineHistory` | Sync requires consent. A failed retry shows a next action and preserves history and consent through relaunch. |
| `testWithdrawalPersistsWithoutDeletingHistory` | Withdraw previously persisted consent, then relaunch and verify sync stays off and history remains. |
| `testDetectedSecretsStayLocalUntilTheUserOptsIn` | A captured env-var secret is marked local-only in History and detail, Sync Detected Secrets defaults off, and opting in persists across a relaunch without granting iCloud consent. |
| `testReleaseNotesUpgradeAcknowledgesOnlyAfterDismissalAndReplaysFromSettings` | Upgrading from the legacy version-only marker presents the notes. They are acknowledged only on dismissal, not by killing the app. Settings replays them, navigates to earlier versions and dismisses. |
| `testNewBuildSwipeDismissalPersistsAndMissingNotesAreExplicit` | A new build of an acknowledged version presents its notes, and swipe dismissal acknowledges them. A later version without bundled notes says so explicitly. |

## Launch hooks

The tests control the app through launch arguments and environment variables,
implemented in `PastaIOS/PastaIOS/Services/UITestConfiguration.swift` and
applied in `AppState.init()` before the database or UserDefaults are read.
**None of them do anything unless the `-uiTesting` launch argument is present**,
so a stray environment variable on a real device has no effect.

| Hook | Effect |
| --- | --- |
| `-uiTesting` (launch argument) | Enables the hooks below. |
| `PASTA_UI_TEST_RESET=1` | Deletes `pasta.sqlite` (+ `-wal`/`-shm`) and removes the app's UserDefaults domain, and clears the pasteboard when no text fixture is supplied. First launches reset state; persistence checks preserve it on relaunch. |
| `PASTA_UI_TEST_SKIP_ONBOARDING=1` | Marks onboarding complete and the current version as seen, so the app opens on the main tab UI without the onboarding or What's New sheets. |
| `PASTA_UI_TEST_PASTEBOARD=<text>` | Writes `<text>` to `UIPasteboard.general` before the activation-time clipboard capture runs, making the capture path deterministic. |

CloudKit is not touched: `PastaIOSApp` constructs `SyncManager` with
`syncEnabled: false`, and `AppState.initialise` treats an unavailable account as
non-fatal, so the suite never needs iCloud.

## Accessibility identifiers

Tests locate views by identifier rather than text where possible. The stable
ones are: `loading.view`, `history.list`, `history.row`, `history.emptyState`,
`search.list`, `search.row`, `search.emptyPrompt`, `search.noResults`,
`settings.list`, `settings.iCloudStatus`, `settings.entryCount`,
`settings.version`, `settings.replayWalkthrough`, `settings.whatsNew`,
`onboarding.title`, `onboarding.primaryButton`, `onboarding.toolbarDone`,
`whatsNew.list`, `whatsNew.done`. Tab bar buttons are matched by their titles
(`History`, `Search`, `Settings`) and the search field via `app.searchFields`.

## Trusting the CI result

The shared `scripts/ci-ios-e2e.sh` driver requires actual `xcodebuild` and
log-writer success plus the expected completion banner. It independently
reads the `.xcresult` summary and rejects zero tests, skips, failures, malformed
or unreadable results. Automatic test retries are disabled: a first failure
must not silently become a green release. The `summarise` command remains
best-effort diagnostics only.

Portable failure-injection checks exercise the real shell driver without
Xcode or network access; they do not replace a simulator run:

```bash
python3 -B -m unittest discover -s scripts/tests -p 'test_*.py' -v
node --test scripts/tests/*.test.mjs
```

Release-note regression journeys cover upgrading from the legacy version-only
marker, terminating with the sheet still open, acknowledging and relaunching,
a new build of the same marketing version, swipe dismissal, Settings replay,
earlier-version navigation, and an explicit missing-notes state. They use the
bundled 1.5.18/1.5.17 history, without a network service or release-number guess.

Additional hooks, enabled only by `-uiTesting`:

| Hook | Purpose |
|---|---|
| `PASTA_UI_TEST_VERSION` | Override the installed marketing version for release-note journeys. |
| `PASTA_UI_TEST_BUILD` | Override the installed build number. |
| `PASTA_UI_TEST_PREVIOUS_VERSION` | Seed an onboarded legacy install and clear the new acknowledgement marker. Remove this hook before relaunching to test persistence. |

`PastaCoreTests/ReleaseNotesTests` verifies offline resource loading, numeric
history ordering, exact-build selection, missing-version handling, and the
onboarding/acknowledgement policy. `Tests/ReleaseNotesTests/ios-release-notes.test.mjs`
executes the generator against a temporary Git repository and rejects version,
build and source mismatches. Native unit tests and XCUITests run in the existing
required macOS/iOS CI jobs; Node tests alone do not establish native success.

## iPhone Duo and resizable layouts

History and Search use the system split view. A compact window shows one
column at a time. A regular window can show the list and selected entry
together. Settings, onboarding, and Share use system navigation and
presentation. Entry details are read-only. Search text and filters are the
in-progress user input to verify when resizing.

Run the capture, detail, search and persistence journey on a small iPhone and
an iPad. It exercises direct Copy, the selected detail through rotation,
Search with the keyboard, and deletion. Release preflight requires the Duo
simulator. Rotation tests are not a fold transition. Use Xcode Device Hub
with the iOS 27.1 SDK or later for native verification:

- Open History on the outer display, copy a row, and confirm the list stays
  visible. Open that row, unfold, and confirm it stays selected beside History.
  Refold from the detail and return to the list with the system Back control.
- Repeat from Search with the keyboard visible and a partially typed query.
  Check query, filters, focus where the keyboard fits, and the selected result.
- Rotate both displays and try partial folds in both axes. Inspect the
  status area, camera, fold, and vertical toolbar and tab bar. Check that
  Copy, Share, filter chips, and navigation remain reachable.
- Resize the inner display in split multitasking. Present Share and Settings
  sheets, resize while presented, and confirm the destination on dismissal.
  Repeat while a history refresh or image download is active.
- Repeat with accessibility text sizes and VoiceOver. Reading order should
  follow History and its Copy controls, then the selected entry and its
  actions on a wide window. Confirm that copy feedback is announced once.

Compact and regular simulator proxies cover the navigation and layout on
their own devices. Native fold, reserved regions, and vertical controls
require the Duo simulator or hardware.
