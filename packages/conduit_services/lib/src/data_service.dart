import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/database/daos/chats_dao.dart'
    show ServerChatBulkScope;
import 'package:conduit_core/features/chat/providers/chat_data_session.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backup.dart';
import 'package:conduit_core/features/chat/services/chat_data_controls.dart';
import 'package:conduit_core/models/socket_health.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'account_scope.dart';
import 'event_bus.dart';

/// `data.*`: Chat Data Controls over core's `ChatDataControlsService` (the
/// whole library's export and import, and the account-wide archive,
/// unarchive, unshare and delete), and the realtime socket's health for
/// Settings › Data & Connection.
///
/// Each window acts only on the account and local work its summary showed.
final class DataService {
  DataService(
    this._container, {
    EventBus? events,
    this.files = const ChatDataFiles(),
  }) : _events = events {
    if (events != null) {
      _socket = _container.listen<SocketService?>(
        socketServiceProvider,
        (_, next) => _follow(next),
        fireImmediately: true,
      );
    }
  }

  final ProviderContainer _container;
  final ChatDataFiles files;
  final EventBus? _events;
  StreamSubscription<SocketHealth>? _health;
  ProviderSubscription<SocketService?>? _socket;

  /// No file selection, preview or delete confirmation crosses windows.
  final _shown = Map<Object, _Shown>.identity();

  /// Callers whose summary an account switch took away, until they are
  /// shown another: what they ask is refused as the account's change.
  final _switchedAway = Set<Object>.identity();
  ProviderSubscription<int>? _switches;

  /// The key for a caller that names no window (one window, or a test).
  static final Object _anyCaller = Object();

  static const Uuid _uuid = Uuid();

  void _follow(SocketService? service) {
    unawaited(_health?.cancel());
    _health = null;
    _events?.emit(ConduitEventSpecs.socketHealth, null);
    if (service == null) return;
    _health = service.healthStream.listen(
      (_) => _events?.emit(ConduitEventSpecs.socketHealth, null),
    );
  }

  Future<void> dispose() async {
    _switches?.close();
    _shown.clear();
    _switchedAway.clear();
    _socket?.close();
    _socket = null;
    await _health?.cancel();
  }

  void forgetWindow(Object caller) {
    _shown.remove(caller);
    _switchedAway.remove(caller);
  }

  Future<ChatDataSummary> summary({Object? caller}) =>
      _load(caller ?? _anyCaller);

  Future<ChatDataSummary> sync({Object? caller}) async {
    final key = caller ?? _anyCaller;
    final shown = _shown[key];
    if (shown == null && caller != null ||
        shown != null && !shown.session.current) {
      throw _expired;
    }
    return _load(key, sync: true);
  }

  static const _expired = RpcError(
    code: ConduitErrorCodes.sessionExpired,
    args: {'reason': 'account'},
  );

  Future<ChatDataSummary> _load(Object key, {bool sync = false}) async {
    // Release even an abandoned preview as soon as its account leaves.
    _switches ??= _container.listen(accountSwitchCountProvider, (_, _) {
      _switchedAway.addAll(_shown.keys);
      _shown.clear();
    });
    // A refresh for the same account only updates the counts: an action in
    // flight and a preview not yet restored stay this caller's.
    final kept = _shown[key];
    final shown = kept != null && kept.session.current ? kept : _start(key);
    final session = shown.session;
    if (session.owner?.accountId == null) return const ChatDataSummary();
    try {
      if (sync) await session.sync();
      final scope = await session.scope();
      final canExport = await session.allowed('export');
      final canImport = await session.allowed('import');
      final canDelete = await session.allowed('delete');
      session.requireCurrent();
      shown.scope = scope;
      final confirmationId = _uuid.v4();
      shown.confirmationId = confirmationId;
      return ChatDataSummary(
        available: true,
        serverChats: scope.serverChats,
        localOnly: scope.localOnlyChatIds.length,
        unsent: scope.chatsWithUnsentWork,
        running: scope.runningResponses,
        canExport: canExport,
        canImport: canImport,
        canDelete: canDelete,
        confirmationId: confirmationId,
      );
    } on ChatDataControlsException catch (error) {
      if (error.failure == ChatDataControlsFailure.ownerChanged) throw _expired;
      rethrow;
    }
  }

