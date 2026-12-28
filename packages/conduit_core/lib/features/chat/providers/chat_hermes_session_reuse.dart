part of 'chat_providers.dart';

/// A turn a temporary chat had in its Hermes session.
typedef _TemporaryHermesTurn = ({
  String questionId,
  String question,
  String answerId,
});

typedef _TemporaryHermesSession = ({
  String sessionId,

  /// Which connection and profile it is on ([hermesConnectionIdentity]), and as
  /// whom ([kHermesConnectionIdentityMetadataKey]).
  String connection,
  String principal,
  List<_TemporaryHermesTurn> turns,
});

/// Where a temporary chat goes on in its session: at its end, or before the row
/// [cutBefore], as its last one was [seenThrough], with [turns] left of it.
typedef _TemporaryHermesPlace = ({
  String sessionId,
  List<_TemporaryHermesTurn> turns,
  int? cutBefore,
  int? seenThrough,
});

/// The Hermes session each temporary chat began, by the chat. An answer's own
/// metadata is no proof of one: it can be copied into another chat, or come from
/// a server. Kept in memory alone, for the [kept] chats last asked in: one asked
/// in again after that begins a session.
final class TemporaryHermesSessions {
  @visibleForTesting
  static const kept = 20;

  final _of = <String, _TemporaryHermesSession>{};

  void _put(String chat, _TemporaryHermesSession session) {
    _of
      ..remove(chat)
      ..[chat] = session;
    if (_of.length > kept) _of.remove(_of.keys.first);
  }

  /// Chat [from] goes on as [to].
  void moved(String from, String to) {
    if (_of.remove(from) case final session?) _put(to, session);
  }
}

/// Forgotten with the sign-in they were begun in.
final temporaryHermesSessionsProvider = Provider<TemporaryHermesSessions>((
  ref,
) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  return TemporaryHermesSessions();
});

/// [answerId]'s turn in temporary chat [chat] goes to [sessionId].
void _noteTemporaryHermesTurn(
  dynamic ref,
  Conversation chat,
  List<ChatMessage> messages, {
  required String answerId,
  required String sessionId,
  required String? principal,
}) {
  if (!isUnstoredChat(chat) || principal == null) return;
  final question = messages
      .takeWhile((message) => message.id != answerId)
      .where((message) => message.role == 'user')
      .lastOrNull;
  if (question == null) return;
  final connection = hermesConnectionIdentity(
    ref.read(hermesConfigProvider) as HermesConfig,
  );
  final sessions =
      ref.read(temporaryHermesSessionsProvider) as TemporaryHermesSessions;
  final before = sessions._of[chat.id];
  final same =
      before?.sessionId == sessionId &&
      before?.connection == connection &&
      before?.principal == principal;
  sessions._put(chat.id, (
    sessionId: sessionId,
    connection: connection,
    principal: principal,
    turns: [
      if (same)
        for (final turn in before!.turns)
          if (turn.answerId != answerId) turn,
      (questionId: question.id, question: question.content, answerId: answerId),
    ],
  ));
}

/// Where the next turn of temporary chat [chat], which shows [messages], goes on
/// in the session it began. Null where it begins one: it had none on
/// [service]'s connection as [principal], that one is gone, or it holds a turn
/// the chat shows no more and that can't be cut away for certain.
Future<_TemporaryHermesPlace?> _temporaryHermesPlace(
  dynamic ref,
  HermesBackendService service,
  Conversation? chat,
  List<ChatMessage> messages, {
  required String? principal,
}) async {
  if (chat == null ||
      !isUnstoredChat(chat) ||
      isNativeHermesConversation(chat)) {
    return null;
  }
  final sessions =
      ref.read(temporaryHermesSessionsProvider) as TemporaryHermesSessions;
  final session = sessions._of[chat.id];
  if (session == null ||
      session.principal != principal ||
      session.connection != hermesConnectionIdentity(service.config)) {
    return null;
  }
  final shown = session.turns
      .takeWhile((turn) => _showsHermesTurn(messages, turn, session.sessionId))
      .toList();
  if (shown.length == session.turns.length) {
    try {
      // The API server runs a turn in a session it no longer has and says
      // nothing of it.
      if (await service.getSession(session.sessionId) == null) return null;
    } catch (_) {
      // Not reached now. The turn itself says so.
    }
    return (
      sessionId: session.sessionId,
      turns: shown,
      cutBefore: null,
      seenThrough: null,
    );
  }
  // The API server is told the chat with each turn, and cuts no session.
  if (shown.isEmpty || service is! HermesDesktopTurnService) return null;
  final List<Map<String, dynamic>> rows;
  try {
    rows = await service.getCurrentSessionMessages(session.sessionId);
  } catch (_) {
    return null;
  }
  final asked = [
    for (final row in rows)
      if (hermesTranscriptUserContent(row) case final content?)
        (row: row, text: content.text),
  ];
  final known =
      asked.length == session.turns.length &&
      asked.indexed.every(
        (entry) => entry.$2.text == session.turns[entry.$1].question.trim(),
      );
  final cutBefore = known
      ? hermesTranscriptRowId(asked[shown.length].row)
      : null;
  final last = rows.reversed.map(hermesTranscriptRowId).nonNulls.firstOrNull;
  if (cutBefore == null || last == null) return null;
  return (
    sessionId: session.sessionId,
    turns: shown,
    cutBefore: cutBefore,
    seenThrough: last,
  );
}

