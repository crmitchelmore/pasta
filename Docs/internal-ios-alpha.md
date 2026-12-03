# Internal iOS Alpha for the iPhone Duo candidate

The owner-authorized candidate adds `Config/InternalIOSAlpha.json`. Once main
CI passes on the exact merged commit, the normal allocator reserves a build
number in an immutable `internal-ios-build-N` tag. It creates no GitHub release
and queues only the iOS signing and TestFlight worker. The public Alpha
reconciler ignores that namespace. Subsequent commits on main inherit the
public release hold while the marker remains. A reviewed update to the marker
selects a replacement private candidate and reserves a fresh build number. Remove the marker through a
separate reviewed change after physical-device approval.

The iOS worker selects Xcode 27.2 on GitHub's hosted `xcode-27` image, runs the
native XCUITest suite on an iPhone Duo runtime at iOS 27.1 or later, and uses the
existing Apple Distribution identity and App Store profile. Before upload it
verifies the signed archive and SDK, reapplies the existing exact-source CI
gate and sets Xcode's `testFlightInternalTestingOnly` option. The worker
requires one existing, manually distributed **Internal Alpha** group and
verifies Apple's `VALID` and `INTERNAL_ONLY` result and exclusive group
assignment in the job summary. Public Alpha and Stable builds keep their
normal toolchain and delivery paths.

The [Pasta preflight host][hosted] reported the same image version that appears
in the [runner inventory][inventory], with Xcode 27.2 and the Duo runtime.
If a run is interrupted, investigate the reserved Apple build first. Rerun the
same failed run after resolving the issue. A matching internal-only build is
reused. An expired, rejected, externally eligible or ambiguous build fails
closed. A held candidate never enters scheduled Public Alpha retries.

The candidate is ready for Chris's physical-device validation once the build
is visible in his existing TestFlight group. Use the
[Duo device checklist](../PastaIOS/TESTING.md#iphone-duo-and-resizable-layouts).

[hosted]: https://github.com/crmitchelmore/pasta/actions/runs/46328171179/job/141555105405
[inventory]: https://github.com/actions/runner-images/blob/d032f159259e0f0f61f73fdbee28ef807035c7be/images/macos/xcode-27-arm64-Readme.md

## Separate iOS App Store candidate

The **Prepare iOS-only Stable** workflow is an owner-only alternative to the
coupled Stable train. For the current Duo release, review **Pasta 1.10.1 (1060)** on
physical hardware, then supply `internal-ios-build-59`, build `1060`, and the Apple
build ID and delivery run/attempt from its private receipt. Confirm the physical
result only after checking fold and unfold, rotation, keyboard and sheets,
accessibility, and real iCloud sync. The workflow reads back the original
delivery, exact app, build, audience and group before allocating.

Preparation freezes the reviewed source and dependencies, App Store version,
release notes and physical review into a draft iOS-only manifest. It allocates a
distinct number from the shared ledger. The iOS worker runs the native Duo suite
again with Xcode 27.2, verifies the signed device archive and Production
entitlements, and uses the App Store-eligible export. Before contacting Apple's
uploader it records a write-once draft asset with the manifest digest, signed
app code directory hash and original Actions attempt. Subsequent preparation
attempts cannot upload under the same intent.

If the upload was interrupted before GitHub recorded the final receipt, wait
for Apple to show the build as valid. Dispatch **Recover iOS-only Stable upload
receipt** with the frozen candidate tag and the exact Apple build UUID. It
checks the original native preflight and signing evidence in that attempt's
GitHub records, that export started, and that Apple reports the same build for
the frozen app/version/build within the original upload window. The workflow
can only record or confirm the receipt on the GitHub draft. If Apple has yet to
show the build, retry receipt recovery once processing finishes.

If the intent was saved and export was skipped, use **Prepare iOS-only Stable**
with the same reviewed Alpha and App Store version and set
`replace_unstarted_candidate` to the original tag. The owner-only reservation
runs under the release and allocation queues. It requires the signed intent
and the original GitHub attempt to prove export was skipped. It also requires
an empty App Store Connect result for the original app, version and build and
an original draft with neither a final receipt nor approval. If export started
or GitHub cannot establish that it was skipped, hold the reservation and
reconcile the original upload.

The reservation creates a draft with a fresh number from the shared ledger and
records the original tag, manifest and intent digests, and Actions attempt.
Keep the original tag, draft, signed intent and Actions evidence for audit.
The reservation workflow skips the
archive and uploader. A later normal preparation with the replacement field
blank selects the fresh candidate and runs the full native and signing gates.

Run **Approve or reconcile iOS-only Stable** with the draft candidate and its exact
manifest SHA-256 after reviewing its evidence and notes. This dispatch records
approval. The next scheduled run requires a successful owner dispatch and a
matching candidate tag and manifest digest in its approval step log. If a
dispatch was interrupted after it persisted the approval pointer, rerun that
original dispatch as the owner. The schedule shares the iOS review queue with
existing Stable entry points. It leaves an occupied or rejected review slot for
a human and verifies Apple’s attached build ID after submission. App Store release stays set to
`AFTER_APPROVAL`. The iOS publication baseline advances only after Apple reports
public availability for that exact build.

The scoped route has no Mac release job, website or Homebrew publisher, or public
Alpha distribution step. The existing coupled Stable path keeps its Mac
publication requirement. The Internal Alpha hold and tester configuration are
independent of this route.
