part of 'push_sync.dart';

enum _StopOutcome {
  /// The server took the chat's stop.
  taken,

  /// The account runs a task in the chat, so it was not asked.
  taskRuns,

  /// An answer in the chat waits for a tool's approval, which the stop
  /// would reject, so it was not asked.
  promptWaits,
}

/// The chat's stop for one push, asked at most once. It is chat-wide, so it
/// is asked only while the account runs no task in the chat (another
/// device's answer would stop with it) and no answer there waits for a
/// tool's approval (Open WebUI's stop rejects the call). [onAsking] runs before
/// it is asked, [onTaken] as soon as the server has taken it: the answers it
/// finished changed there.
final class _ChatStop {
  _ChatStop(
    this._client,
    this._chatId, {
    required this.meanwhile,
    required this.onAsking,
    required this.onTaken,
  });

  final SyncApiClient _client;
  final String _chatId;
  final _Meanwhile meanwhile;
  final Future<void> Function() onAsking;
  final void Function() onTaken;
  Future<_StopOutcome>? _outcome;

  /// Set when an answer stopped here still waits for this stop as the push
  /// ends.
  bool owed = false;

  /// The answers stopped here that the push carries as the server has them:
  /// not sent, so their rows stay as dirty as they were.
  final Set<String> unsent = <String>{};

  /// The server's messages as this push last read them, by id.
  Map<String, MessageRowData> copies = const {};

  bool get asked => _outcome != null;

  /// Asks the stop of the chat as the server holds it, [chat] (a
  /// `ChatResponse`), unless something above says not to. A task list the
  /// server does not answer as one says nothing either way: the push stays
  /// owed. Any other failed request throws as it is, and the push is tried
  /// again.
  Future<_StopOutcome> ask(Map<String, dynamic>? chat) =>
      _outcome ??= () async {
        // Another person's waiting answer is left as it is, so it holds
        // nothing back. Who the session is is asked only when some answer
        // waits.
        if (openWebUiChatStopRejectsPrompt(chat) &&
            openWebUiChatStopRejectsPrompt(
              chat,
              userId: await meanwhile.out(_client.sessionUserId()),
            )) {
          return _StopOutcome.promptWaits;
        }
        final List<String> running;
        try {
          running = await meanwhile.out(_client.getChatTaskIds(_chatId));
        } on FormatException catch (error) {
          throw _AnswersOwed(_chatId, 'no task list: ${error.message}');
        }
        if (running.isNotEmpty) return _StopOutcome.taskRuns;
        await onAsking();
        await meanwhile.out(_client.stopChatTasks(_chatId));
        onTaken();
        return _StopOutcome.taken;
      }();
}

/// What goes to the server of the answers this device finished itself.
extension _SettledAnswers on PushSync {
  /// [rows] with each answer this device finished itself ([settled]: stopped
  /// or cut off, [kStoppedHereMetadataKey], [kSettledHereMetadataKey]) as it
  /// is to go to the server, against the server's copy of the chat read now
  /// with the [client] this push sends with.
  ///
  /// The push replaces the chat's whole history, and the server holds a
  /// finished answer as the client sends it. So an answer settled here goes
  /// as the fuller of the two copies ([_finishedOver]), never one that holds
  /// less than the server's. One the server does not have yet goes as it is.
  ///
  /// One stopped here whose Stop the server never took: while the server
  /// holds it not done, that stop is asked again ([stop]), and the chat is
  /// read again once it is taken ([_afterStop]). Until then the answer goes
  /// as the server holds it, its finish kept on this device alone and the
  /// push left owed; one the server does not have stays out.
  ///
  /// One that may not have ended at all ([uncertain], [kEndUnknownMetadataKey])
  /// goes as the server holds it, and is owed nothing but a rating given here
  /// ([_ratedHere]); one the server does not have stays out.
  ///
  /// Every other answer goes as the server holds it when the server holds it
  /// finished and this device does not ([_caughtUp]).
  Future<ChatRows> _withSettledAnswers(
    SyncApiClient client,
    String chatId,
    ChatRows rows,
    Set<String> settled,
    Set<String> uncertain,
    _ChatStop stop,
  ) async {
    if (settled.isEmpty && uncertain.isEmpty) return rows;
    final raw = await stop.meanwhile.out(client.getChatRaw(chatId));
    final server = stop.copies = PushSync._serverMessages(chatId, raw?['chat']);
    // One the server holds not finished, `done: false` or a copy saved
    // while it streamed: its Stop is still owed.
    final stopOwed = rows.messages.any((message) {
      final copy = server[message.id];
      return PushSync._isStoppedHere(message) &&
          copy != null &&
          copy.payload['done'] != true;
    });
    if (stopOwed) {
      if (await stop.ask(raw) == _StopOutcome.taken) {
        return _afterStop(
          client,
          chatId,
          rows,
          stop,
          before: server,
          ours: settled,
        );
      }
      stop.owed = true;
    }
    final absent = <String>{};
    final messages = <MessageRowData>[];
    for (final message in rows.messages) {
      final copy = server[message.id];
      final unknown = PushSync._endUnknown(message);
      if (unknown
          ? copy?.payload['done'] == true
          : !settled.contains(message.id) || cutOffGivesWay(message, copy)) {
        messages.add(await _caughtUp(message, copy, rows.messages, stop.meanwhile));
      } else if (copy == null) {
        if (PushSync._isStoppedHere(message) || unknown) {
          absent.add(message.id);
          stop.unsent.add(message.id);
        }
        messages.add(message);
      } else if (unknown ||
          PushSync._isStoppedHere(message) && copy.payload['done'] != true) {
        if (!unknown || _ratedHere(message, copy)) stop.unsent.add(message.id);
        messages.add(
          withDerivedChildren(answerAt(copy, message), rows.messages),
        );
      } else {
        messages.add(
          await _settledOver(message, copy, rows.messages, stop.meanwhile),
        );
      }
    }
    return rows.withMessages(messages).withoutMessages(absent);
  }

