import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_network_feed.dart';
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

typedef _CheckRouteNative = Int32 Function(
  Int64 handle,
  Int64 id,
  Pointer<Utf8> addr,
);
typedef _CheckRouteDart = int Function(int handle, int id, Pointer<Utf8> addr);

typedef _SetTailnetOnlyNative = Void Function(
  Int64 handle,
  Pointer<Utf8> hostsJson,
);
typedef _SetTailnetOnlyDart = void Function(
  int handle,
  Pointer<Utf8> hostsJson,
);

typedef _RebindNative = Int32 Function(Int64 handle);
typedef _RebindDart = int Function(int handle);

typedef _LogoutNative = Int32 Function(
  Int64 handle,
  Pointer<Pointer<Utf8>> errorOut,
);
typedef _LogoutDart = int Function(int handle, Pointer<Pointer<Utf8>> errorOut);

typedef _StopNative = Void Function(Int64 handle);
typedef _StopDart = void Function(int handle);

typedef _SetNetworksNative = Void Function(Pointer<Utf8> networksJson);
typedef _SetNetworksDart = void Function(Pointer<Utf8> networksJson);

typedef _FreeStringNative = Void Function(Pointer<Utf8> ptr);
typedef _FreeStringDart = void Function(Pointer<Utf8> ptr);

/// Native FFI implementation of [TailscaleRuntimePort] backed by
/// `libconduit_tailscale` (the in-repo Go `tsnet` library in `native/tailscale`).
final class FfiTailscaleRuntime implements TailscaleRuntimePort {
  /// [networks] is for Android, where only the app can read them; its library
  /// alone has the function that takes them.
  FfiTailscaleRuntime({String? libraryPath, Stream<String>? networks})
    : _bindings = _TailscaleNativeBindings.tryLoad(libraryPath: libraryPath) {
    final bindings = _bindings;
    if (bindings != null && networks != null) {
      _networkFeed = TailscaleNetworkFeed(networks, bindings.setNetworks);
    }
  }

  final _TailscaleNativeBindings? _bindings;
  TailscaleNetworkFeed? _networkFeed;
  final StreamController<TailscaleRuntimeEvent> _events =
      StreamController<TailscaleRuntimeEvent>.broadcast();

  NativeCallable<_EventCbNative>? _eventCallback;
  int _handle = 0;
  final Set<int> _stopping = {};
  Future<void>? _starting;
  bool _disposed = false;

  Map<String, bool>? _tailnetOnlyHosts;
  final Map<int, Completer<TailscaleRouteAnswer>> _routeQuestions = {};
  int _nextRouteQuestion = 0;

  /// The node answers within five seconds; one that is stopped, never.
  static const _routeAnswerWait = Duration(seconds: 6);

  @override
  bool get isAvailable => _bindings != null;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  @override
  Future<void> start(TailscaleStartParams params) async {
    if (_disposed) return;
    final bindings = _bindings;
    if (bindings == null) {
      throw StateError(
        'Embedded Tailscale library is not bundled in this build.',
      );
    }

    await stop();
    if (_disposed) return;
    // A stop that comes in while the node starts waits for it, so it never
    // closes the callback the new node is about to be handed.
    final starting = _start(bindings, params);
    _starting = starting;
    try {
      await starting;
    } finally {
      if (identical(_starting, starting)) _starting = null;
    }
  }

  Future<void> _start(
    _TailscaleNativeBindings bindings,
    TailscaleStartParams params,
  ) async {
    await _networkFeed?.open();
    if (_disposed) {
      _networkFeed?.close();
      return;
    }
    _eventCallback = NativeCallable<_EventCbNative>.listener(_onNativeEvent);

    final configPayload = jsonEncode(<String, Object?>{
      'hostname': params.hostname,
      'controlUrl': params.controlUrl,
      'authKey': params.authKey,
      'cacheDir': params.cacheDir,
      'initialState': params.initialState,
    });

    final addresses = bindings.addresses;
    final callbackAddress = _eventCallback!.nativeFunction.address;
    final (:handle, :error) = await _startOffIsolate(
      addresses,
      configPayload,
      callbackAddress,
    );
    if (handle == 0) {
      _closeCallback();
      _networkFeed?.close();
      throw StateError(error ?? 'Failed to start Tailscale node.');
    }
    _handle = handle;
    bindings.setTailnetOnly(handle, _tailnetOnlyHosts);
    _networkFeed?.resend();
  }