  /// A new session for [key]; it ends when the caller closes, the account
  /// switches, or a later summary finds it no longer current.
  _Shown _start(Object key) {
    final account = AccountScope.capture(_container);
    late final _Shown shown;
    shown = _Shown(
      ChatDataSession(
        _container,
        files: files,
        stillCurrent: () => identical(_shown[key], shown) && account.isCurrent,
      ),
    );
    _switchedAway.remove(key);
    return _shown[key] = shown;
  }

  Future<DataActionResult> _act(
    Object? caller,
    Future<DataActionResult> Function(_Shown shown) action,
  ) async {
    final key = caller ?? _anyCaller;
    final shown = _shown[key];
    // The account changed since this caller asked for its summary: say so.
    // Holding none otherwise (none asked for, forgotten, or asked for while
    // signed out, which has no account to change): a plain failure.
    if (_switchedAway.contains(key) ||
        shown != null &&
            shown.session.owner != null &&
            !shown.session.current) {
      return const DataActionResult(failure: 'ownerChanged');
    }
    if (shown == null || shown.scope == null) {
      return const DataActionResult(failure: 'failed');
    }
    if (shown.busy) return const DataActionResult(failure: 'failed');
    shown.busy = true;
    try {
      final result = await action(shown);
      shown.session.requireCurrent();
      return result;
    } on ChatBackupException catch (error) {
      return shown.session.current
          ? DataActionResult(failure: error.failure.name, index: error.index)
          : const DataActionResult(failure: 'ownerChanged');
    } on ChatDataControlsException catch (error) {
      return DataActionResult(failure: error.failure.name);
    } on Object {
      return const DataActionResult(failure: 'failed');
    } finally {
      shown.busy = false;
    }
  }

  void _requireFileSupport(bool supported) {
    if (!supported) throw const RpcError(code: ConduitErrorCodes.unsupported);
  }

  Future<DataActionResult> export(
    DataExportRequest request, {
    Object? caller,
  }) async {
    _requireFileSupport(files.stage != null);
    return _act(
      caller,
      (shown) async =>
          DataActionResult(count: await shown.session.export(request.path)),
    );
  }

  Future<DataActionResult> previewImport(
    DataImportRequest request, {
    Object? caller,
  }) async {
    _requireFileSupport(files.read != null);
    return _act(caller, (shown) async {
      shown.preview = null;
      final preview = await shown.session.preview(request.path);
      shown.session.requireCurrent();
      shown.preview = (path: request.path, file: preview);
      return DataActionResult(count: preview.chats, messages: preview.messages);
    });
  }

  Future<DataActionResult> import(
    DataImportRequest request, {
    Object? caller,
  }) async {
    _requireFileSupport(files.read != null);
    return _act(caller, (shown) async {
      final pending = shown.preview;
      // Consume before sending. Replaying after an uncertain result could
      // otherwise create a second copy of every chat.
      shown.preview = null;
      if (pending == null || pending.path != request.path) {
        return const DataActionResult(failure: 'failed');
      }
      final result = await shown.session.restore(pending.file);
      return DataActionResult(
        count: result.imported,
        stored: result.stored,
        messages: pending.file.messages,
      );
    });
  }

  Future<DataActionResult> archiveAll({Object? caller}) =>
      _bulk(caller, ChatBulkChange.archive);
  Future<DataActionResult> unarchiveAll({Object? caller}) =>
      _bulk(caller, ChatBulkChange.unarchive);
  Future<DataActionResult> unshareAll({Object? caller}) =>
      _bulk(caller, ChatBulkChange.unshare);

  /// Acts only on this caller's latest summary, the one
  /// [DataDeleteAll.confirmationId] must name: any other id, or none with a
  /// discard, refuses (`failed`), so the person is asked again with what
  /// holds now. An older summary is never used: it would discard work a
  /// newer one did not show, or drop a device-only chat a newer one showed
  /// kept. Work that changed since refuses too (`pendingWork`), in core,
  /// before anything is sent.
  Future<DataActionResult> deleteAll(DataDeleteAll request, {Object? caller}) =>
      _act(caller, (shown) async {
        final id = request.confirmationId;
        final confirmed = id != null && id == shown.confirmationId;
        if (!confirmed && (id != null || request.discardUnsent)) {
          // Nothing moved: the summary is gone or another window's. Said
          // as a plain failure, not as a chat that changed.
          return const DataActionResult(failure: 'failed');
        }
        final gone = await shown.session.change(
          ChatBulkChange.delete,
          shown: shown.scope!,
          discardUnsent: request.discardUnsent,
        );
        return DataActionResult(
          count: gone.changed,
          deletedIds: gone.removedChatIds,
        );
      });