  /// [rows] for the update that follows a stop the server took, built on the
  /// chat as the server holds it once that stop is done, read again now:
  /// [before], the copy the stop was asked over, may have moved since.
  ///
  /// The answers this device finished ([ours]) go as the fuller copy
  /// ([_finishedOver]). Every other answer goes as the server holds it now
  /// when the server holds it finished and this device does not
  /// ([_caughtUp]), whether this stop finished it or it was finished before.
  Future<ChatRows> _afterStop(
    SyncApiClient client,
    String chatId,
    ChatRows rows,
    _ChatStop stop, {
    required Map<String, MessageRowData> before,
    required Set<String> ours,
  }) async {
    final after = stop.copies = PushSync._serverMessages(
      chatId,
      (await stop.meanwhile.out(client.getChatRaw(chatId)))?['chat'],
    );
    final absent = <String>{};
    var finishedNow = false;
    final messages = <MessageRowData>[];
    for (final message in rows.messages) {
      final copy = after[message.id];
      if (copy == null) {
        if (PushSync._isStoppedHere(message) ||
            PushSync._endUnknown(message)) {
          absent.add(message.id);
          stop.unsent.add(message.id);
        }
        messages.add(message);
      } else if (PushSync._endUnknown(message) &&
          copy.payload['done'] != true) {
        if (_ratedHere(message, copy)) stop.unsent.add(message.id);
        messages.add(
          withDerivedChildren(answerAt(copy, message), rows.messages),
        );
      } else if (ours.contains(message.id) &&
          !cutOffGivesWay(message, copy)) {
        final held = before[message.id];
        // Nothing but this stop came between.
        final asHeld =
            held != null &&
            held.content == copy.content &&
            PushSync._deepEquality.equals(
              held.payload['output'],
              copy.payload['output'],
            );
        // Finished by this stop alone, with the text it held: still the
        // unfinished copy a settle finishes, and not another device's answer.
        final finishedByStop = asHeld && held.payload['done'] == false;
        // One saved while it streamed says nothing of `done`. The rest of it
        // may follow as well, but whose it is once finished is open.
        finishedNow |= asHeld && held.payload['done'] != true;
        messages.add(
          await _settledOver(
            message,
            copy,
            rows.messages,
            stop.meanwhile,
            serverFinished: !finishedByStop,
          ),
        );
      } else {
        messages.add(await _caughtUp(message, copy, rows.messages, stop.meanwhile));
      }
    }
    if (finishedNow) throw _WordsMayFollow(chatId);
    return rows.withMessages(messages).withoutMessages(absent);
  }

  /// [local], an answer this device finished, as it goes over [server]
  /// ([_finishedOver]), where it sits in [all]; stored here when that is not
  /// the row it was, so a later push sends it again until one lands.
  Future<MessageRowData> _settledOver(
    MessageRowData local,
    MessageRowData server,
    List<MessageRowData> all,
    _Meanwhile meanwhile, {
    bool serverFinished = true,
  }) async {
    var finished = withDerivedChildren(
      _finishedOver(local, server, serverFinished: serverFinished),
      all,
    );
    final news = PushSync._showsOther(finished, local);
    if (news || PushSync._isTakenFromServer(local)) {
      finished = PushSync._marked(finished, kTakenFromServerMetadataKey);
    }
    if (PushSync._differs(finished, local)) {
      await _storeFinished(finished, meanwhile, news: news);
    }
    return finished;
  }
}