  @override
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async {
    final bindings = _bindings;
    final handle = _handle;
    if (bindings == null || handle == 0) return TailscaleRouteAnswer.unknown;
    final id = ++_nextRouteQuestion;
    final answer = _routeQuestions[id] = Completer<TailscaleRouteAnswer>();
    try {
      final address = host.contains(':') ? '[$host]:$port' : '$host:$port';
      if (!bindings.checkRoute(handle, id, address)) {
        return TailscaleRouteAnswer.unknown;
      }
      return await answer.future.timeout(
        _routeAnswerWait,
        onTimeout: () => TailscaleRouteAnswer.unknown,
      );
    } finally {
      _routeQuestions.remove(id);
    }
  }

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {
    _tailnetOnlyHosts = hosts;
    if (_handle != 0) _bindings?.setTailnetOnly(_handle, hosts);
  }

  @override
  void rebind() {
    if (_handle != 0) _bindings?.rebind(_handle);
  }

  @override
  Future<TailscaleStatus?> refreshStatus() async {
    final bindings = _bindings;
    final handle = _handle;
    if (bindings == null || handle == 0) return null;

    final addresses = bindings.addresses;
    final raw = await _statusOffIsolate(addresses, handle);
    if (raw == null) return null;
    final decoded = jsonDecode(raw);
    if (decoded is Map) {
      return TailscaleStatus.fromNativeJson(Map<String, dynamic>.from(decoded));
    }
    return null;
  }

  @override
  Future<void> logout() async {
    // No await when nothing is starting: what this stops is read now, never
    // after a later start has handed the node its callback.
    final starting = _starting;
    if (starting != null) await starting.catchError((Object _) {});
    _networkFeed?.close();
    final bindings = _bindings;
    final handle = _handle;
    _handle = 0;
    // Taken now, so a stop or dispose meanwhile finds nothing to close.
    final callback = _eventCallback;
    _eventCallback = null;
    if (bindings == null || handle == 0) {
      callback?.close();
      return;
    }

    final addresses = bindings.addresses;
    final String? error;
    try {
      error = await _logoutOffIsolate(addresses, handle);
    } finally {
      // Only now: the node calls back until conduit_ts_logout returns.
      callback?.close();
    }
    if (error != null) throw StateError(error);
  }

