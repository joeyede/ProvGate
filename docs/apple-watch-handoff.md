# Apple Watch app: handoff to Claude Code

State on 24 Dec 2026. Branch `apple-watch`, being merged for TestFlight (step 8). It also carries the 1.3.1 version bump,
which is on local `main` but not on `origin/main`. **The relay accepts real commands** since 24 Dec (step 7).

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
| Relay | 13 Go tests pass with `-race` against a local MQTT 5 broker; `go vet` clean. Running on Cloud Run; EMQX login and dry-run Pedestrian and Full work end to end with the emulator | The real `gate-remote` |
| Watch and iPhone Swift | Both compile with no source changes (Xcode 27.2): simulator Debug, and unsigned Release for devices. Watch app opens to its login screen in the watchOS 27.2 simulator | Signing, a real watch, passing the login from phone to watch, watch to relay |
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
8. **TestFlight, on Joey's instruction (24 Dec):** merge `apple-watch` to `main`; Xcode Cloud then builds and uploads.
   Not yet tested when this was started: a real watch, a real gate command from the watch, "Use iPhone login" with the
   new exchange, logout and a wrong password.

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

This file is temporary. Delete it once the watch app ships.