/// The answers [rows] sent finished that [response], the chat as the
/// server stored it, still holds as not done.
Set<String> _answersKeptUnfinished(
  ChatRows rows,
  Map<String, dynamic> response,
) {
  final stored = PushSync._serverMessages(rows.chat.id, response['chat']);
  return {
    for (final message in rows.messages)
      if (message.role == 'assistant' &&
          message.payload['done'] == true &&
          stored[message.id]?.payload['done'] == false)
        message.id,
  };
}

/// Those of the answers [ids], finished here, that a save of [rows] can only
/// harm: over the server's [copies] they say nothing new. Between that read and
/// the save the server may write the rest of one, and a save that names a
/// finished answer replaces it. One it held unfinished it takes from no save,
/// so naming it does something only when the server has finished it since. A Direct
/// answer's copy without a word on its end is no such one: nobody but this device
/// ends it.
Set<String> _addingNothing(
  ChatRows rows,
  Set<String> ids,
  Map<String, MessageRowData> copies,
) => {
  for (final message in rows.messages)
    if (ids.contains(message.id))
      if (copies[message.id] case final copy?
          when copy.payload['done'] == false ||
              !_addsTo(message, copy) &&
                  !(PushSync._isWrittenHere(message) &&
                      copy.payload['done'] == null))
        message.id,
};

/// How often one push saves the chat at most. What is still missing then goes
/// with the next: its answers keep their marks.
const _mostSaves = 4;

/// What a save's response shows to be missing on the server.
enum _Missing {
  nothing,

  /// An answer left out that the server has finished since it was read, with
  /// less than this device holds.
  answers,

  /// All that was left out: the server keeps no such message, an old version
  /// again by now, and needs the whole chat; or they were deleted elsewhere,
  /// as one of several missing was, and stay so. Its version tells
  /// ([SyncApiClient.keepsAnswersLeftOut]).
  all,
}

/// What of [rows] the server lacks by [response], its answer to a save without
/// the messages [leftOut], [ours] among them. Every save's answer is read here.
_Missing _missingFrom(
  Map<String, dynamic> response,
  ChatRows rows,
  Set<String> leftOut,
  Set<String> ours,
) {
  if (leftOut.isEmpty || response['chat'] is! Map) return _Missing.nothing;
  final stored = PushSync._serverMessages(rows.chat.id, response['chat']);
  if (!leftOut.any(stored.containsKey)) return _Missing.all;
  final short = rows.messages.any(
    (message) => switch (stored[message.id]) {
      final copy? when leftOut.contains(message.id) =>
        ours.contains(message.id) &&
            copy.payload['done'] == true &&
            _addsTo(message, copy),
      _ => false,
    },
  );
  return short ? _Missing.answers : _Missing.nothing;
}

/// Whether [message] has anything for the server's finished [copy] of it: more
/// or other text, or something shown with it, as it goes out
/// ([withoutDeviceText], [withoutAnswerFailures]). Fields of this app's own,
/// and those the server drops, are nothing to it.
bool _addsTo(MessageRowData message, MessageRowData copy) {
  final sent = _finishedOver(message, copy);
  final payload =
      withoutDeviceText(withoutAnswerFailures(sent.payload))! as Map;
  return PushSync._showsOther(sent, copy) ||
      _shownBeside.any((field) => !_holds(copy.payload[field], payload[field]));
}

/// Whether [message] has a rating that the server's [copy] of it lacks.
bool _ratedHere(MessageRowData message, MessageRowData copy) =>
    const ['annotation', 'feedbackId'].any(
      (field) => !_holds(copy.payload[field], message.payload[field]),
    );

/// Whether the server's [stored] field has all of [ours]: of a list, each of
/// its entries.
bool _holds(Object? stored, Object? ours) {
  const equality = PushSync._deepEquality;
  return switch (ours) {
    null || '' || [] => true,
    final Map map when map.values.every((v) => v == null || v == '') => true,
    final List list when stored is List => list.every(
      (entry) => stored.any((other) => equality.equals(entry, other)),
    ),
    _ => equality.equals(ours, stored),
  };
}

