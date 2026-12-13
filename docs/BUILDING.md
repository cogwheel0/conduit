# Building Conduit

Everything needed to build, run, and verify Conduit from source. If you only
want to *use* the app, install it from the
[App Store](https://apps.apple.com/us/app/conduit-open-webui-client/id6749840287)
or [Google Play](https://play.google.com/store/apps/details?id=app.cogwheel.conduit)
instead.

## Requirements

| | |
| --- | --- |
| Flutter SDK | Flutter `3.47.0` or newer, with Dart `3.13.0` or newer |
| Android | Java 17+, AGP 9.1.0, KGP 2.4.0, Gradle 9.3.1, Android SDK 36, Android 7.0+ (API 24) at runtime |
| iOS | Xcode with an iOS 16.0+ deployment target |
| Go (optional) | Go 1.27.4+ (matching `native/tailscale/go.mod`) to compile the inbuilt Tailscale library (`native/tailscale/build.sh`). Without it the app builds without inbuilt Tailscale. Android rebuilds the library when its sources change; iOS rebuilds it only during `pod install`, so after editing `native/tailscale` run `native/tailscale/build.sh ios` or `pod install` again |
| Backend | An Open WebUI instance, a LibreChat server, an OpenAI-compatible API, an Ollama endpoint, or a Hermes server |

Apple On-Device requires Xcode 26 and an iOS 26 device that supports Apple
Intelligence. It uses the local SystemLanguageModel with a 4K context window;
image input, reasoning controls, and tool parameters are rejected.

Apple Private Cloud Compute additionally requires Xcode 27, an iOS 27 device
that supports Apple Intelligence, and Apple's managed PCC entitlement. The iOS
build keeps PCC compiled out on older SDKs while retaining the iOS 16 deployment
target. PCC accepts image data URLs and Direct generation parameters including
`temperature`, `max_tokens`, `top_p`, `top_k`, `seed`, and OpenAI-style
`response_format.json_schema`; tool parameters are rejected.

## Clone

```bash
git clone --recursive https://github.com/cogwheel0/conduit.git
cd conduit
```

`--recursive` matters. Conduit vendors five submodules:

- `third_party/mermaid`: the native Mermaid renderer packages
  (`mermaid_core`, `mermaid_flutter`), referenced by path from `pubspec.yaml`.
  Without it, `flutter pub get` fails.
- `third_party/katex`: KaTeX assets for math rendering.
- `openwebui-src`: a vendored Open WebUI checkout used **only** as an API
  reference. It is not built or shipped.
- `hermes-src`: a vendored Hermes Agent checkout (NousResearch/hermes-agent)
  used **only** as the reference for the Hermes gateway RPC and REST contracts
  (`tui_gateway/`, `gateway/platforms/api_server.py`). It is not built or
  shipped.
- `librechat-src`: a vendored LibreChat checkout (danny-avila/LibreChat,
  pinned to the oldest release Conduit supports) used **only** as the
  reference for the LibreChat REST and stream contracts (`api/server/routes/`,
  `client/src/hooks/SSE/`, `packages/data-provider/`). It is not built or
  shipped.

For an existing clone:

```bash
git submodule update --init --recursive
```

## Run

```bash
flutter pub get
dart run build_runner build
XCODE_XCCONFIG_FILE="$PWD/ios/Flutter/ArmOnly.xcconfig" flutter run -d ios
# or
flutter run -d android
```

`dart run build_runner build` is not optional. Riverpod providers, Freezed
models, JSON serialization, Drift tables, and Pigeon bindings all generate into
`*.g.dart` / `*.freezed.dart` files that are **git-ignored**. A fresh clone or a
new worktree has none of them, so the analyzer will report hundreds of errors
until codegen runs. If you see missing-symbol errors that look impossible, run
codegen before you start debugging.

The iOS simulator build targets Apple Silicon only. The `XCODE_XCCONFIG_FILE`
setting excludes x86_64 from Swift packages as well as the app and extensions.
Use an ARM emulator or device for Android development.

Pigeon remains pinned separately because its analyzer constraint does not
overlap the Dart 3.13-compatible Riverpod and Freezed generators. Install its
isolated tool dependencies before regenerating platform bindings:

```bash
dart pub get --directory tool/pigeon_codegen
dart tool/pigeon_codegen/bin/generate.dart
```

`vad` 0.0.8 still declares Record 6.x support. The root pubspec temporarily
pins VAD and overrides `record` to 7.1.1; Conduit passes VAD a PCM stream owned
by `VoiceInputService`, so VAD never creates its incompatible internal
recorder. Remove the override and exact VAD pin when [upstream issue
#22](https://github.com/keyur2maru/vad/issues/22) ships Record 7 support. Keep
the Conduit-owned stream until upstream can also preserve externally managed
iOS audio sessions.

### A LibreChat server

`tool/librechat_dev/` runs the vendored LibreChat release in Docker, with
the features Conduit uses turned on and chat sent to Ollama on the host. Web
search, server speech and file search need services the stack does not run;
its README says what each needs. It also covers setup, the User-Agent ban
LibreChat applies to non-browser clients, and recording stream fixtures.

### Experimental Exact client

After worktree setup, use Bun and a checkout of Expo Exact. Set `EXACT` to
that checkout at the revision recorded in `apps/conduit-exact/exact.mjs`.
Run the commands below from `apps/conduit-exact` with the Android SDK and
NDK in `ANDROID_HOME` and `ANDROID_NDK_HOME`. The Android build embeds the
headless core and installs separately as `app.conduit.exact` on arm64.

```sh
bun exact.mjs --help
bun install --frozen-lockfile --ignore-scripts
CONDUIT_PUSH_VARIANT=foss ./android.sh --no-install
CONDUIT_PUSH_VARIANT=play ./android.sh --no-install
```

The local Android build defaults to FOSS. The two APKs in `target/android`
are named `conduit-exact-foss.apk` and `conduit-exact-play.apk`. They use
the same application ID and replace each other in place. Both include the
UnifiedPush connector. Play adds Firebase Messaging and ML Kit speech
recognition with their startup providers removed. Leave registration off
and use no production credentials. Push delivery and speech still need
host integration.

Use `./android.sh` for both variants. It stages the selected variant's
Gradle dependency locks in the app root. After changing Maven dependencies,
run both commands with `--write-locks` and review the generated locks under
`android/play` and `android/foss`. Rebuilding the local Dart core alone
doesn't require new Maven checksums.

On Apple Silicon with Xcode, use `./ios.sh --no-install` for the simulator
and `./mac.sh` for macOS. The simulator needs the debug Flutter assets even
when running the standalone Exact app. Pass `--device` for a physical iPhone.
The scripts use Conduit's Apple development team (`X2662V5DT2`) and clear
Exact's identity and profile overrides. Signed builds need an Apple
Development identity for that team. Physical iPhones also need a matching
provisioning profile for `app.conduit.exact`.
The Mac bundle includes its own copy of the daemon and SQLite. Rebuild the
native host after changing Dart or native code.

On macOS, `bun prepare.ts` stages the desktop Foundation Models engine inside
the Exact app. Accounts checks on-device availability. Private Cloud Compute
is unavailable in this host. For synthetic turns set
`CONDUIT_EXACT_TEST_APPLE=scripted` when launching the Exact Mac agent.
Ordinary launches ignore that switch.

For local verification, `bun prepare.ts` reads the translations and wire
version from this worktree. Run `bun exact.mjs verify web` for the scripted
UI. Build the daemon with `(cd ../daemon && dart build cli)` before running
`bun test tests/chat.test.ts` against loopback fixtures. This keeps SQLite
beside the executable. Rebuild it whenever the core or protocol changes.
For the in-process core, use
`(cd engine && flutter pub get && dart test test/client_test.dart)`.
The web harness has no native core. Keep test data synthetic and do not use
Exact's sharing or publishing commands.

## Verify

```bash
dart tool/setup_worktree.dart        # once per clone or worktree
dart run tool/check_changed.dart     # before you push
```

`tool/setup_worktree.dart` fetches the two submodules the build needs if they
are missing, runs `flutter pub get`, and generates code for the app and the
packages. It is the same as running those steps by hand.

`tool/check_changed.dart` is the local gate before handing work off. It
compares the branch with `origin/main` (or the ref you pass) and runs CI's fast
checks for what changed: the platform UI seam, the package boundaries, the ARB
checks, the analyzer for each changed workspace package and everything that
depends on it, the test files beside the changed files, the relay's format
and lint checks, and for the desktop Cargo workspace the protocol's generated
Rust, `cargo fmt` and `cargo check`. `--list` prints the steps without running
them. It ends by naming the CI jobs it left out.

CI (`.github/workflows/ci.yml`) runs everything on pushes to `main` and on pull
requests. To run the whole app suite yourself, for a dependency bump or a
change to shared test setup:

```bash
flutter analyze
dart run tool/run_test_shards.dart
```

`tool/run_test_shards.dart` runs every test file through a few combined
entrypoints, which is much faster than plain `flutter test`; use
`flutter test <file>` for a single file.

Tests use `flutter_test` with `package:checks` for assertions and `mocktail` for
mocks. Lints come from `flutter_lints` plus `riverpod_lint`.
[internals/testing.md](internals/testing.md) says what to test and how tests
wait for work.

## Release builds

```bash
# Android
flutter build apk --target-platform android-arm,android-arm64 --release
flutter build appbundle --target-platform android-arm,android-arm64 --release

# iOS
XCODE_XCCONFIG_FILE="$PWD/ios/Flutter/ArmOnly.xcconfig" flutter build ios --release
```

`scripts/release.sh` drives the tagged release flow used by the maintainer.

### Native iPhone screens (TestFlight only)

A build with the native iPhone screens takes both sides of one flag, the
Dart define and the Xcode settings; the Runner's first build phase refuses a
release build with only one of them. Add your other defines as usual:

```bash
XCODE_XCCONFIG_FILE="$PWD/ios/Flutter/NativeScreens.xcconfig" \
  flutter build ipa --release --dart-define=CONDUIT_NATIVE_SCREENS=true
```

Such a build is for TestFlight only. Before any upload for review, check the
build holds no native-screen code; from a fastlane lane, before the submit
step:

```ruby
sh("cd \"$(git rev-parse --show-toplevel)\" && dart run tool/check_ios_build_has_no_native_screens.dart build/ios/ipa/conduit.ipa")
```

It takes an `.ipa`, a `Runner.app` or an `.xcarchive`, lists what it looked
for, and exits 1 when it finds native-screen code. In debug builds the Swift
side is always in; `flutter run --dart-define=CONDUIT_NATIVE_SCREENS=true`
adds the Dart side and the debug placeholder in the sidebar
([internals/phone-protocol-host.md](internals/phone-protocol-host.md)).

## Push notifications on Android

Android comes in two push builds, chosen with the `conduitPushVariant` Gradle
property. It is not a product flavor, so `flutter run` and every command above
keep building `play`.

| Variant | Push delivery | Ships to |
| --- | --- | --- |
| `play` (default) | Firebase Cloud Messaging through the Conduit relay, and UnifiedPush | Google Play |
| `foss` | UnifiedPush only. No Firebase, Google Play services or ML Kit code. | F-Droid, IzzyOnDroid |

```bash
flutter build apk --release -P conduitPushVariant=foss
# Gradle directly
cd android && ./gradlew :app:assembleRelease -PconduitPushVariant=foss
```

`-P` is short for `--android-project-arg`. Besides FCM, `foss` leaves out ML
Kit on-device speech recognition (voice input uses the system recognizer) and
Play services location (`geolocator` falls back to the platform location
manager).

The `play` build has no `google-services.json` and no google-services plugin.
It reads its Firebase project from four values, passed as Gradle properties
(`-P…` or `~/.gradle/gradle.properties`) or environment variables:

| Name | Firebase console value (`google-services.json` key) |
| --- | --- |
| `CONDUIT_FCM_PROJECT_ID` | Project ID (`project_id`) |
| `CONDUIT_FCM_APP_ID` | Android app ID, `1:…:android:…` (`mobilesdk_app_id`) |
| `CONDUIT_FCM_API_KEY` | Web API key (`current_key`) |
| `CONDUIT_FCM_SENDER_ID` | Project number (`project_number`) |

Without them the build still succeeds; FCM reports itself unavailable and
UnifiedPush still works. Firebase only starts once the user turns push on.
Debug builds use the application ID `app.cogwheel.conduit.debug`, which needs
its own Android app in the Firebase project for FCM to work.

## Localization

Translations live in `lib/l10n/*.arb`, configured by `l10n.yaml`. English
(`app_en.arb`) is the template; every other locale mirrors its keys.

Do not hand-edit the generated localization Dart. Edit the ARB inputs and let
codegen regenerate. Two helpers validate the result, and CI runs the same
checks:

```bash
dart run tool/validate_arb_locales.dart
dart run tool/verify_arb_descriptions.dart
```

Every key in `app_en.arb` needs an `@key` entry with a `description`, and that
description is the only context a translator gets.

## Project layout

```text
lib/
  core/                 auth, routing, models, networking, database, platform services
    auth/               token storage, interceptors, cookie + proxy handling
    database/           Drift schema, DAOs, mappers, full-text search
    services/           API client, streaming, widgets, quick actions
  features/
    auth/               server setup, login, SSO, proxy auth
    channels/           channel browsing and threaded messaging
    chat/               conversations, attachments, tools, streaming, voice call
    direct_connections/ OpenAI-compatible, Ollama, and OpenRouter profiles
    hermes/             Hermes Agent transport, approvals, scheduled jobs
    navigation/         chat shell, drawer, adaptive navigation
    notes/              note editor and AI-assisted note workflows
    notifications/      notification routing and gating
    profile/            theme, preferences, app customization
    prompts/            prompt helpers and prompt variable UI
    terminal/           WebSocket terminal sessions and file browser
    tools/              tool integration surfaces
    workspace/          native models, knowledge, prompts, tools, skills
  l10n/                 ARB translation sources
  shared/               reusable widgets, theme tokens, task infrastructure
```

## Conventions

- Diagnostics go through `DebugLogger`
  (`packages/conduit_core/lib/utils/debug_logger.dart`) with
  slash-scoped `scope:` values like `auth/proxy`, `streaming/helper`, or
  `models/default`. No raw `print` calls.
- Credentials and auth tokens belong in `flutter_secure_storage` via
  `SecureCredentialStorage`. Auth-bearing headers stay scoped to Dio clients
  configured for the selected `ServerConfig.url`.
- The Open WebUI client is `packages/conduit_core/lib/services/api_service.dart`
  and the `api_service_*.dart` files beside it, one per endpoint family. Verify
  endpoint names against `openwebui-src/` before adding or changing API calls.
- Chat markdown is sanitized in `lib/features/chat/views/chat_page.dart`, but
  Chart.js blocks still render through a WebView in
  `lib/shared/widgets/markdown/markdown_config.dart`. Treat model output as
  untrusted when touching that pipeline.

## Platform permissions

**Android** requests microphone, camera, and optional location access for voice
input, image capture, and location sharing. Attachments go through the system
photo picker, so no broad storage permission is needed.

**iOS** requests microphone, speech recognition, camera, photo library, and
optional location-when-in-use access for the same workflows.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `flutter pub get` cannot resolve `mermaid_core` | Submodules are missing. Run `git submodule update --init --recursive`. |
| Analyzer reports errors in files you never touched | Generated code is missing. Run `dart run build_runner build`. |
| Codegen fails with output conflicts | `dart run build_runner build --delete-conflicting-outputs` |
| iOS device build fails | `cd ios && pod install`, then confirm signing in Xcode. |
| Android build fails | Check the Java 17 / Gradle toolchain, then `flutter clean`. |
| Streaming stalls against your server | Confirm `ENABLE_WEBSOCKET_SUPPORT="true"` on the Open WebUI deployment. |
