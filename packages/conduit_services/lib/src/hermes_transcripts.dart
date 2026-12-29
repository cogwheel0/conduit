import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show HermesTranscriptPagingState;
import 'package:conduit_core/models/chat_message.dart';

import 'hermes_connection.dart';

/// What is kept here of one session's transcript. Hermes is where it is
/// stored; this is what the windows are shown between reads.
final class HermesTranscript {
  /// Read from Hermes once, then kept as turns add to them.
  List<ChatMessage>? messages;

  /// The messages dropped since ([HermesTranscripts] keeps them for another
  /// connection's chat too): the next read takes their ids.
  List<ChatMessage>? previous;

  /// The last read, whose ids a tool step's rows keep.
  List<ChatMessage>? lastRead;

  /// Tail-first paging (Desktop Gateway sessions and Bot Chats).
  HermesTranscriptPagingState? paging;

  /// Whether the session may have moved under [paging] since it was read: a
  /// settled turn, an undo or a restore that no read followed, as when the
  /// chat stays open. Its next older page starts from the window read again.
  bool pagingMoved = false;

  /// Its connection is another client's now: the next read is Hermes's own.
  void outdated() {
    previous = messages ?? previous;
    messages = null;
    paging = null;
    pagingMoved = false;
  }

  /// Its connection's name while that was saved, for once it is gone.
  String? connectionName;

  /// The chat's header, as its connection's list had it.
  String title = '';
  Map<String, Object> metadata = const <String, Object>{};
}

/// A chat of another connection than the one in use, as it was last here.
typedef HermesChatElsewhere = ({
  String connection,
  String? connectionName,
  List<ChatMessage> messages,
  String title,
  Map<String, Object> metadata,
});

/// The transcripts kept, each filed under the connection it is of: two
/// gateways can number their sessions alike.
///
/// A window goes on showing a chat after the connection changed, however often,
/// and only its own could read it again. So those of the others stay, which is
/// also how it is known whose a chat is.
final class HermesTranscripts {
  HermesTranscripts(this._connection) : _inUse = _connection.identity ?? '';

  final HermesConnectionKey _connection;
  final Map<(String, String), HermesTranscript> _kept =
      <(String, String), HermesTranscript>{};

  /// By session, the connections it was met on, the last one last. Unlike a
  /// transcript this isn't dropped: a window can show a chat for longer.
  final _metOn = <String, Set<String>>{};

  /// The connection [sessionId] is on, by its identity; null for the one in use, or
  /// where that isn't known.
  String? ownerOf(String sessionId) {
    final met = _metOn[sessionId];
    return met == null || met.any(_connection.isInUse) ? null : met.last;
  }

  /// The connection in use when it last changed.
  String _inUse;

  /// Under what [connection]'s are filed, null for the connection in use.
  String _of(String? connection) =>
      connection == null || _connection.isInUse(connection)
      ? _connection.identity ?? ''
      : connection;

  /// [sessionId]'s on [connection], by its identity; null for the one in use.
  HermesTranscript? find(String sessionId, {String? connection}) =>
      _kept[(_of(connection), sessionId)];

  /// [find], begun when there is none.
  HermesTranscript keep(String sessionId, {String? connection}) {
    final owner = _of(connection);
    if (owner.isNotEmpty) {
      (_metOn[sessionId] ??= {})
        ..remove(owner)
        ..add(owner);
    }
    return _kept.putIfAbsent((owner, sessionId), HermesTranscript.new)
      ..connectionName ??= _connection.nameOf(connection);
  }

  /// The saved connections changed: one may have another name now.
  void connectionsSaved() {
    for (final MapEntry(key: (owner, _), :value) in _kept.entries) {
      if (_connection.nameOf(owner) case final name?) {
        value.connectionName = name;
      }
    }
  }

  /// Drops the connection in use's [sessionId].
  void remove(String sessionId) => _kept.remove((_of(null), sessionId));

  /// Another connection that has [sessionId], where the one in use is not
  /// known to: of several, the one used last. Null when there is none.
  ({String connection, HermesTranscript transcript})? elsewhere(
    String sessionId,
  ) {
    if (find(sessionId) != null) return null;
    // What is of the connection in use is filed last ([connectionChanged]).
    for (final MapEntry(key: (owner, id), :value)
        in _kept.entries.toList().reversed) {
      if (id == sessionId && !_connection.isInUse(owner)) {
        return (connection: owner, transcript: value);
      }
    }
    return null;
  }

  /// The connection changed, or its client or the account's server did.
  void connectionChanged() {
    final now = _of(null);
    // Back from another one: its server is asked for them.
    if (!_connection.isInUse(_inUse)) {
      _kept.removeWhere((key, _) => _connection.isInUse(key.$1));
    }
    _inUse = now;
    // Its own are read again, and filed as it is named now: a renewed
    // credential renames it. Until then they are what a switch leaves behind.
    for (final MapEntry(key: (owner, id), :value) in [..._kept.entries]) {
      if (owner != now && !_connection.isInUse(owner)) continue;
      _kept.remove((owner, id));
      _kept[(now, id)] = value..outdated();
    }
  }
}
