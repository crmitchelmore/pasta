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
assignment in the job summary. Public Alpha and Stable now use the same
Duo simulator and SDK checks, but keep their own export and delivery paths.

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
