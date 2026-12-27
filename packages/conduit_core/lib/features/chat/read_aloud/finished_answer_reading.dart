import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart'
    show transcriptRowLayouts;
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

/// The readers there are, for the Stop of an answer to reach them.
final finishedAnswerReadersProvider = Provider<FinishedAnswerReaders>(
  (_) => FinishedAnswerReaders(),
);

class FinishedAnswerReaders {
  final _readers = <FinishedAnswerReader>{};

  /// What is being written in the open chat was stopped: it is not read.
  void answerStopped() {
    for (final reader in _readers) {
      reader._stoppedByPerson();
    }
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
      _container.listen<String?>(
        chatMessagesProvider.select(
          (messages) => messages.reversed
              .where((message) => message.isStreaming)
              .firstOrNull
              ?.id,
        ),
        (_, id) => _writing(id),
        fireImmediately: true,
      ),
      _container.listen(
        activeConversationProvider.select((chat) => chat?.id),
        (_, _) => _leaveIfAnother(),
      ),
      _container.listen<TextToSpeechState>(
        textToSpeechControllerProvider,
        _speechChanged,
      ),
      _container.listen<bool>(readFinishedAnswersProvider, (_, on) {
        if (!on) _waiting.clear();
      }),
    ];
  }

  final ProviderContainer _container;
  final bool Function() isInFront;

  late final FinishedAnswerReaders _all;
  late final List<ProviderSubscription<Object?>> _subs;
  late Object _chat;
  bool _closed = false;

  /// The answers of the turn under way that were seen being written.
  final _turn = <String>{};
  bool _stopped = false;
  Timer? _settling;

  final _waiting = <_Answer>[];

  /// The answer this reader had read last, while it is.
  String? _reading;

  /// What was read, or could have been: an answer in one version is taken
  /// once, however often it ends.
  final _taken = <(String, int)>{};

  Object get _conversation =>
      _container.read(chatPicksSessionProvider.notifier).conversation;

  void close() {
    _closed = true;
    _settling?.cancel();
    for (final sub in _subs) {
      sub.close();
    }
    _waiting.clear();
    _all._readers.remove(this);
  }

  void _stoppedByPerson() {
    if (_turn.isNotEmpty) _stopped = true;
  }

  void _leaveIfAnother() {
    final now = _conversation;
    if (identical(now, _chat)) return;
    _chat = now;
    _settling?.cancel();
    _turn.clear();
    _stopped = false;
    _waiting.clear();
  }

  void _writing(String? id) {
    _leaveIfAnother();
    _settling?.cancel();
    if (id != null) {
      _turn.add(id);
      return;
    }
    if (_turn.isEmpty) return;
    // Where it ended is where it counts.
    final inFront = isInFront();
    _settling = Timer(_settles, () => _ended(inFront: inFront));
  }

  void _ended({required bool inFront}) {
    _leaveIfAnother();
    final turn = {..._turn};
    final stopped = _stopped;
    _turn.clear();
    _stopped = false;
    if (turn.isEmpty) return;
    final messages = _container.read(chatMessagesProvider);
    final answer = _answerOf(messages, turn);
    if (answer == null) return;
    final last = messages.lastWhere((m) => m.id == answer.ids.last);
    // Taken also when it isn't read: switched on later, nothing is caught up.
    if (!_taken.add((last.id, last.versions.length))) return;
    if (stopped || !inFront || !_mayRead) return;
    _waiting.add(answer);
    _next();
  }

  /// The answer that [turn] wrote last, with all rows of its response: the
  /// shown one of a comparison. Null when it failed or says nothing.
  _Answer? _answerOf(List<ChatMessage> messages, Set<String> turn) {
    final index = messages.lastIndexWhere((m) => turn.contains(m.id));
    if (index < 0) return null;
    final group = transcriptRowLayouts(
      messages,
      displayModelNames: [for (final message in messages) message.model],
    )[index].groupIndices;
    final rows = [
      for (final row in group.isEmpty ? [index] : group) messages[row],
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
      owner: AnswerOwner.open(_container.read, model: rows.last.model),
    );
  }

  bool get _mayRead =>
      _container.read(readFinishedAnswersProvider) &&
      isInFront() &&
      // A call has the speech.
      _container.read(voiceSamplesAllowedProvider) &&
      // Nor is anything read into a dictation.
      !_container.read(messageBoxesProvider).listen;

  void _next() {
    if (_closed || _waiting.isEmpty) return;
    if (_container.read(textToSpeechControllerProvider).hasPlayback) return;
    _leaveIfAnother();
    if (!_mayRead) return _waiting.clear();
    final shown = {
      for (final message in _container.read(chatMessagesProvider)) message.id,
    };
    while (_waiting.isNotEmpty) {
      final answer = _waiting.removeAt(0);
      if (!answer.ids.every(shown.contains)) continue;
      _reading = answer.ids.last;
      unawaited(
        _container
            .read(textToSpeechControllerProvider.notifier)
            .readShown(
              messageId: answer.ids.last,
              owner: answer.owner,
              text: answer.text,
            ),
      );
      return;
    }
  }

  void _speechChanged(TextToSpeechState? before, TextToSpeechState now) {
    if (now.hasPlayback) {
      final id = now.activeMessageId;
      if (id == null || id == _reading) return;
      // The person asked for this one: it is the only one read.
      _reading = null;
      _waiting.clear();
      return;
    }
    _reading = null;
    // An engine that failed would fail the next one too.
    if (now.status == TtsPlaybackStatus.error) return _waiting.clear();
    if (before?.hasPlayback ?? false) scheduleMicrotask(_next);
  }
}