const _shownBeside = [
  'error',
  'usage',
  'statusHistory',
  'annotation',
  'feedbackId',
  ...answerParts,
];

/// Those of [_shownBeside] that go with a longer text from the server which
/// has none of them. Not the error or the counts, which are the shorter
/// answer's.
final _besideLonger = [
  for (final field in _shownBeside)
    if (!const {'error', 'usage', 'output'}.contains(field)) field,
];

/// [local], an answer this device finished, as it is to go over [server],
/// the server's copy of it: never holding less than that copy.
///
/// - The server's copy holds more and is finished: it is the answer, as
///   another device finished it or the server did, with what only this device
///   has beside it ([_besideLonger]).
/// - It holds more and is not done, or was finished only by this push's
///   stop (![serverFinished]): [local] finished with its text and output
///   (as a cut-off answer is settled), its own error kept.
/// - Otherwise [local], finished, over the fields of the server's copy it
///   does not model; its own output or none, as its text is read from one.
///
/// It is no longer marked stopped here, and is marked settled here
/// whichever copy it is, so that until its update lands every push weighs
/// it against the server's copy again, which may hold more by then.
MessageRowData _finishedOver(
  MessageRowData local,
  MessageRowData server, {
  bool serverFinished = true,
}) {
  if (!isOwnRun(local, server) && storedAnswerHoldsMoreThan(
    server.content,
    _outputOf(server),
    local.content,
    _outputOf(local),
  )) {
    if (serverFinished && server.payload['done'] == true) {
      return PushSync._settledMarked(_withBeside(server, local));
    }
    final payload = <String, dynamic>{
      ...PushSync._payloadWithout(local.payload, kStoppedHereMetadataKey),
      'done': true,
      'content': server.content,
    }..remove('output');
    final output = server.payload['output'];
    if (output is List) payload['output'] = output;
    return PushSync._settledMarked(
      PushSync._rowWith(local, content: server.content, payload: payload),
    );
  }
  final payload = <String, dynamic>{
    ...server.payload,
    ...PushSync._payloadWithout(local.payload, kStoppedHereMetadataKey),
    'done': true,
  };
  if (!local.payload.containsKey('output')) {
    payload.remove('output');
    // An output that shows less text is cleared by name: Open WebUI
    // 0.13.5 keeps a stored field an update leaves out.
    final stale = _outputOf(server);
    if (stale != null &&
        showsMoreTextThan(
          local.content,
          storedAnswerShows(server.content, stale),
        )) {
      payload['output'] = const <Object?>[];
    }
  }
  return PushSync._settledMarked(
    PushSync._rowWith(local, content: local.content, payload: payload),
  );
}

/// [server]'s answer where [local], this device's copy, sits, with what only
/// this device has beside it ([_besideLonger]).
MessageRowData _withBeside(MessageRowData server, MessageRowData local) {
  final answer = answerAt(server, local);
  return PushSync._rowWith(
    answer,
    content: answer.content,
    payload: {
      ...answer.payload,
      for (final field in _besideLonger)
        if (_holds(null, server.payload[field]) &&
            !_holds(null, local.payload[field]))
          field: local.payload[field],
    },
  );
}

/// Takes the messages [ids] out of [blob], and answers the rest. The server
/// keeps a message a save leaves out, in its place.
Map<dynamic, dynamic> _leaveOut(Map<String, dynamic> blob, Set<String> ids) {
  final history = blob['history'];
  final messages = history is Map ? history['messages'] : null;
  if (messages is! Map) return const {};
  ids.forEach(messages.remove);
  return messages;
}

/// A push whose answers the server still holds unfinished until the chat's
/// stop may be asked: not a failure, so it spends no attempt and goes again
/// at the next drain from a second on, such as the one a change of the chat
/// prompts when what held it up ends.
class _AnswersOwed implements OutboxDeferralException {
  const _AnswersOwed(this.chatId, this.reason);

  final String chatId;
  final String reason;

  @override
  String toString() => 'unfinished answers owed to chat $chatId: $reason';
}

/// A push whose stop has just finished an answer of this device's with the text
/// the server had stored. An Open WebUI with Redis no longer lists a run, and
/// answers its Stop, before the stopped answer is saved: that save may still
/// come, and one of this push over it would replace the words. So the answer
/// goes with the next push, weighed against what the server holds by then.
class _WordsMayFollow extends _AnswersOwed implements TimedOutboxDeferral {
  const _WordsMayFollow(String chatId)
    : super(chatId, 'the stop has just finished one');

  @override
  Duration get retryAfter => const Duration(seconds: 2);
}
