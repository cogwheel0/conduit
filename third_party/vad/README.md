# vad 0.0.8, patched

A copy of [`vad` 0.0.8](https://pub.dev/packages/vad/versions/0.0.8)
(keyur2maru/vad, MIT, see `LICENSE`) with a few fixes, listed below. The
upstream README is `UPSTREAM_README.md`.

## What changed

`SileroV5Model.process` (native) now gives Silero v5 the last 64 samples of
the previous frame in front of each 512-sample frame, and `resetState`
forgets them. The new `SileroV5Context` in
`lib/src/platform/native/inference/silero_v5_context.dart` holds them.

Smaller changes:

- Native ONNX Runtime inference (`SileroV5Model` and `SileroV4Model`) now uses
  [`flutter_onnxruntime`](https://pub.dev/packages/flutter_onnxruntime)
  instead of custom Dart FFI bindings, CocoaPods `onnxruntime-objc`, and
  bundled Android Gradle wiring. This brings iOS Swift Package Manager support
  (avoiding Microsoft's broken `download.onnxruntime.ai` CocoaPods host and
  removing the last non-SPM iOS plugin), keeps ONNX Runtime memory management
  in native code, and passes recurrent state tensors directly across frames
  without copying them back through Dart.
- Per-frame Dart allocation churn on the hot path is eliminated:
  `VadIterator` buffers PCM16 bytes in a reusable `Uint8List`, decodes
  straight into `Float32List`, emits an unmodifiable `Float32List` view on
  `frameProcessed`, and skips per-frame timestamp string formatting unless
  `isDebug` is true.
- `VadIterator.withInference` (and exporting `VadInference`/`VadModel` from
  `lib/vad.dart`) exposes dependency injection so pure-Dart unit tests can
  exercise framing and lifecycle without loading native ONNX Runtime.
- `VadIterator._combineFrames` and `VadHandler`'s speech-end and chunk
  events convert audio straight into typed lists (`Int16List`,
  `Float64List`) instead of through boxed lists, which for a ten-minute
  recording cost hundreds of MB at once.
- `pubspec.yaml` declares `record: ^7.1.1`, the version Conduit builds
  against, so the app no longer needs a `record` override.

## Why

Silero v5 expects that context: the reference implementation
(snakers4/silero-vad, `OnnxWrapper`) prepends it on every call. 0.0.8 sends
bare frames. Without the context the model's scores fall with input level,
so quiet speech reads as silence. Server dictation then stopped while people
were still talking and cut their last words from the recording
(cogwheel0/conduit#752). Conduit bundles the official v5.1 model
(`assets/vad/silero_vad_v5.onnx`).

## What was left out

Only what Conduit builds from is here: `lib/`. The upstream FFI bindings,
Android/iOS plugin glue, prebuilt onnxruntime libraries for Linux and Windows
(about 60 MB), macOS podspec, example, images, model copies, and ffigen
headers are omitted; native ONNX Runtime is supplied by `flutter_onnxruntime`.
The web model (`lib/src/platform/web/`) is unchanged; Conduit does not build
for the web.

## Updating

If upstream ships the context fix and SwiftPM/modern ONNX Runtime support,
delete this directory and depend on the published package again.
