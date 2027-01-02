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
| iOS | Xcode with an iOS 16.0+ deployment target. Build an app you ship with Flutter `3.50.3` or newer: with an older one VoiceOver can lose everything on the screen |
| Go (optional) | Go 1.27.4+ (matching `native/tailscale/go.mod`) to compile the inbuilt Tailscale library (`native/tailscale/build.sh`). Without it the app builds without inbuilt Tailscale. Both builds rebuild the library when its sources change: on iOS the Runner scheme runs `native/tailscale/ensure_ios.sh` before each build, which logs to `ios/Frameworks/ConduitTailscale.log`. `CONDUIT_SKIP_TAILSCALE=1` builds iOS without it |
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

## Verify

```bash
dart tool/setup_worktree.dart        # once per clone or worktree
dart tool/check_changed.dart     # before you push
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

CI (`.github/workflows/ci.yml`) runs on each pull request what its changes can
affect, and everything on `main` every two hours, when something was merged. To
run the whole app suite yourself, for a dependency bump or a change to shared
test setup:

```bash
flutter analyze
dart tool/run_test_shards.dart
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
An Archive made in Xcode.app compiles the microphone and speech recognition
permissions out of permission_handler, so it is not a supported way to make
an iOS release.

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
sh("cd \"$(git rev-parse --show-toplevel)\" && dart tool/check_ios_build_has_no_native_screens.dart build/ios/ipa/conduit.ipa")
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

When a native library's version changes, build the `play` app once and run
`dart tool/native_licenses.dart`: it writes the libraries' texts for the licence
page again.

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
dart tool/validate_arb_locales.dart
dart tool/verify_arb_descriptions.dart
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
| iOS device build fails | Confirm signing in Xcode. |
| Android build fails | Check the Java 17 / Gradle toolchain, then `flutter clean`. |
| Streaming stalls against your server | Confirm `ENABLE_WEBSOCKET_SUPPORT="true"` on the Open WebUI deployment. |
