import 'dart:async';
import 'dart:convert';

import 'package:synchronized/synchronized.dart';

import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The saved LibreChat accounts, in secure storage under
/// `librechat_registry_v1`. Their sessions sit beside it, one entry per
/// account, by the name its account gives
/// (`librechat_session_v1:<LibreChatAccount.sessionId>`).
final class LibreChatRegistryStore {
  LibreChatRegistryStore(this._store);

  final SecureKeyValueStore _store;
  final Lock _lock = Lock();

  static const String key = 'librechat_registry_v1';

  Future<LibreChatRegistry> read() => _lock.synchronized(_read);

  Future<LibreChatRegistry> _read() async {
    final raw = await SavedServersAlwaysMarker.reading(
      SavedServerList.libreChat,
      () => _store.read(key: key),
    );
    if (raw == null || raw.isEmpty) return const LibreChatRegistry();
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      DebugLogger.warning('registry-unreadable', scope: 'librechat/registry');
      return SavedServersAlwaysMarker.markReadInPart(
        LibreChatRegistry(accounts: List.unmodifiable(const [])),
      );
    }
    final registry = LibreChatRegistry.fromJson(decoded);
    final accounts = decoded is Map ? decoded['accounts'] : null;
    final whole =
        decoded is Map &&
        decoded['version'] == LibreChatRegistry.version &&
        accounts is List &&
        accounts.length == registry.accounts.length;
    if (whole) return registry;
    // A new object: the mark must not reach the shared empty registry.
    return SavedServersAlwaysMarker.markReadInPart(
      LibreChatRegistry(
        accounts: registry.accounts,
        unread: registry.unread,
        activeId: registry.activeId,
      ),
      alwaysUrls: SavedServersAlwaysMarker.alwaysUrlsIn(raw),
    );
  }

  /// Applies [change] to the saved registry and saves the result, one change
  /// at a time. A null result is a change refused: nothing is written, so an
  /// account that could not be read stays saved. One that only removes
  /// accounts is saved even when the Always marker cannot be raised: a
  /// sign-out has cleared the session by then, and must not leave the account
  /// behind.
  Future<LibreChatRegistry> update(
    LibreChatRegistry? Function(LibreChatRegistry current) change,
  ) => _lock.synchronized(() async {
    final current = await _read();
    final next = change(current);
    if (next == null) return current;
    final raw = jsonEncode(next.toJson());
    await SavedServersAlwaysMarker.storing(
      SavedServerList.libreChat,
      raw,
      () => _store.write(key: key, value: raw),
      standing: () => _store.read(key: key),
      evenIfMarkerFails: _onlyRemoves(current, next),
    );
    return next.unread.isEmpty
        ? next
        : SavedServersAlwaysMarker.markReadInPart(
            next,
            alwaysUrls: SavedServersAlwaysMarker.alwaysUrlsIn(raw),
          );
  });

  /// Whether [next] is [current] with accounts gone and no server changed.
  static bool _onlyRemoves(LibreChatRegistry current, LibreChatRegistry next) =>
      next.accounts.length + next.unread.length <
          current.accounts.length + current.unread.length &&
      next.accounts.every(
        (account) => current.byId(account.id)?.server == account.server,
      );

  /// The store of the session named [sessionId]
  /// ([LibreChatAccount.sessionId]).
  LibreChatSessionStore sessionStore(String sessionId) {
    _handedOut.add(sessionId);
    return _GatedSessionStore(
      SecureLibreChatSessionStore(_store, sessionId),
      this,
      sessionId,
      _retired[sessionId] ?? 0,
    );
  }

  /// The sessions a store was handed out for in this run.
  final Set<String> _handedOut = <String>{};

  /// How many times each session's stores were retired in this run. A store
  /// handed out before one of them writes nothing after it.
  final Map<String, int> _retired = <String, int>{};

  /// Before the session named [sessionId] is ended or replaced: refuses
  /// writes and clears from every store handed out for it so far -- a session
  /// switched away from can still be saving a renewal or a cookie, or ending
  /// -- and waits for those already under way, so none lands after this. A
  /// store asked for after this works as usual.
  Future<void> retireSessionStores(String sessionId) async {
    _retired[sessionId] = (_retired[sessionId] ?? 0) + 1;
    await Future.wait([..._sessionWrites, ..._sessionClears]);
  }

  /// Deletes the session that [account] no longer names, or never did
  /// ([LibreChatAccount.otherSessionId]): what a move that ended halfway
  /// leaves. Not one that is in use in this run. Best effort: the next start
  /// tries again.
  Future<void> clearUnnamedSession(LibreChatAccount account) async {
    final sessionId = account.otherSessionId;
    final session = SecureLibreChatSessionStore(_store, sessionId);
    try {
      if (!await session.isStored() || _handedOut.contains(sessionId)) return;
      final clear = session.clear();
      _track(_sessionClears, clear);
      await clear;
    } catch (error) {
      DebugLogger.warning(
        'unnamed-session-clear-failed',
        scope: 'librechat/registry',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }

  bool _sessionWritesBlocked = false;

  /// Session writes under way, which a block or a retirement waits for.
  final Set<Future<void>> _sessionWrites = <Future<void>>{};

  /// Session clears under way, which a retirement waits for. A full
  /// sign-out deletes every session itself, and does not wait on them.
  final Set<Future<void>> _sessionClears = <Future<void>>{};

  static void _track(Set<Future<void>> changes, Future<void> change) {
    final settled = change.then<void>((_) {}, onError: (Object _) {});
    changes.add(settled);
    unawaited(settled.whenComplete(() => changes.remove(settled)));
  }

  /// Full sign-outs begun in this run. A save that waited across one would
  /// put back what it cleared.
  int get clears => _clears;
  int _clears = 0;

  /// Before a full sign-out clears storage: refuses every session write from
  /// now on and waits for those already saving, so none lands after the
  /// clear -- a sign-in finishing, or a live session saving a renewal.
  Future<void> blockSessionWrites() async {
    _sessionWritesBlocked = true;
    _clears++;
    await Future.wait(_sessionWrites.toList(growable: false));
  }

  /// The clear is over or did not happen: sessions save again.
  void allowSessionWrites() => _sessionWritesBlocked = false;

  /// Removes the registry and every LibreChat session, including any left
  /// behind by an account no longer in the registry. The registry goes even
  /// when none is found, so its Always marker is lowered: signing out is a
  /// way out of the hold a lost registry leaves.
  Future<void> deleteAll() => _lock.synchronized(() async {
    final all = await _store.readAll();
    for (final entry in all.keys) {
      if (entry.startsWith(SecureLibreChatSessionStore.keyPrefix)) {
        await _store.delete(key: entry);
      }
    }
    await SavedServersAlwaysMarker.removing(
      SavedServerList.libreChat,
      () => _store.delete(key: key),
    );
  });
}

/// Session writes that [LibreChatRegistryStore.blockSessionWrites] can stop
/// and wait for.
final class _GatedSessionStore implements LibreChatSessionStore {
  _GatedSessionStore(
    this._inner,
    this._owner,
    this._sessionId,
    this._retired,
  );

  final LibreChatSessionStore _inner;
  final LibreChatRegistryStore _owner;
  final String _sessionId;

  /// How often the session's stores were retired when this one was handed out.
  final int _retired;

  @override
  Future<LibreChatSession?> read() => _inner.read();

  @override
  Future<void> write(LibreChatSession session) {
    if (_owner._sessionWritesBlocked) {
      return Future.error(StateError('LibreChat accounts are being cleared.'));
    }
    if ((_owner._retired[_sessionId] ?? 0) != _retired) {
      return Future.error(StateError('This LibreChat account signed out.'));
    }
    final write = _inner.write(session);
    LibreChatRegistryStore._track(_owner._sessionWrites, write);
    return write;
  }

  /// Does nothing once the account was signed out or signed in to again
  /// since this store was handed out: a session that was replaced, ending,
  /// must not take its successor with it.
  @override
  Future<void> clear() {
    if ((_owner._retired[_sessionId] ?? 0) != _retired) {
      return Future<void>.value();
    }
    final clear = _inner.clear();
    LibreChatRegistryStore._track(_owner._sessionClears, clear);
    return clear;
  }
}
