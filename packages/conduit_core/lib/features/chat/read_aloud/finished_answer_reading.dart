import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart'
    show transcriptRowLayouts;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:riverpod/riverpod.dart';

import 'read_finished_answers.dart';
import 'text_to_speech_controller.dart';

/// How long a chat has to be quiet for its answer to have ended: an answer
/// made of several messages has moments with none being written, and the
/// stored copy can bring the last words.
const _settles = Duration(milliseconds: 400);

/// How far apart new words have to come after the return to the app for the
/// answer to count as going on: what was written meanwhile comes at once.
const _goesOnFor = Duration(milliseconds: 700);

/// The readers there are, for the Stop of an answer to reach them.
final finishedAnswerReadersProvider = Provider<FinishedAnswerReaders>(
  (_) => FinishedAnswerReaders(),
);

class FinishedAnswerReaders {
  final _readers = <FinishedAnswerReader>{};

  /// The answers [ids] were stopped: they are not read.
  void answersStopped(Set<String> ids) {
    for (final reader in _readers) {
      for (final message in reader._messages) {
        if (!ids.contains(message.id)) continue;
        for (final turn in reader._turns) {
          if (!turn.ids.contains(message.id)) continue;
          turn.stopped[message.id] = message.versions.length;
        }
      }
    }
  }

  /// Answer [id] is to be written anew: what was noted of it was the old one's.
  void answerAskedAgain(String id) {
    for (final reader in _readers) {
      reader._taken.removeWhere((taken) => taken.$1 == id);
      reader._endedUnseen.removeWhere((ended) => ended.$1 == id);
      for (final turn in reader._turns) {
        turn.stopped.remove(id);
      }
    }
  }
}

/// The answer to one message of the person's: its messages seen being written,
/// and those of any other answer beside it.
class _Turn {
  final ids = <String>{};

  /// The messages stopped, each with the versions it had: asked for again, it
  /// is another answer.
  final stopped = <String, int>{};

  /// Runs while none of it is being written.
  Timer? settling;

  /// Whether the chat was left since it was last seen being written there.
  bool left = false;

  /// When its first new words came after the return.
  DateTime? wentOn;

  /// How much of it was shown when last heard of.
  int? length;

  void leave() {
    left = true;
    wentOn = null;
  }
}

typedef _Answer = ({List<String> ids, String text, AnswerOwner owner});

/// Reads the open chat's answers aloud as they are finished, one after the
/// other, where that is switched on ([readFinishedAnswersProvider]).
///
/// One belongs to the page that shows the chat, which says with [isInFront]
/// whether it is on screen in an app in front. An answer counts only if it
/// was seen being written here and ended so; it is asked again as the reading
/// would start. What can't be read then is dropped, never read later.
class FinishedAnswerReader {
  FinishedAnswerReader(this._container, {required this.isInFront}) {
    _all = _container.read(finishedAnswerReadersProvider);
    _all._readers.add(this);
    _chat = _conversation;
    _subs = <ProviderSubscription<Object?>>[
      // The container's, as those of an unwatched provider pause.
      _container.listen<String>(
        chatMessagesProvider.select(
          (messages) => [
            for (final message in messages)
              // With its length: that more is written tells, too.
              if (message.isStreaming)
                '${message.id} ${message.content.length}',
          ].join('\n'),
        ),
        (_, _) => _writing({
          for (final message in _messages)
            if (message.isStreaming) message.id,
        }),
        fireImmediately: true,
      ),
      _container.listen(
        activeConversationProvider.select((chat) => chat?.id),
        (_, _) => _leaveIfAnother(),
      ),
      _container.listen(chatPicksSessionProvider, (_, _) => _leaveIfAnother()),
      _container.listen<TextToSpeechState>(
        textToSpeechControllerProvider,
        _speechChanged,
      ),
      _container.listen<bool>(readFinishedAnswersProvider, (_, on) {
        if (!on) _dropUnheard();
      }),
    ];
  }

  final ProviderContainer _container;
  final bool Function() isInFront;

  late final FinishedAnswerReaders _all;
  late final List<ProviderSubscription<Object?>> _subs;
  ProviderSubscription<bool>? _calls;
  ProviderSubscription<String?>? _words;
  late Object _chat;
  bool _closed = false;

  final _turns = <_Turn>[];

  final _waiting = <_Answer>[];

  /// The answer this reader had read last, from when it is asked for until it
  /// ends, and whether it sounds yet: the engine, or a server, can take a
  /// while before it does.
  String? _reading;
  bool _sounds = false;

  /// What was read, or could have been: an answer in one version is taken
  /// once, however often it ends.
  final _taken = <(String, int)>{};

  List<ChatMessage> get _messages => _container.read(chatMessagesProvider);