/// Hermes took [answerId]'s turn at [place], and so cut the session there first.
/// Told only then: a cut that was refused, or whose answer was lost, leaves the
/// turns the chat shows no more on record, and with them no next turn goes on in
/// the session as it is.
void _noteTemporaryHermesCut(
  dynamic ref,
  _TemporaryHermesPlace place, {
  required String answerId,
}) {
  final of = (ref.read(temporaryHermesSessionsProvider)
          as TemporaryHermesSessions)
      ._of;
  of.updateAll(
    (_, session) => session.sessionId != place.sessionId
        ? session
        : (
            sessionId: session.sessionId,
            connection: session.connection,
            principal: session.principal,
            turns: [
              for (final turn in session.turns)
                if (place.turns.contains(turn) || turn.answerId == answerId)
                  turn,
            ],
          ),
  );
}

bool _showsHermesTurn(
  List<ChatMessage> messages,
  _TemporaryHermesTurn turn,
  String sessionId,
) =>
    messages.any(
      (message) =>
          message.id == turn.questionId && message.content == turn.question,
    ) &&
    messages.any(
      (message) =>
          message.id == turn.answerId &&
          message.metadata?['transport'] == kHermesTransport &&
          message.metadata?['hermesSessionId'] == sessionId,
    );

String? _lastHermesMetadataId(
  Iterable<ChatMessage> messages,
  String key, {
  required bool allowNativeHermesMetadata,
  _HermesMixedSessionProvenance? mixedProvenance,
}) {
  for (final message in messages.toList(growable: false).reversed) {
    if (message.role != 'assistant') continue;
    final metadata = message.metadata ?? const <String, dynamic>{};
    final value = (allowNativeHermesMetadata
        ? metadata
        : hermesSessionCandidate(metadata))?[key];
    final validated = validateHermesOpaqueIdentifier(value);
    if (validated == null) continue;
    if (allowNativeHermesMetadata ||
        (mixedProvenance != null &&
            _mixedHermesMessageHasLocalProvenance(message, mixedProvenance))) {
      return validated;
    }
  }
  return null;
}

({String? sessionId, String? connectionIdentity}) _lastHermesSessionBinding(
  Iterable<ChatMessage> messages,
  _HermesMixedSessionProvenance? provenance,
) {
  if (provenance == null) {
    return (sessionId: null, connectionIdentity: null);
  }
  for (final message in messages.toList(growable: false).reversed) {
    if (message.role != 'assistant') continue;
    final sessionId = validateHermesOpaqueIdentifier(
      hermesSessionCandidate(message.metadata ?? const {})?['hermesSessionId'],
    );
    if (sessionId == null) continue;
    final connectionIdentity =
        message.metadata?[kHermesConnectionIdentityMetadataKey];
    if (!_mixedHermesMessageHasLocalProvenance(message, provenance)) continue;
    return (
      sessionId: sessionId,
      connectionIdentity:
          connectionIdentity is String && connectionIdentity.isNotEmpty
          ? connectionIdentity
          : null,
    );
  }
  return (sessionId: null, connectionIdentity: null);
}

@visibleForTesting
String? reusableHermesSessionId({
  required Object? candidateSessionId,
  required Object? candidateConnectionIdentity,
  required String? currentConnectionIdentity,
  Iterable<String> sensitiveValues = const <String>[],
}) {
  if (currentConnectionIdentity == null ||
      candidateConnectionIdentity != currentConnectionIdentity) {
    return null;
  }
  return validateHermesOpaqueIdentifier(
    candidateSessionId,
    sensitiveValues: sensitiveValues,
  );
}
