import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/utils/debug_logger.dart';

typedef _EventCbNative = Void Function(Int64 handle, Pointer<Utf8> jsonUtf8);

typedef _StartNative = Int64 Function(
  Pointer<Utf8> configJson,
  Pointer<NativeFunction<_EventCbNative>> callback,
  Pointer<Pointer<Utf8>> errorOut,
);
typedef _StartDart = int Function(
  Pointer<Utf8> configJson,
  Pointer<NativeFunction<_EventCbNative>> callback,
  Pointer<Pointer<Utf8>> errorOut,
);

typedef _StatusNative = Pointer<Utf8> Function(Int64 handle);
typedef _StatusDart = Pointer<Utf8> Function(int handle);

typedef _LogoutNative = Int32 Function(
  Int64 handle,
  Pointer<Pointer<Utf8>> errorOut,
);
typedef _LogoutDart = int Function(
  int handle,
  Pointer<Pointer<Utf8>> errorOut,
);

typedef _StopNative = Void Function(Int64 handle);
typedef _StopDart = void Function(int handle);

typedef _FreeStringNative = Void Function(Pointer<Utf8> ptr);
typedef _FreeStringDart = void Function(Pointer<Utf8> ptr);

/// Native FFI implementation of [TailscaleRuntimePort] backed by
/// `libconduit_tailscale` (the in-repo Go `tsnet` library in `native/tailscale`).
final class FfiTailscaleRuntime implements TailscaleRuntimePort {
  FfiTailscaleRuntime({String? libraryPath})
    : _bindings = _TailscaleNativeBindings.tryLoad(libraryPath: libraryPath);

  final _TailscaleNativeBindings? _bindings;
  final StreamController<TailscaleRuntimeEvent> _events =
      StreamController<TailscaleRuntimeEvent>.broadcast();

  NativeCallable<_EventCbNative>? _eventCallback;
  int _handle = 0;
  bool _disposed = false;

  @override
  bool get isAvailable => _bindings != null;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  @override
  Future<void> start(TailscaleStartParams params) async {
    if (_disposed) return;
    final bindings = _bindings;
    if (bindings == null) {
      throw StateError('Embedded Tailscale library is not bundled in this build.');
    }

    await stop();

    _eventCallback = NativeCallable<_EventCbNative>.listener(_onNativeEvent);

    final configPayload = jsonEncode(<String, Object?>{
      'hostname': params.hostname,
      'controlUrl': params.controlUrl,
      'authKey': params.authKey,
      'cacheDir': params.cacheDir,
      'initialState': params.initialState,
    });

    final configPtr = configPayload.toNativeUtf8();
    final errOut = calloc<Pointer<Utf8>>();
    errOut.value = nullptr;

    try {
      final handle = bindings.start(
        configPtr,
        _eventCallback!.nativeFunction,
        errOut,
      );
      if (handle == 0) {
        final errPtr = errOut.value;
        final message = errPtr != nullptr
            ? errPtr.toDartString()
            : 'Failed to start Tailscale node.';
        if (errPtr != nullptr) {
          bindings.freeString(errPtr);
        }
        _closeCallback();
        throw StateError(message);
      }
      _handle = handle;
    } finally {
      calloc.free(configPtr);
      calloc.free(errOut);
    }
  }

  @override
  Future<TailscaleStatus?> refreshStatus() async {
    final bindings = _bindings;
    if (bindings == null || _handle == 0) return null;

    final rawPtr = bindings.status(_handle);
    if (rawPtr == nullptr) return null;
    try {
      final decoded = jsonDecode(rawPtr.toDartString());
      if (decoded is Map) {
        return TailscaleStatus.fromNativeJson(
          Map<String, dynamic>.from(decoded),
        );
      }
      return null;
    } finally {
      bindings.freeString(rawPtr);
    }
  }

  @override
  Future<void> logout() async {
    final bindings = _bindings;
    final handle = _handle;
    _handle = 0;
    if (bindings == null || handle == 0) return;

    final errOut = calloc<Pointer<Utf8>>();
    errOut.value = nullptr;
    try {
      final code = bindings.logout(handle, errOut);
      if (code != 0) {
        final errPtr = errOut.value;
        final message = errPtr != nullptr
            ? errPtr.toDartString()
            : 'Failed to sign out of Tailscale.';
        if (errPtr != nullptr) {
          bindings.freeString(errPtr);
        }
        throw StateError(message);
      }
    } finally {
      calloc.free(errOut);
      _closeCallback();
    }
  }