  /// The answers that ended, or seemed to, while the chat was left: the end
  /// was not seen, and with the connection taken up again they can go on.
  final _endedUnseen = <(String, int)>{};

  Object get _conversation =>
      _container.read(chatPicksSessionProvider.notifier).conversation;

  void close() {
    // No bar is left to stop it from.
    _dropUnheard();
    _closed = true;
    _forgetTurns();
    for (final sub in [..._subs, ?_calls]) {
      sub.close();
    }
    _waiting.clear();
    _all._readers.remove(this);
  }

  void _forgetTurns() {
    for (final turn in _turns) {
      turn.settling?.cancel();
    }
    _endedUnseen.clear();
    _turns.clear();
    _followWords();
  }

  void _leaveIfAnother() {
    final now = _conversation;
    if (identical(now, _chat)) return;
    _chat = now;
    _forgetTurns();
    _dropUnheard();
  }

  /// The page is covered, or the app no longer in front: what waits is
  /// dropped, what would sound later, and what just ended. What sounds goes on.
  void noLongerInFront() {
    for (final turn in _turns) {
      turn
        ..leave()
        ..length = _shownLengthOf(turn);
    }
    _followWords();
    _dropUnheard();
  }

  void _dropUnheard() {
    _waiting.clear();
    _endUnheard();
  }

  void _endUnheard() {
    final id = _reading;
    if (id == null || _sounds) return;
    _reading = null;
    final speech = _container.read(textToSpeechControllerProvider.notifier);
    // As Stop Speaking ends it, whoever speaks. Not from within the change
    // that is being told.
    scheduleMicrotask(() => unawaited(speech.stopReading(id)));
  }

  void _writing(Set<String> writing) {
    _leaveIfAnother();
    // Asked for again: its old words are not read any more.
    _waiting.removeWhere((answer) => answer.ids.any(writing.contains));
    if (writing.contains(_reading)) _endUnheard();
    final messages = _messages;
    for (final id in writing) {
      if (_turns.any((turn) => turn.ids.contains(id))) continue;
      final last = _turns.lastOrNull;
      final turn = last != null && _sameAnswer(last, id)
          ? last
          : (_turns..add(_Turn())).last;
      turn.ids.add(id);
      final versions = messages.lastWhere((m) => m.id == id).versions.length;
      if (_endedUnseen.remove((id, versions))) turn.leave();
    }
    for (final turn in _turns) {
      if (turn.ids.any(writing.contains)) {
        turn.settling?.cancel();
        turn.settling = null;
        _grew(turn);
      } else if (turn.settling == null) {
        // Where it ended is where it counts.
        if (!isInFront()) turn.leave();
        turn.settling = Timer(_settles, () => _ended(turn));
      }
    }
    _followWords();
  }

  /// More of [turn] may be shown than before. One that was left is seen to go
  /// on once new words came twice, some time apart.
  void _grew(_Turn turn) {
    final before = turn.length;
    final length = turn.length = _shownLengthOf(turn);
    if (!isInFront()) return turn.leave();
    if (!turn.left || before == null || length <= before) return;
    final now = clock.now();
    final wentOn = turn.wentOn ??= now;
    if (now.difference(wentOn) >= _goesOnFor) turn.left = false;
  }

  /// The last message's words are shown as they come, and are in the messages
  /// only later, at its end above all: that is no more of it.
  int _shownLengthOf(_Turn turn) {
    final messages = _messages;
    final streamed = _container.read(streamingContentProvider)?.length ?? 0;
    var length = 0;
    for (final (index, message) in messages.indexed) {
      if (!turn.ids.contains(message.id)) continue;
      final own = message.content.length;
      final last = index == messages.length - 1 && message.isStreaming;
      length += last && streamed > own ? streamed : own;
    }
    return length;
  }

  /// Follows the words as they are shown, only while an answer being written
  /// was left and isn't seen to go on yet.
  void _followWords() {
    if (_turns.every((turn) => !turn.left || turn.settling != null)) {
      _words?.close();
      _words = null;
      return;
    }
    _words ??= _container.listen(streamingContentProvider, (_, words) {
      final last = _messages.lastOrNull;
      if (words == null || last == null) return;
      for (final turn in _turns) {
        if (turn.left && turn.ids.contains(last.id)) _grew(turn);
      }
      _followWords();
    });
  }

  /// Whether message [id] goes on with the answer of [turn]: no message of
  /// the person's stands between them. A report the server wrote is none.
  bool _sameAnswer(_Turn turn, String id) {
    final messages = _messages;
    final last = messages.lastIndexWhere((m) => turn.ids.contains(m.id));
    final next = messages.indexWhere((m) => m.id == id);
    return last >= 0 &&
        !messages
            .getRange(last < next ? last : next, last < next ? next : last)
            .any((m) => m.role == 'user' && m.serverWritten == null);
  }

