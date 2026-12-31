import 'dart:async';

import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart' show ApiService;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/sync_api_client.dart' show SyncApiClient;
import 'package:conduit_core/sync/sync_entity_adapter.dart' show decodeOutboxPayload;

/// The messages going out to one server now. The sync starts no read of its own
/// before them: where a server answers one request after another, each request of a
/// message would wait behind the chats that the sync reads.
final class SendsAhead {
  /// The longest the sync waits, however many messages go out meanwhile and
  /// whatever becomes of them.
  static const Duration limit = Duration(seconds: 10);

  final _going = <GoingMessage>{};
  Completer<void>? _none;
  Timer? _enough;

  bool get isEmpty => _going.isEmpty;

  /// A message is on its way, until [GoingMessage.end] or the server's answer.
  GoingMessage begin() {
    final message = GoingMessage._(this);
    _going.add(message);
    return message;
  }

  /// The server has taken or refused the request for [answers], or can't be reached.
  void answered(Iterable<String> answers) {
    for (final message in [..._going]) {
      if (answers.any(message._answers.contains)) message.end();
    }
  }

  /// What is to be sent of chat [chatId] waits for something else.
  void waits(String? chatId) {
    for (final message in [..._going]) {
      if (chatId != null && message._chatId == chatId) message.end();
    }
  }

  /// For the sync, before each read.
  Future<void> letThemPass() {
    if (_going.isEmpty) return Future.value();
    _enough ??= Timer(limit, _over);
    return (_none ??= Completer<void>()).future;
  }

  void _over() {
    _going.clear();
    _enough?.cancel();
    _enough = null;
    _none?.complete();
    _none = null;
  }
}

/// One message of [SendsAhead].
final class GoingMessage {
  GoingMessage._(this._all);

  final SendsAhead _all;
  String? _chatId;
  var _answers = const <String>{};

  bool get _isBeingSent => _chatId == null && _all._going.contains(this);

  /// It is stored in chat [chatId], and [answers] are asked for by the outbox. It is
  /// over where none is to be asked for.
  void stored(String chatId, Set<String> answers) {
    if (answers.isEmpty) return end();
    _chatId = chatId;
    _answers = answers;
  }

  /// [answers] are asked for by the send itself.
  void asksFor(Set<String> answers) => _answers = answers;

  /// The send is over: a message that is stored goes on without it.
  void leave() {
    if (_chatId == null) end();
  }

  void end() {
    if (_all._going.remove(this) && _all._going.isEmpty) _all._over();
  }
}

/// A client whose server messages are sent to beside what the sync reads.
abstract interface class KnowsSends {
  SendsAhead get sendsAhead;

  /// This one for the sync's own reads, each of which lets the messages pass that go
  /// out then. Not for what a message or an opened chat needs: it would wait for
  /// itself.
  SyncApiClient afterSends();

  /// Once the messages that go out now have passed, where this one's reads let them:
  /// a client whose reads don't.
  Future<SyncApiClient> sendsPassed();
}

/// [client] for the sync's own reads ([KnowsSends.afterSends]).
SyncApiClient? forSync(SyncApiClient? client) => switch (client) {
  final KnowsSends known => known.afterSends(),
  _ => client,
};

/// [client] for a read under a lock, to be had before the lock is taken: whoever
/// wants the lock, a person's edit among them, must not wait for somebody's message.
Future<SyncApiClient> forLocked(SyncApiClient client) => switch (client) {
  final KnowsSends known => known.sendsPassed(),
  _ => Future.value(client),
};

/// The messages that go to the server of [client], if it knows of any.
SendsAhead? sendsAheadOf(Object? client) =>
    client is KnowsSends ? client.sendsAhead : null;

/// Runs [send] as a message that the sync lets pass, from its press on; a send within
/// another is the same message. One that can't go out now holds up nothing: [send] gets
/// null.
Future<T> goingAhead<T>(
  dynamic ref,
  Future<T> Function(GoingMessage? message) send,
) async {
  // Not what was started from an earlier message, which is another one.
  if (Zone.current[_goingKey] case final GoingMessage message?
      when message._isBeingSent) {
    return send(message);
  }
  final message = _sendsNow(ref)?.begin();
  if (message == null) return send(null);
  try {
    return await runZoned(
      () => send(message),
      zoneValues: {_goingKey: message},
    );
  } finally {
    message.leave();
  }
}

/// Those of the account's server, where a message can go out now.
SendsAhead? _sendsNow(dynamic ref) {
  try {
    return ref.read(isOnlineProvider) as bool &&
            ref.read(proxySignInNeededProvider) == null
        ? (ref.read(apiServiceProvider) as ApiService?)?.sendsAhead
        : null;
  } on Object {
    // Not known: the message goes out all the same, beside the sync's reads.
    return null;
  }
}

final _goingKey = Object();

/// [op] was tried: the message it belongs to goes no further now, unless it is done
/// and the request for the answer is still to come.
Future<void> sendTried(AppDatabase db, Object client, OutboxOp op) async {
  final sends = sendsAheadOf(client);
  if (sends == null || sends.isEmpty) return;
  if (op.kind == OutboxKind.requestCompletion.name) {
    final payload = decodeOutboxPayload(op.payload);
    sends.answered([
      RequestCompletionPayload.fromJson(payload).assistantMessageId,
    ]);
  } else if (await db.outboxDao.opBySeq(op.seq) != null) {
    sends.waits(op.chatId);
  }
}