  @override
  Future<void> stop() async {
    // No await when nothing is starting: what this stops is read now, never
    // after a later start has handed the node its callback.
    final starting = _starting;
    if (starting != null) await starting.catchError((Object _) {});
    _networkFeed?.close();
    final bindings = _bindings;
    final handle = _handle;
    _handle = 0;
    final callback = _eventCallback;
    _eventCallback = null;
    if (bindings != null && handle != 0) {
      final addresses = bindings.addresses;
      _stopping.add(handle);
      // Only then close: the node calls back until conduit_ts_stop returns.
      await _stopOffIsolate(addresses, handle);
      _stopping.remove(handle);
    }
    callback?.close();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(stop());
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
        // A node that takes long to stop says nothing of the one after it.
        case 'status' when !_stopping.contains(handle):
          _events.add(
            TailscaleStatusRuntimeEvent(TailscaleStatus.fromNativeJson(map)),
          );
        case 'route':
          _routeQuestions[map['id']]?.complete(
            TailscaleRouteAnswer.values.asNameMap()[map['route']] ??
                TailscaleRouteAnswer.unknown,
          );
        case 'rebound':
          _events.add(
            TailscaleReboundEvent(
              reason: '${map['reason']}',
              done: map['done'] == true,
              took: Duration(milliseconds: (map['ms'] as num?)?.toInt() ?? 0),
            ),
          );
        case 'state_write':
          final key = map['key']?.toString();
          final value = map['valueBase64']?.toString();
          if (key != null && key.isNotEmpty && value != null) {
            _events.add(TailscaleStateWriteEvent(key: key, valueBase64: value));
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

/// Where the library's functions are, as plain numbers a helper isolate can
/// be given: a call into the node can wait on the network (logout up to 10 s,
/// stop while the proxy drains), so none runs on the caller's isolate.
typedef _NativeAddresses = ({
  int start,
  int status,
  int logout,
  int stop,
  int freeString,
});

// Each call into the node runs on a helper isolate. These are synchronous
// and top-level so the closure sent there holds only their arguments: one
// made inside the runtime's async methods would carry its callback along,
// which cannot be sent.
Future<({int handle, String? error})> _startOffIsolate(
  _NativeAddresses at,
  String configPayload,
  int callbackAddress,
) => Isolate.run(() => _startNative(at, configPayload, callbackAddress));

Future<String?> _statusOffIsolate(_NativeAddresses at, int handle) =>
    Isolate.run(() => _statusNative(at, handle));

Future<String?> _logoutOffIsolate(_NativeAddresses at, int handle) =>
    Isolate.run(() => _logoutNative(at, handle));

Future<void> _stopOffIsolate(_NativeAddresses at, int handle) =>
    Isolate.run(() => _stopNative(at, handle));

({int handle, String? error}) _startNative(
  _NativeAddresses at,
  String configPayload,
  int callbackAddress,
) {
  final start = Pointer<NativeFunction<_StartNative>>.fromAddress(at.start)
      .asFunction<_StartDart>();
  final configPtr = configPayload.toNativeUtf8();
  final errOut = calloc<Pointer<Utf8>>()..value = nullptr;
  try {
    final handle = start(
      configPtr,
      Pointer<NativeFunction<_EventCbNative>>.fromAddress(callbackAddress),
      errOut,
    );
    return (handle: handle, error: _takeString(at, errOut.value));
  } finally {
    calloc.free(configPtr);
    calloc.free(errOut);
  }
}

String? _statusNative(_NativeAddresses at, int handle) {
  final status = Pointer<NativeFunction<_StatusNative>>.fromAddress(at.status)
      .asFunction<_StatusDart>();
  final raw = status(handle);
  return _takeString(at, raw);
}

String? _logoutNative(_NativeAddresses at, int handle) {
  final logout = Pointer<NativeFunction<_LogoutNative>>.fromAddress(at.logout)
      .asFunction<_LogoutDart>();
  final errOut = calloc<Pointer<Utf8>>()..value = nullptr;
  try {
    final code = logout(handle, errOut);
    final message = _takeString(at, errOut.value);
    if (code == 0) return null;
    return message ?? 'Failed to sign out of Tailscale.';
  } finally {
    calloc.free(errOut);
  }
}

void _stopNative(_NativeAddresses at, int handle) {
  Pointer<NativeFunction<_StopNative>>.fromAddress(at.stop)
      .asFunction<_StopDart>()(handle);
}

/// Reads and frees a string the library allocated.
String? _takeString(_NativeAddresses at, Pointer<Utf8> ptr) {
  if (ptr == nullptr) return null;
  try {
    return ptr.toDartString();
  } finally {
    Pointer<NativeFunction<_FreeStringNative>>.fromAddress(at.freeString)
        .asFunction<_FreeStringDart>()(ptr);
  }
}

final class _TailscaleNativeBindings {
  _TailscaleNativeBindings(DynamicLibrary lib)
    : _lib = lib,
      addresses = (
        start: lib
            .lookup<NativeFunction<_StartNative>>('conduit_ts_start')
            .address,
        status: lib
            .lookup<NativeFunction<_StatusNative>>('conduit_ts_status')
            .address,
        logout: lib
            .lookup<NativeFunction<_LogoutNative>>('conduit_ts_logout')
            .address,
        stop: lib
            .lookup<NativeFunction<_StopNative>>('conduit_ts_stop')
            .address,
        freeString: lib
            .lookup<NativeFunction<_FreeStringNative>>('conduit_ts_free_string')
            .address,
      ),
      freeString = lib.lookupFunction<_FreeStringNative, _FreeStringDart>(
        'conduit_ts_free_string',
      ),
      _checkRoute = lib.lookupFunction<_CheckRouteNative, _CheckRouteDart>(
        'conduit_ts_check_route',
      ),
      _setTailnetOnly = lib
          .lookupFunction<_SetTailnetOnlyNative, _SetTailnetOnlyDart>(
            'conduit_ts_set_tailnet_only',
          ),
      _rebind = lib.lookupFunction<_RebindNative, _RebindDart>(
        'conduit_ts_rebind',
      );

  final DynamicLibrary _lib;
  final _NativeAddresses addresses;
  final _FreeStringDart freeString;
  late final _setNetworks = _lib
      .lookupFunction<_SetNetworksNative, _SetNetworksDart>(
        'conduit_ts_set_networks',
      );

  // Looked up at once: an older library, whose proxy may reach a server set
  // to Always over the ordinary network, is no library at all.
  final _CheckRouteDart _checkRoute;
  final _SetTailnetOnlyDart _setTailnetOnly;
  final _RebindDart _rebind;

  /// Runs on the caller's isolate: the answer comes as an event. False when
  /// there is no such node.
  bool checkRoute(int handle, int id, String address) {
    final addr = address.toNativeUtf8();
    try {
      return _checkRoute(handle, id, addr) != 0;
    } finally {
      calloc.free(addr);
    }
  }

  /// Runs on the caller's isolate: it waits for nothing.
  void setTailnetOnly(int handle, Map<String, bool>? hosts) {
    final json = jsonEncode(hosts).toNativeUtf8();
    try {
      _setTailnetOnly(handle, json);
    } finally {
      calloc.free(json);
    }
  }

  /// Runs on the caller's isolate: the node does it on a thread of its own, and
  /// tells of it as an event.
  void rebind(int handle) => _rebind(handle);

  /// Runs on the caller's isolate: it stores the list and returns.
  void setNetworks(String networks) {
    final json = networks.toNativeUtf8();
    try {
      _setNetworks(json);
    } finally {
      calloc.free(json);
    }
  }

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