  Future<DataActionResult> _bulk(Object? caller, ChatBulkChange change) => _act(
    caller,
    (shown) async => DataActionResult(
      count: (await shown.session.change(change, shown: shown.scope!)).changed,
    ),
  );

  /// Live Updates › Retry: asks the realtime socket to connect now, as the
  /// phone's button does (core's `ensureConnected`, which the socket's own
  /// reconnect schedule keeps calling too), then answers its health. A
  /// failed try is not an error: the health says it is still down.
  Future<ConnectionHealth> reconnect() async {
    final service = _container.read(socketServiceProvider);
    if (service != null) {
      try {
        await service.ensureConnected(timeout: _reconnectWait);
      } on Object catch (_) {
        // The health below says how it went.
      }
    }
    return connection();
  }

  static const Duration _reconnectWait = Duration(seconds: 6);

  ConnectionHealth connection() {
    final service = _container.read(socketServiceProvider);
    final transports = _container.read(socketTransportOptionsProvider);
    if (service == null) {
      return ConnectionHealth(
        allowPolling: transports.allowPolling,
        allowWebsocket: transports.allowWebsocketOnly,
      );
    }
    final health = service.currentHealth;
    return ConnectionHealth(
      available: health.isConnected || health.tried,
      connected: health.isConnected,
      transport: switch (health.transport) {
        'websocket' || 'polling' => health.transport,
        _ => 'unknown',
      },
      latencyMs: health.hasLatencyInfo ? health.latencyMs : null,
      quality: health.quality,
      lastHeartbeatMs: health.lastHeartbeat?.millisecondsSinceEpoch,
      reconnects: health.reconnectCount,
      allowPolling: transports.allowPolling,
      allowWebsocket: transports.allowWebsocketOnly,
    );
  }
}

final class _Shown {
  _Shown(this.session);
  final ChatDataSession session;
  ServerChatBulkScope? scope;

  /// Names [scope], the latest summary shown: the only one a Delete All
  /// may act on.
  String? confirmationId;
  ({String path, ChatImportPreview file})? preview;
  bool busy = false;
}

/// The desktop's native picker yields paths in the daemon's filesystem.
final localChatDataFiles = ChatDataFiles(
  stage: (path) => BackupFileSink(File(path)),
  read: (path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw const ChatBackupException(ChatBackupFailure.notJson);
    }
    if (await file.length() > kMaxChatImportBytes) {
      throw const ChatBackupException(ChatBackupFailure.fileTooLarge);
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in file.openRead()) {
      if (bytes.length + chunk.length > kMaxChatImportBytes) {
        throw const ChatBackupException(ChatBackupFailure.fileTooLarge);
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  },
);

/// A library backup written beside its destination and moved into place by
/// [publish], once the export has passed every check, so a cut-off or
/// stopped export never leaves a file that looks complete, and never
/// replaces the one that was there.
final class BackupFileSink implements ChatBackupDestination {
  BackupFileSink(this._target)
    : _partial = File('${_target.path}.partial-${pid}_${_seq++}');

  static int _seq = 0;
  final File _target;
  final File _partial;
  IOSink? _out;

  @override
  Future<void> write(String text) async {
    (_out ??= _partial.openWrite()).write(text);
  }

  /// Finishes writing. Core checks once more after this; the file is
  /// handed over only by [publish].
  @override
  Future<void> commit() async {
    final out = _out ??= _partial.openWrite();
    await out.flush();
    await out.close();
    _out = null;
  }

  @override
  Future<void> abort() async {
    final out = _out;
    _out = null;
    if (out != null) {
      try {
        await out.close();
      } on Object {
        // Already closed.
      }
    }
    if (_partial.existsSync()) await _partial.delete();
  }

  /// Moves the committed backup into place.
  @override
  void publish() {
    _partial.renameSync(_target.path);
  }
}