  void _ended(_Turn turn) {
    _leaveIfAnother();
    if (!_turns.remove(turn)) return;
    final messages = _messages;
    _taken.addAll([for (final e in turn.stopped.entries) (e.key, e.value)]);
    if (turn.left) {
      return _endedUnseen.addAll([
        for (final m in messages)
          if (turn.ids.contains(m.id)) (m.id, m.versions.length),
      ]);
    }
    final answer = _answerOf(messages, turn);
    if (answer == null) return;
    final last = messages.lastWhere((m) => m.id == answer.ids.last);
    // Taken also when it isn't read: switched on later, nothing is caught up.
    if (!_taken.add((last.id, last.versions.length))) return;
    if (!_mayRead) return;
    _waiting.add(answer);
    _next();
  }

  /// The answer that [turn] wrote last, with all rows of its response: the
  /// shown one of a comparison. One stopped is left out with all it said
  /// before, not another person's beside it. Null when it failed or says
  /// nothing.
  _Answer? _answerOf(List<ChatMessage> messages, _Turn turn) {
    final stoppedOf = {
      for (final m in messages)
        if (turn.stopped[m.id] == m.versions.length) (m.authorUserId,),
    };
    bool stopped(ChatMessage m) => stoppedOf.contains((m.authorUserId,));
    final index = messages.lastIndexWhere(
      (m) => turn.ids.contains(m.id) && !stopped(m),
    );
    if (index < 0) return null;
    final group = transcriptRowLayouts(
      messages,
      displayModelNames: [for (final message in messages) message.model],
    )[index].groupIndices;
    final rows = [
      for (final row in group.isEmpty ? [index] : group)
        if (!stopped(messages[row])) messages[row],
    ];
    if (rows.any((row) => row.role != 'assistant' || row.error != null)) {
      return null;
    }
    final ids = [for (final row in rows) row.id];
    final text = readAloudTextOfMessages(messages, ids);
    if (text.isEmpty) return null;
    return (
      ids: ids,
      text: text,
      owner: AnswerOwner.open(_container.read, writer: writerOf(rows.last)),
    );
  }

  bool get _mayRead =>
      _container.read(readFinishedAnswersProvider) &&
      isInFront() &&
      // Else its messages have no Read Aloud either.
      _container.read(activeChatPermissionsProvider).readAloud &&
      // A call has the speech.
      _container.read(voiceSamplesAllowedProvider) &&
      // Nor is anything read into a dictation.
      !_container.read(messageBoxesProvider).listen;

  void _next() {
    if (_closed || _reading != null || _waiting.isEmpty) return;
    final speech = _container.read(textToSpeechControllerProvider);
    if (speech.hasPlayback) return;
    // The person's, still being prepared.
    if (speech.activeMessageId != null &&
        speech.status != TtsPlaybackStatus.error) {
      return;
    }
    _leaveIfAnother();
    if (!_mayRead) return _waiting.clear();
    final shown = {for (final message in _messages) message.id};
    while (_waiting.isNotEmpty) {
      final answer = _waiting.removeAt(0);
      if (!answer.ids.every(shown.contains)) continue;
      final id = _reading = answer.ids.last;
      // Only now, as a call's controller is made by asking for it.
      _calls ??= _container.listen<bool>(voiceSamplesAllowedProvider, (_, on) {
        if (!on) _dropUnheard();
      });
      _sounds = false;
      unawaited(
        _container
            .read(textToSpeechControllerProvider.notifier)
            .readShown(messageId: id, owner: answer.owner, text: answer.text)
            .whenComplete(() {
              // It never came to a reading, and no change told so.
              if (_closed || _reading != id) return;
              final speech = _container.read(textToSpeechControllerProvider);
              if (!speech.hasPlayback) _over();
            }),
      );
      return;
    }
  }

  void _speechChanged(TextToSpeechState? before, TextToSpeechState now) {
    final id = now.activeMessageId;
    final isNew = before?.activeMessageId != id;
    if (id != null && id == _reading) {
      if (now.hasPlayback) {
        if (_sounds) return;
        // Asked again until it sounds, and as it does.
        _leaveIfAnother();
        if (_reading == null) return;
        if (!_mayRead) return _dropUnheard();
        _sounds = now.isSpeaking || now.status == TtsPlaybackStatus.paused;
      }
      // Only named so far, the state is still the last reading's.
      if (isNew || now.status != TtsPlaybackStatus.error) return;
    } else if (id != null && now.status != TtsPlaybackStatus.error) {
      // The person asked for this one: it is the only one read.
      if (!isNew) return;
      _reading = null;
      _waiting.clear();
      return;
    }
    // An engine that failed would fail the next one too.
    if (now.status == TtsPlaybackStatus.error) _waiting.clear();
    _over();
  }

  void _over() {
    _reading = null;
    scheduleMicrotask(_next);
  }
}
