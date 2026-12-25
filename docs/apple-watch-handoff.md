# Apple Watch app: handoff to Claude Code

State on 25 Dec 2026. Version 1.3.1 is on `main` (PR #15) and in TestFlight; fixes are on branch
`watch-fixes` (step 8). **The relay accepts real commands** since 24 Dec (step 7).

**This repo is public.** Keep account details and unrelated project names out of this file.

## Goal

An Apple Watch app that opens the gate without the phone. It keeps its own login in the
watch's Keychain and takes that login from the iPhone app when there is one, so Joey
doesn't have to type it on the watch.

## Decisions, and why

- **No MQTT on the watch.** watchOS blocks WebSockets and other low-level networking for ordinary
  apps ([Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)).
  The simulator doesn't enforce this, so a direct port would pass there and fail on a real watch.
  An audio-session workaround exists but was rejected: App Review risk, and it could break in any update.
- **HTTPS relay on Google Cloud Run**, in `relay/` (Go). Chosen over:
  - the NAS: its firewall only allows UK web traffic, and the home IP can change;
  - Cloudflare Workers: reports that deployed Workers ignore custom ports, and the broker is on 8084.
- **The phone announces its login; it doesn't push it** (24 Dec). WatchConnectivity saves an application context in a file
  outside the Keychain on both devices, and the password used to be in it. Now it holds only a random revision ID, and the
  watch gets the login in a direct reply. The phone must be in reach the first time; the watch retries when it opens or
  the phone comes back. Checked in the simulator: the old files with the password were replaced on both sides.
- **`DRY_RUN_ONLY` stays a deployment setting, not an API** (24 Dec). Each command already carries its own `dryRun`;
  this is a separate lock that the gate login can't undo. If it is missing, the relay is dry run only:
  real commands need an explicit `DRY_RUN_ONLY=false`.
- **EMQX's own HTTP API was rejected**: it needs an App ID and Secret, which must not ship in an app.
- **Logging out on the phone does not log the watch out.** This was Claude's reading of "completely
  independent"; Joey has been told but hasn't explicitly confirmed it.

Architecture and rules for the code are in the "Apple Watch app" section of `CLAUDE.md`.
Relay API, settings and deploy commands are in `relay/README.md`.

## What has and hasn't been checked

| Part | Checked (24 Dec 2026) | Not checked |
|---|---|---|
| Relay | 13 Go tests pass with `-race` against a local MQTT 5 broker; `go vet` clean. Running on Cloud Run; EMQX login and dry-run Pedestrian and Full work end to end with the emulator | - |
| Watch and iPhone Swift | Both compile with no source changes (Xcode 27.2): simulator Debug, and signed Release with App Store export (25 Dec). Watch app opens to its login screen in the watchOS 27.2 simulator | See the untested list in step 8 |
| `project.pbxproj` | Builds from the command line; watch app is embedded in the iPhone app, both 1.3.1 | Xcode Cloud and GitHub CI |
| Unit tests, including `WatchLoginTests` | 66 passed, 0 failed (after the login change) | 8 live-broker integration tests, skipped by default |

## Next steps

1. **DONE 24 Dec. Compile first.** Check that the watchOS platform is installed in Xcode, then:
   ```bash
   xcodebuild -project ProvGate.xcodeproj -scheme ProvGateWatch -destination 'generic/platform=watchOS Simulator' build
   xcodebuild -project ProvGate.xcodeproj -scheme ProvGate -destination 'platform=iOS Simulator,name=iPhone 17' build
   bash scripts/run-tests.sh
   ```
   No compile errors; nothing had to be fixed.
2. **DONE 24 Dec. Relay tests on this Mac:** `cd relay && go test ./...`
3. **DONE 24 Dec. Relay deployed in dry-run mode**, approved by Joey. New Google Cloud project `provgate-relay-1b259e`,
   Cloud Run service `provgate-relay`, region `europe-west3`, `DRY_RUN_ONLY=true`, at most 1 instance.
   Address: https://provgate-relay-881062593349.europe-west3.run.app
   Checked live: `/health` gives 200, a request without a login gives 401, and the log shows `dryRunOnly: true`.
   To free a billing slot, an old empty project was unlinked from billing, with Joey's OK.
   The default build account was given the Cloud Run Builder role, which new projects need.
4. **DONE 24 Dec. Address set** in `ProvGateWatch/WatchConfig.swift`; the watch app and iPhone app still build.
5. **NEXT. Test in dry run on a real watch** with the emulator running
   (`cd ~/proj/gate-project/gate-remote && make emulator`). Try all four buttons and the Inside/Outside switch.
   Then repeat with the iPhone's Wi-Fi and Bluetooth turned off in Settings (not Control Center).
   24 Dec: emulator started on this Mac and online on EMQX (mock buttons, `gate/test` only).
   **Blocked: Xcode can't connect to Joey's watch** (Ultra 2, paired). It shows "OS version lower than deployment target",
   but the app needs only watchOS 10; Xcode couldn't read the watch's version at all, so that message is probably wrong.
   To try: watch unlocked and on the same Wi-Fi as the Mac, iPhone plugged in and unlocked, Developer Mode on for both.
   Joey chose to test in the watchOS simulator first (24 Dec): app installed on Apple Watch Series 12 (46mm), watchOS 27.2.
   The phone app is installed on its paired simulator, iPhone 18 Pro Max, for testing "Use iPhone login".
   **The phone app starts in live mode on a new install** and doesn't use the relay, so the relay's lock doesn't cover it.
   Its Dry run setting was turned on there before first launch; check for "DRY RUN" before pressing its buttons.
   **Passed in the simulator (24 Dec):** login on the watch, then Pedestrian and Full, each sent once through the live relay
   and EMQX to the emulator, which replied with success. Left and Right also passed: 6 presses,
   each delivered once with success. The order reversed after the first pair, which fits the Inside/Outside swap; the logs
   don't record which button was tapped, so Joey still has to confirm it. Still to do: step 6's wrong password and logout.
   **"Use iPhone login" failed at first; simulator problem, not an app bug.** If a brand-new simulated watch opens the app
   before it has ever connected to its simulated phone, WatchConnectivity never activates, and retrying `activate()` is
   ignored. Reopening the watch app fixes it (reproduced on a fresh pair). A real watch is always paired first.
   The phone did send its login. Still to confirm with the new login exchange: the button, and automatic login.
   A real watch is still needed afterwards, for its own network connection.
6. **Test the login paths:** automatic from the phone, "Use iPhone login", typed on the watch,
   a wrong password, and logging out on the watch and reopening the app (it must stay logged out).
7. **Relay live since 24 Dec, on Joey's instruction:** `DRY_RUN_ONLY=false`. Commands marked as dry run still go only to
   `gate/test`. The watch's Dry run switch now decides: on by default in Debug builds, **off in TestFlight builds**.
   To lock it again: `gcloud run services update provgate-relay --project provgate-relay-1b259e --region europe-west3
   --update-env-vars DRY_RUN_ONLY=true`
8. **TestFlight, on Joey's instruction (24 Dec): installed and working on Joey's watch.** Merged to `main` as `24c17c8` (PR #15) after the GitHub tests
   passed. The merge didn't start an Xcode Cloud build that we could see, so Joey started one on `main` by hand.
   **That build failed on export; nothing reached testers.** It compiled, but App Store, Ad Hoc and Development exports all
   failed. App Store Connect lists the error under Code Signing.
   **Fixed 25 Dec; the Xcode Cloud rebuild of `24c17c8` passed with 0 errors.** With Joey signed in to Xcode, a signed archive and App Store
   export on this Mac both succeeded with no source changes. Xcode created the signing profile for
   `BitChor.ProvGate.watchkitapp`, which this Mac didn't have before; the missing app ID was probably what broke the first
   cloud build. App, widget and watch app are all signed with Apple Distribution, version 1.3.1. The local export wasn't uploaded.
   **Dry run on the installed release build, 25 Dec 10:47-10:48 UTC: passed.** Six presses (Full, Pedestrian, Right, Left,
   Left, Right) each went through the live relay (HTTP 200) and reached the emulator once. All were dry run. The app's first
   status request had Dry run off, as expected for a TestFlight build.
   **Without the phone, 25 Dec: passed.** With the phone turned off (Joey), Full at 10:59:53 and Pedestrian at 10:59:58 UTC,
   both dry run, reached the emulator once each. Not known: whether the watch used cellular or Wi-Fi.
   **First real press from the watch, 25 Dec 11:07:15 UTC: passed.** One Pedestrian; the relay sent it once with
   `dryRun: false`, the Pi logged it once, the relay got success back in 1.1 s, and Joey saw the gate open.
   **Login on the real watch, 25 Dec (Joey):** logout, a wrong password and "Use iPhone login" work, with three things to fix:
   - Logging out in Settings gives no feedback: Settings stays open until you leave it.
   - The wrong-password message is at the top of the form, out of sight. Scroll to it.
   - "Use iPhone login" failed the first time and worked the second. The relay got no request for the first try, so it
     probably failed between watch and phone. Likely the phone wasn't reachable yet; not confirmed.
   A code review and a security review were done on 25 Dec; fixes are still to be agreed with Joey.
   PR #16 (merged 25 Dec, `797224e`) stops CI uploading raw test result bundles. CI's live-broker tests now use a
   login limited to the dry-run topics, and pass.
   **Fixes in PR #17 (branch `watch-fixes`), 25 Dec. Merged 25 Dec as `13e12c6`; the Xcode Cloud build passed. Joey tested TestFlight build 30 on 25 Dec: it looks good.** 87 app tests in the run
   (13 new, for the watch app's logic) and all relay tests with `-race` pass; the watch app builds.
   - Watch: a phone login is checked before it replaces the watch's own; a late rejection no longer deletes a newer login;
     "no reply" stays until dismissed; Left and Right show inside or outside; an offline gate shows as offline; logout closes
     Settings and says so; login errors scroll into view; "Use iPhone login" keeps trying for 8 seconds.
   - Watch and relay: one ID per tap. The Pi already ignores repeats, so it needs no update for this.
   - Relay: active requests finish before a shutdown; the 10-second limit counts from when the request arrives; an answer
     that arrives just before a dropped connection is no longer lost.
   **Relay deployed 25 Dec** as revision `provgate-relay-00003-26z`, real commands still allowed. It accepts both watch app
   versions. Checked live with dry runs: the old format works, and the same ID sent twice pressed the emulator once.
   Don't roll back to `00002` once the new watch app is out: that one refuses requests that contain an `id`.
   For the Pi's next update (about 2 Jan, with the HiveMQ removal): ignore retained messages on the control topic.
   Not yet tested: Full, Left and Right for real from the watch. Not confirmed: that the build is available to the whole
   internal group.

## Ask Joey before

- Sending any command that isn't a dry run: it moves a physical gate.
- Deploying to Google Cloud, or changing `DRY_RUN_ONLY`.
- Pushing, or merging to `main`. A merge makes Xcode Cloud upload a build to the TestFlight group.

## Loose ends

- CI (`.github/workflows/tests.yml`) and Xcode Cloud build the ProvGate scheme, which now includes the
  watch app, so both need the watchOS platform.
- `privacy.md` now describes the relay. Joey should read it, and check the App Store privacy answers still match.
- `CLAUDE.md` says `MARKETING_VERSION` must match the Android app. This branch doesn't change it.
- Left uncommitted on purpose: `.claude/`, `xcshareddata/xcodecloud/` and `xcschememanagement.plist`.
  They were not part of this work.
- Optional: complications or a Smart Stack widget, and Siri on the watch. Not started, not requested.
- **Wear OS version (25 Dec 2026):** written in the Android repo (PR #15 there, merged 25 Dec as `678372b`), using this relay. It builds and its unit tests pass. On a Wear OS 5.1 emulator (`Wear_OS_Large_Round`), the screens fit the round display, login works, and a dry-run Pedestrian press reached the gate emulator. It is now paired with the `Pixel_9_Pro` emulator; the Wear OS app only opens there through `adb shell am start -n com.google.android.wearable.app/.EmulatorActivity`, after `adb forward tcp:5601 tcp:5601` on the phone. Joey tested the login steps there, and six dry-run presses (all four buttons, then Left and Right from outside) each arrived once and correctly swapped. A wrong password shows its error. Dry run and Log out are behind Settings, as on the Apple Watch. Published to internal testing on 25 Dec: phone 1.3.1 (43) and watch 1.3.1 (1000044), with the fixes from a code and a security review. Watch build 1000042 can send a command late on a poor connection: don't use it. Joey reports it works on a real Wear OS watch, installed from the internal testing track (25 Dec). Which buttons and modes were tried there isn't recorded.
- **Privacy page (25 Dec 2026):** `privacy.md` now covers the Wear OS app and the server logs. It says the relay's logs are deleted after 30 days, which is the Google Cloud log setting: update the page if that changes. Joey chose to keep the relay's logging as it is. It also says how to ask for data to be deleted; Google Play's Data safety form links to it. The Data safety answers (Diagnostics, for security) were drafted on 25 Dec. The App Store privacy answers still need the matching change (Other Diagnostic Data, App Functionality, not linked, no tracking).

This file is temporary. Delete it once the watch app ships.
