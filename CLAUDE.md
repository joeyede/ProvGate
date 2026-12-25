# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Source project

ProvGate is a native Swift/SwiftUI iOS replacement for the `gate-app` component in `/Users/joeyedelstein/proj/gate-project`. That repo contains the full IoT system:

```
ProvGate (this repo)  ──MQTT (WSS 8084)──►  EMQX Cloud  ──MQTT──►  gate-remote (RPi)  ──GPIO──►  physical remote
```

- **gate-remote** (`gate-project/gate-remote/`) — Go service on a Raspberry Pi W; maps MQTT commands to GPIO pins (GPIO17/24/27/22) that simulate button presses on the physical gate remote. Deployed as a systemd service.
- The gate-app in gate-project is the React Native/Expo version of the same app. ProvGate replicates its feature set natively.
- Commands (`pedestrian`, `full`, `left`, `right`) and topic names are identical between both clients — the `gate-remote` backend doesn't distinguish which client sent the command.

There is also an **Android version** of ProvGate (Kotlin/Jetpack Compose) in a separate repo. On this machine it lives at `~/AndroidStudioProjects/ProvGate/` — the path may differ on other systems. For manual end-to-end testing with dry-run mode, run the gate emulator, which is gate-remote itself in emulator mode: `cd ~/proj/gate-project/gate-remote && make emulator`. In dry run all traffic (control, responses, status, presence) uses `gate/test`; it publishes retained presence, Last Will and heartbeats and acks commands. Credentials come from the gitignored `gate-remote/.env.emulator` (template `.env.emulator.example`). Without it running the app shows "Gate offline" — immediately if the emulator has run before (its retained offline/Will message stays on the broker), otherwise after the 150 s connect timeout.

## Build & Run

Open `ProvGate.xcodeproj` in Xcode and use ⌘R to build and run, or use the CLI:

```bash
# Build
xcodebuild -project ProvGate.xcodeproj -scheme ProvGate -destination 'platform=iOS Simulator,name=iPhone 17' build
```

