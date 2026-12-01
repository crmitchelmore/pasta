# Private iOS Alpha delivery

This guarded entry point is for a single owner-approved TestFlight Internal Only
build of the existing Pasta iOS app. No scheduled or dispatch workflow calls it.
It does not allocate public manifests, publish a GitHub release, change group
membership, configure testers, submit beta or App Store review, or touch the
ordinary Alpha and Stable workers.

## Commissioning

The owner must commission a private release job using the existing distribution
identity, provisioning profile and App Store Connect authorization. Reserve its
marketing version and build number against the shared release ledger before the
job starts. The normal allocator and reconciler must never own that allocation.
If merging a candidate would trigger its ordinary public Alpha, withhold the
merge until the owner has arranged a source-specific exclusion from public
publication. The exact candidate still needs the usual successful **main** CI
run. A branch build, a locally signed archive, or a green run for a different
SHA cannot authorize the upload.

GitHub's hosted [xcode-27 image inventory][runner] at revision
`d032f159259e0f0f61f73fdbee28ef807035c7be` documents image `20261123.0387.2`,
Xcode 27.2 `27B52`, iOS SDK 27.2, and an iPhone Duo on iOS 27.2. Select that
Xcode with a job-scoped `DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer`.
The script checks the archive SDK against the installed device SDK and
verifies a booted iPhone Duo runtime at 27.1 or later. The image inventory
is availability evidence. The [Pasta release preflight][hosted-run] used that
same hosted image. The candidate still needs a successful job with 27.2 selected.

## Inputs and result

Use the repo's normal signed Release archive procedure on a disposable
checkout of the approved candidate, with the reserved version/build and the
Alpha stamp and frozen iOS release notes. Keep the manifest private. It must
contain `train: "alpha"`, `distribution: "internal-testflight-only"`, the full
`source` SHA, and `surfaces.ios.version`, `surfaces.ios.build`, and
`surfaces.ios.notesHash`. The build command must also use the usual profile,
CloudKit Release compile flag and resolved dependencies. Retain a second clean
checkout of the exact same source for native preflight.

The already-authorized job supplies `APPLE_TEAM_ID`, `APP_STORE_CONNECT_KEY_ID`,
`APP_STORE_CONNECT_ISSUER_ID`, `ASC_KEY_PATH`, its read-only GitHub API
credentials, and the UDID of its own booted iPhone Duo in `SIM_UDID`.
Run from the root of a trusted checkout containing the guard:

```sh
scripts/deliver-internal-ios-alpha.sh \
  /private/staging/PastaIOS.xcarchive /private/staging/internal-manifest.json \
  /private/staging/clean-source /private/staging/internal-receipt.json
```

The guard reruns the exact-source release gates and Duo XCUITest preflight.
It verifies the signed archive, distribution profile, Alpha icon and release
notes, production Push and CloudKit identity. It then creates an ephemeral
export configuration with `testFlightInternalTestingOnly=true`, checks for an
existing build number and confirms the existing, manually distributed
`Internal Alpha` group. A pre-existing build stops the command. Any other
internal group with automatic access also stops the command.

After upload, the job waits for Apple's `VALID` and `INTERNAL_ONLY` readback
and records the existing Internal Alpha group's exclusive assignment alongside
the source, version, build and Apple build ID. Keep the receipt and its
`.work` sibling private. A receipt marked `upload_attempted` requires
read-only investigation of the existing Apple build before any retry.
Chris's membership in the existing group and install on the physical device
still require confirmation. On the device, check direct Copy on the outer
display, list and detail on the inner display, and selection, search query and
keyboard focus through fold and unfold. Repeat on both displays with Share
open, landscape rotation, accessibility text sizes and VoiceOver. Inspect the
vertical bars and fold/status areas, then narrow the app in multitasking.

[runner]: https://github.com/actions/runner-images/blob/d032f159259e0f0f61f73fdbee28ef807035c7be/images/macos/xcode-27-arm64-Readme.md
[hosted-run]: https://github.com/crmitchelmore/pasta/actions/runs/46328171179/job/141555105405
