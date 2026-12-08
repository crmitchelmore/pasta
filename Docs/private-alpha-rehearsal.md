# Rehearse the Pasta Alpha feed migration privately

Use this local, interactive workflow with the ordinary signed Alpha app. It serves a verified disk image on the guest's loopback interface. It takes no signing credentials and has no release, CI, artifact upload or store step. Keep all candidate files outside the repository. The public Alpha and Stable pointers stay under their existing release gates.

## Prepare the guest and candidate

* Use a fresh, disposable Apple silicon macOS VM with its own logged-in non-admin user. Disable shared clipboard, Handoff, folder sharing and iCloud sign-in. Allow only approved input transfer into the guest. Take a clean snapshot. An ordinary Mac login, including the owner's daily-use login, is unsuitable.
* Have the approved signer deliver the higher-build, notarized **Alpha** universal DMG, its generated appcast and a receipt binding the DMG SHA-256 to the reviewed green main commit through a private transfer. Keep the existing Developer ID, Sparkle key and Alpha bundle identity. Compare the delivered digest with the independent signing receipt before testing. The current public Mac Alpha job exposes release assets, so it cannot supply this private build. If the private signer, receipt or guest is unavailable, leave the installed-client test open.
* In the guest use a reviewed checkout, Python 3, the macOS signing tools and OpenSSL 3 as required by `scripts/ci-verify-eddsa.sh`. Download the [published Alpha 54 disk image](https://github.com/crmitchelmore/pasta/releases/download/alpha-build-54/Pasta-Alpha-1.9.0.dmg). Its SHA-256 is `1a28bdc811a54e2bce50948009447479057cae4202a8bee989b56df80c4bcb63`.
* Compare that digest before opening the image. Install the original app into the empty `~/Applications/Pasta Alpha.app`. Cancel if this would replace an existing app. Eject the image. Use the installation at that path for every launch. If macOS refuses the app or offers to change its installation path, stop and resolve the guest setup first.
* Configure a guest-scoped network observation point that can attribute an attempted hostname to Pasta Alpha or its Sparkle updater. Collect only the relevant hostnames, time, request outcome and build numbers. Keep the guest's normal certificate checks enabled.

## Check the original app, then install through Sparkle

1. Open Alpha 54, copy a unique synthetic marker inside the guest, and confirm it appears in Pasta history. Choose **Check for Updates…** from the app's menu. With no feed override or block in place, observe the request to `pasta-app.com/alpha/appcast.xml` and its result. Stop if the original app cannot read that feed. A successful public monitor and a separate Python client's 403 are both insufficient to establish how the installed app behaves.
2. Quit Alpha. Run the following command in a guest terminal, supplying the original DMG, private candidate DMG and matching appcast. The fixture authenticates the historical image, both code signatures and team IDs, the candidate's notarization, its new embedded feed, its advancing build number and its enclosure signature against the old app's public key. It checks that the installed old app matches the historical signed bundle.

   ```sh
   python3 scripts/private_alpha_rehearsal.py serve "$old_dmg" "$candidate_dmg" "$candidate_appcast" --candidate-sha256 "$signer_sha256"
   ```

3. Leave the fixture running. In a second guest terminal, first verify that `defaults read com.pasta.clipboard.alpha SUFeedURL` reports an absent key. Stop on any pre-existing value. Set **only** this guest's Alpha test preference to the exact loopback URL printed by the fixture. Sparkle supports a user-default feed URL for testing. The app bundle and its signatures stay sealed. [Sparkle updater source](https://github.com/sparkle-project/Sparkle/blob/ab7d71291238df6e0492143b120c9b696a35f603/Sparkle/SPUUpdater.m)

   ```sh
   defaults write com.pasta.clipboard.alpha SUFeedURL -string "$private_guest_feed"
   open "$HOME/Applications/Pasta Alpha.app"
   ```

4. Choose **Check for Updates…** in the old app, check the offered version and select **Install and Relaunch**. Confirm the fixture served both the feed and DMG. Record the old and installed build numbers and successful relaunch. A manual copy or an updater CLI alone does not satisfy this step. The candidate comes from the private fixture; the preceding check records actual legacy HTTPS access. If loopback transport or Gatekeeper rejects it, record the failure and keep those protections enabled.
5. Quit Alpha, stop the fixture with Ctrl-C, remove only the temporary preference and confirm it is absent. Do this on every exit, including an interrupted install. Verify the installed bundle against the signed candidate.

   ```sh
   defaults delete com.pasta.clipboard.alpha SUFeedURL
   defaults read com.pasta.clipboard.alpha SUFeedURL
   python3 scripts/private_alpha_rehearsal.py verify-installed "$old_dmg" "$candidate_dmg" "$candidate_appcast" --candidate-sha256 "$signer_sha256"
   ```

## Verify the first check after migration

Apply a deny rule for the old hostname at the guest's network boundary. Record a denied connection to `pasta-app.com` from that guest and successful independent access to the canonical Alpha feed. An HTTP error received from the old origin does not prove a network block. Leave the local fixture stopped and use a fresh launch of the installed Alpha.

Choose **Check for Updates…** again and record a fresh, successful request from the app/updater to `https://pasta.thinkplay.chatgpt.site/alpha/appcast.xml`. The new feed can report the private build is up to date because the published Alpha is older. Confirm the original synthetic history entry is still visible in Pasta. If the UI is cached, the network request cannot be attributed, or history is missing, leave that check open.

Record only the source commit, old/new builds, candidate digest, code identity/signature verification, legacy request result, blocked-host control, canonical request result and whether the synthetic marker survived. Disconnect and discard the test guest after recording the result. Keep the installation and candidate private.