For running tests, see [Testing](#testing) below.

Dependencies are managed via Swift Package Manager (SPM) and resolved automatically on build.

`ProvGate/Config.swift` holds the EMQX Cloud broker host and port. It is committed (the host is not a secret — it ships inside the App Store binary; the real secret is the per-user MQTT username/password, which lives only in the Keychain at runtime). No setup step is needed before building.

## Testing

Tests live in two targets:

- **`ProvGateTests`** — [Swift Testing](https://developer.apple.com/documentation/testing) (`@Test`/`@Suite`/`#expect`), split into:
  - **Unit tests** (`ProvGateTests.swift`) — pure logic and state-machine checks (action swap, correlation-ID encoding, keychain round-trips, reconnect backoff, dry-run flag, gate presence/indicator handling). No network, no credentials (they never touch the broker).
  - **Integration tests** (`MQTTIntegrationTests.swift`) — exercise the full MQTT path against the **live EMQX broker** using dry-run topics (`gate/test/...`), so the physical gate is never touched. A `MQTTTestObserver` helper subscribes to what the system-under-test publishes and replies on the response topic to simulate `gate-remote`. These suites are gated with `.enabled(if: canRunIntegration())`, which requires **both** an explicit opt-in (`PROVGATE_RUN_INTEGRATION=1` in the test process environment) **and** credentials. They **skip by default** — having credentials in the keychain is not enough. Tests that assume nobody answers use a unique random topic prefix (`gate/test/it-<uuid>`, via the DEBUG-only `topicPrefixOverride` seam) so a running gate emulator can't reply.
- **`ProvGateUITests`** — XCUITest UI flows.

### Run unit tests (no credentials needed)

```bash
bash scripts/run-tests.sh
```

Or directly with xcodebuild:

```bash
xcodebuild test -project ProvGate.xcodeproj -scheme ProvGate \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:ProvGateTests
```

Without the opt-in the integration suites skip themselves and only the unit tests run.

### Run a single suite

Swift Testing filters at the **suite** level (the XCTest `Target/Class/method` form does not apply):

```bash
xcodebuild test -project ProvGate.xcodeproj -scheme ProvGate \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:ProvGateTests/ActionSwapTests
```

### Run integration tests (live broker)

Integration tests read `PROVGATE_TEST_USERNAME` / `PROVGATE_TEST_PASSWORD` from the environment. **iOS Simulator test processes do not inherit the parent shell's environment**, and a scheme `<EnvironmentVariable>` with value `$(VAR)` is injected *literally* (the macro never expands) — which silently feeds garbage credentials to the broker. The only reliable channel is the simulator's launchd environment, which `scripts/run-tests.sh --with-env` sets up for you (it also sets the `PROVGATE_RUN_INTEGRATION=1` opt-in, and refuses to run while the gate emulator is up):

```bash
bash scripts/run-tests.sh --with-env
```

This sources `~/.provgate-test-env` (git-ignored, never committed) and pushes the credentials into the booted simulator via `xcrun simctl spawn booted launchctl setenv` before running the full `ProvGateTests` target. `~/.provgate-test-env` defines:

```bash
export PROVGATE_TEST_USERNAME="..."
export PROVGATE_TEST_PASSWORD="..."
```

### Code coverage

```bash
xcodebuild test -project ProvGate.xcodeproj -scheme ProvGate \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -enableCodeCoverage YES -resultBundlePath /tmp/provgate-cov.xcresult
xcrun xccov view --report --only-targets /tmp/provgate-cov.xcresult   # per-target summary
xed /tmp/provgate-cov.xcresult                                        # open in Xcode
```

App-target coverage is ~87% with all targets run; the MQTT/logic layer (`MQTTManager`, `GateCommandSender`, `CredentialsStore`, `GateHelpers`) is 82–100%. The only uncovered files are the Siri App-Intents glue (`GateIntents.swift`, `GateShortcuts.swift`).

## Architecture

`MQTTManager` is the single source of truth — an `@Observable @MainActor` class held as `@State` in `ProvGateApp`, injected via `.environment(mqtt)` and read with `@Environment(MQTTManager.self)` in every view. It takes injectable `CredentialsStore` and `UserDefaults` dependencies (via a `#if DEBUG` init) so tests can isolate the keychain and the dry-run flag.

**State machine** (`ConnectionState`): `initializing → connecting → connected | disconnected`; a dropped connection cycles through `reconnecting` before retrying. `ContentView` switches between `ConnectingView`, `LoginView`, and `GateControlView` based on this state.

**MQTT connection**: Connects to EMQX Cloud over WebSocket + TLS (port 8084, path `/mqtt`). On app launch, `startup()` checks `CredentialsStore`; if `rememberMe` is set it immediately starts connecting. `handleAppBecameActive()` re-connects on foreground if credentials are saved but state is `.disconnected`.

**Gate commands**: `sendCommand(_:)` publishes JSON to `gate/control`. Left/right actions are swapped when `isOutsideView = true` (outside perspective). Each command gets a UUID correlation ID embedded in MQTT5 publish properties (`responseTopic` + `correlationData`). Responses arrive on `gate/responses/<clientID>` and are matched back via `pendingCommands`.

**Credentials**: `CredentialsStore` stores username/password in the iOS Keychain (`ProvGate.MQTT` service) and the `rememberMe` flag in `UserDefaults`.

## Key files

| File | Role |
|------|------|
| `MQTTManager.swift` | All MQTT logic, connection lifecycle, command dispatch, response handling |
| `GateCommandSender.swift` | Standalone one-shot MQTT sender used by App Intents (Siri/Shortcuts) — fresh connection per invocation, no shared state with the main app session |
| `GateHelpers.swift` | Shared pure helpers (`resolvedAction`, `encodeCorrelationId`, app-group constant) used by the app, widget, and tests |
| `CredentialsStore.swift` | Keychain read/write wrapper (injectable service / app-group for test isolation) |
| `ContentView.swift` | Root view, routes on `connectionState`, shows toast notifications |
| `GateControlView.swift` | Gate buttons + inside/outside perspective toggle |
| `LoginView.swift` | Credential entry form, pre-fills from saved credentials |
| `ProvGateTests/MQTTIntegrationTests.swift` | `MQTTTestObserver` helper + live-broker integration suites (credential-gated) |
| `scripts/run-tests.sh` | Test runner; `--with-env` injects broker creds into the simulator for integration tests |

## Apple Watch app

`ProvGateWatch/` is an independent watchOS app embedded in the iOS app. watchOS blocks WebSockets for ordinary apps (Apple TN3135) and **the simulator doesn't enforce it**, so the watch must never use CocoaMQTT or `URLSessionWebSocketTask`. It makes HTTPS calls to `relay/`, a Go service on Cloud Run that does the MQTT part (see `relay/README.md`).

- **Login:** `WatchLoginSender` (iOS) announces over WatchConnectivity that a login was saved with "Remember me"; `PhoneLoginReceiver` (watch) then asks for it and gets it in a direct reply. **Never put the login in an application context:** WatchConnectivity saves that in a file outside the Keychain. It carries only `CredentialsStore.revision()`, a random ID that changes with the login. The watch keeps its own Keychain copy. Logging out on the phone does not log the watch out, and after logging out on the watch the phone login is only used again on request.
- **Relay address:** `ProvGateWatch/WatchConfig.swift`. While it is empty the watch shows "Relay address not set".
- **Dry run:** the watch has its own switch, independent of the phone's. Debug builds start with it on.
- **Never retry a command** in the watch app or the relay: a second one could move the gate twice. "No reply" means the outcome is unknown, so that message stays until it is dismissed.
- **One ID per tap:** the watch creates it, and the relay uses it for both the correlation data and the reply topic, because gate-remote ignores a repeat only when both match.
- **A login from the phone is checked with the relay before it replaces the watch's own**, so a mistyped one can't log the watch out.
- **Tests:** `ProvGateTests` also compiles `WatchGateModel`, `RelayClient` and `WatchConfig` (`WatchGateModelTests`).
- **Shared files:** `GateHelpers`, `CredentialsStore` and `WatchLogin` are compiled into the watch target through explicit file references, like the widget's.
- Building the ProvGate scheme also builds the watch app, so Xcode needs the watchOS platform installed.

Relay tests: `cd relay && go test ./...` (own broker, never touches EMQX).

## Dependencies (SPM)

- **CocoaMQTT 2.2.4** — MQTT5 client (`CocoaMQTT5`, `CocoaMQTT5Delegate`)
- **MqttCocoaAsyncSocket 1.0.8** — socket layer used by CocoaMQTT
- **Starscream 4.0.8** — WebSocket transport used by CocoaMQTT

## MQTT topics

| Topic | Direction | Purpose |
|-------|-----------|---------|
| `gate/control` | publish | Gate command JSON `{"action":"full\|pedestrian\|left\|right"}` with MQTT5 response topic `gate/responses/<clientID>` + correlation data; message expiry 10 s (`GateHelpers.commandExpirySeconds`) so a command is dropped rather than queued and the gate can't move long after a tap |
| `gate/status` | subscribe | Liveness heartbeat `{"hb":"<RFC3339>"}` every minute, not retained, plus one right after gate-remote connects |
| `gate/presence` | subscribe | Retained `{"state":"online","since":...,"version":...}` on every gate-remote (re)connect; retained Last Will `{"state":"offline"}` published by the broker about 1.5x the 20 s keepalive after the Pi drops (clean shutdown publishes offline explicitly) |
| `gate/responses/#` | subscribe | Command acknowledgements `{"status":"success\|failed","action":...,"error"?}` (matched via correlation ID) |

In dry run all four topics use the `gate/test` prefix (`topicPrefix`), so the gate-remote emulator must be running (see Testing / the Android note above).

### Gate indicator

`GateControlView` shows a second dot next to the broker status, only while connected: Gate online / Gate offline (+ "since HH:MM" only for a live transition; a retained offline has no time) / Gate not responding (presence online but no heartbeat for 150 s) / Checking gate… `GateHelpers.gateIndicator(presence:heartbeatOnline:)` combines `MQTTManager.gatePresence` (from `<prefix>/presence`) with `gateOnline` (a heartbeat watchdog, 150 s, `heartbeatTimeout`). The watchdog is armed on CONNECTED, so if neither a heartbeat nor online presence arrives within 150 s of connecting, `gateOnline` becomes false and the gate shows offline. Without presence, heartbeats alone decide. CarPlay uses the same combined indicator (not-responding shows as "Offline", checking as "Ready"). A heartbeat on `<prefix>/status` while presence is `.offline` flips presence back to online. Same rules as the web and Android apps. Presence tests: `GateIndicatorTests` and `GatePresenceHandlingTests` in `ProvGateTests/ProvGateTests.swift`.

## Versions & releases

- **Version (single source):** `MARKETING_VERSION` is set once at the **project** level (Project → Build Settings → Marketing Version); every target (app, GateWidget, tests) inherits it. Bump it there only. App Store Connect rejects new builds for a version that is already approved ("train closed"), so bump it after each App Store release.
- **Synced with Android:** `MARKETING_VERSION` must always equal the Android app's `appVersion` (`gradle.properties` in the Android repo, `~/AndroidStudioProjects/ProvGate/`), which becomes its `versionName`. When either app's version changes, bump the other to the same number. Build numbers are not shared.
- **Build number:** owned by **Xcode Cloud**, which overrides `CURRENT_PROJECT_VERSION` with its own counter. Both Info.plists use `$(CURRENT_PROJECT_VERSION)`; locally it is just `1`. The old `BuildNumber.txt` + local pre-commit bump hook is retired.
- **Releasing to TestFlight:** merge to `main`. The Xcode Cloud "Default" workflow archives and uploads; the internal group **Edelfam** receives Xcode Cloud builds automatically.
- **Export compliance:** `ITSAppUsesNonExemptEncryption = NO` in `ProvGate/Info.plist` (the app only uses Apple's OS-provided encryption: TLS, Keychain), so builds are not held for the encryption question.