  @override
  Future<void> stop() async {
    final bindings = _bindings;
    final handle = _handle;
    _handle = 0;
    if (bindings != null && handle != 0) {
      bindings.stop(handle);
    }
    _closeCallback();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final bindings = _bindings;
    final handle = _handle;
    _handle = 0;
    if (bindings != null && handle != 0) {
      bindings.stop(handle);
    }
    _closeCallback();
    unawaited(_events.close());
  }

  void _onNativeEvent(int handle, Pointer<Utf8> jsonPtr) {
    final bindings = _bindings;
    if (jsonPtr == nullptr) return;
    String raw;
    try {
      raw = jsonPtr.toDartString();
    } finally {
      bindings?.freeString(jsonPtr);
    }

    if (_disposed || (handle != 0 && _handle != 0 && handle != _handle)) {
      return;
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final map = Map<String, dynamic>.from(decoded);
      final type = map['type']?.toString();
      switch (type) {
        case 'status':
          _events.add(
            TailscaleStatusRuntimeEvent(TailscaleStatus.fromNativeJson(map)),
          );
        case 'state_write':
          final key = map['key']?.toString();
          final value = map['valueBase64']?.toString();
          if (key != null && key.isNotEmpty && value != null) {
            _events.add(
              TailscaleStateWriteEvent(key: key, valueBase64: value),
            );
          }
        case 'state_clear':
          _events.add(const TailscaleStateClearEvent());
      }
    } catch (error) {
      DebugLogger.warning(
        'event-parse-failed',
        scope: 'tailscale/ffi',
        data: {'error': error.toString()},
      );
    }
  }

  void _closeCallback() {
    _eventCallback?.close();
    _eventCallback = null;
  }
}

final class _TailscaleNativeBindings {
  _TailscaleNativeBindings(DynamicLibrary lib)
    : start = lib.lookupFunction<_StartNative, _StartDart>('conduit_ts_start'),
      status = lib.lookupFunction<_StatusNative, _StatusDart>(
        'conduit_ts_status',
      ),
      logout = lib.lookupFunction<_LogoutNative, _LogoutDart>(
        'conduit_ts_logout',
      ),
      stop = lib.lookupFunction<_StopNative, _StopDart>('conduit_ts_stop'),
      freeString = lib.lookupFunction<_FreeStringNative, _FreeStringDart>(
        'conduit_ts_free_string',
      );

  final _StartDart start;
  final _StatusDart status;
  final _LogoutDart logout;
  final _StopDart stop;
  final _FreeStringDart freeString;

  static _TailscaleNativeBindings? tryLoad({String? libraryPath}) {
    final lib = _openLibrary(libraryPath: libraryPath);
    if (lib == null) return null;
    try {
      return _TailscaleNativeBindings(lib);
    } catch (_) {
      return null;
    }
  }

  static DynamicLibrary? _openLibrary({String? libraryPath}) {
    if (libraryPath != null && libraryPath.trim().isNotEmpty) {
      try {
        return DynamicLibrary.open(libraryPath.trim());
      } catch (_) {
        return null;
      }
    }

    if (Platform.isIOS) {
      final proc = DynamicLibrary.process();
      if (proc.providesSymbol('conduit_ts_start')) {
        return proc;
      }
      return null;
    }

    if (Platform.isAndroid) {
      try {
        return DynamicLibrary.open('libconduit_tailscale.so');
      } catch (_) {
        return null;
      }
    }

    for (final candidate in _desktopLibraryCandidates()) {
      if (!File(candidate).existsSync()) continue;
      try {
        return DynamicLibrary.open(candidate);
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  static List<String> _desktopLibraryCandidates() {
    final name = Platform.isWindows
        ? 'conduit_tailscale.dll'
        : Platform.isMacOS
        ? 'libconduit_tailscale.dylib'
        : 'libconduit_tailscale.so';

    final envPath = Platform.environment['CONDUIT_TAILSCALE_LIB']?.trim();
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final cwd = Directory.current.path;

    return <String>[
      if (envPath != null && envPath.isNotEmpty) envPath,
      // Bundled conduitd layout: Contents/Resources/conduitd/bin/../lib/
      p.normalize(p.join(exeDir, '..', 'lib', name)),
      p.join(exeDir, name),
      // Dev `dart build cli` layout: apps/daemon/build/cli/<target>/bundle/bin/
      p.normalize(p.join(exeDir, '..', '..', '..', '..', 'tailscale', name)),
      // Local dev build output from native/tailscale/build.sh macos
      p.join(cwd, 'apps', 'daemon', 'build', 'tailscale', name),
      p.join(cwd, 'build', 'tailscale', name),
    ];
  }
}
