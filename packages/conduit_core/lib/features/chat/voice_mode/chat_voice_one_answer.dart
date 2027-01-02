part of 'chat_voice_mode_controller.dart';

/// How long a realtime voice has to be quiet after an answer to be done with
/// it: it says "one moment" first and only then asks the chat's model.
const _quietAfterAnswer = Duration(seconds: 2);

/// A call that ends by itself once it has answered, as an assistant's does
/// where the person wants it so ([ChatVoiceModeController.start]).
final class _OneAnswer {
  // What a realtime voice has said since the person spoke.
  bool _asked = false;
  bool _answered = false;
  String _said = '';
  Timer? _quiet;

  void follow(RealtimeCallState call, void Function() end) {
    if (call.userCaption.isNotEmpty || call.working) _asked = true;
    final speaks = call.assistantSpeaking || call.answeredByVoice;
    if (speaks && call.assistantCaption.isNotEmpty) {
      _said = call.assistantCaption;
    }
    if (call.userSpeaking) _answered = false;
    if (_asked && speaks) _answered = true;
    if (!_answered ||
        call.held ||
        call.working ||
        call.userSpeaking ||
        call.assistantSpeaking ||
        asksBack(_said)) {
      return leave();
    }
    _quiet ??= Timer(_quietAfterAnswer, end);
  }

  void leave() {
    _quiet?.cancel();
    _quiet = null;
  }
}

extension _EndsAfterAnswer on ChatVoiceModeController {
  /// Ends a call for one answer whose reply is over, unless it was heard to
  /// its end and asks the person something. Says whether it does.
  bool _endedWithAnswer(Ref ref, {required bool heard}) {
    if (_oneAnswer == null) return false;
    final asks =
        heard &&
        (asksBack(_visibleAssistantText() ?? '') || _asksInALineOfHermes(ref));
    if (!asks) _inBackground(stop(), 'one-answer');
    return !asks;
  }

  /// Such a question needs no question mark.
  bool _asksInALineOfHermes(Ref ref) {
    final message = _activeAssistantMessage();
    return message != null &&
        endsWithQuestionOfHermes(
          message.content,
          chatId: ref.read(activeConversationProvider)?.id,
          model: message.model,
        );
  }

  /// Whether [answer] waits for the person in the chat: the call says so once
  /// each time it begins to.
  bool _followWaiting(Ref ref, ChatMessage answer) {
    final waits = answerWaitsForPerson(answer);
    if (waits == _callState.waitsInChat) return waits;
    _showWaits(waits);
    final words = waits ? ref.read(coreStringsProvider).voiceCallChatWaits : '';
    _inBackground(_speech?.sayAside(words), 'aside');
    return waits;
  }

  /// Nothing more is heard of the reply: its turn is over, and the call
  /// listens.
  void _speechIsLost(int token) {
    _assistantFinalized = true;
    _inBackground(
      _resumeAfterAssistantSpeech(token, playedOut: false),
      'resume',
    );
  }

  void _followOneAnswer(RealtimeCallState realtime, int token) =>
      _oneAnswer?.follow(realtime, () {
        if (_isCurrent(token)) _inBackground(stop(), 'one-answer');
      });

  /// The last two chunks played: the reply's last two once it [playedOut],
  /// or up to the one that was playing when it stopped.
  List<String> _spokenChunks({required bool playedOut}) {
    final chunks = _assistantSpeechChunks;
    final index = _activeAssistantSpeechChunkIndex;
    final end = playedOut || index < 0 || index >= chunks.length
        ? chunks.length
        : index + 1;
    return chunks.sublist(0, end);
  }
}
