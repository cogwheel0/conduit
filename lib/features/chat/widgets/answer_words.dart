import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';

import '../../../shared/widgets/markdown/renderer/markdown_style.dart';

import 'package:conduit_core/features/chat/views/chat_turn_render_state.dart';

import 'assistant_message_widget.dart' show AssistantMessageWidget;
import 'streaming_turn_footer.dart' show kStreamingTurnFooterRowHeight;

/// The id message [id] was first shown with, which its state goes by: under a
/// new one from the server it is the same message.
String firstShownId(WidgetRef ref, String id) =>
    ref.read(chatMessagesProvider.exists)
    ? ref.read(chatMessagesProvider.notifier).shownIds.first(id)
    : id;

bool isSameAnswer(
  WidgetRef ref,
  AssistantMessageWidget one,
  AssistantMessageWidget other,
) => firstShownId(ref, one.message.id) == firstShownId(ref, other.message.id);

bool answerRuns(AssistantMessageWidget row) =>
    chatTurnPhaseForMessage(row.message, isStreaming: row.isStreaming) ==
    ChatTurnPhase.running;

/// An answer's place for buttons while it has none; the room is [taken] from
/// its end until its words are whole.
class AnswerButtonsRoom extends StatelessWidget {
  const AnswerButtonsRoom({required this.taken})
    : super(key: const ValueKey('footer-empty'));

  final bool taken;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: taken
        ? ConduitMarkdownStyle.fromTheme(context).paragraphSpacing +
              kStreamingTurnFooterRowHeight
        : 0,
  );
}

/// All words of an answer that ended are on screen: nothing it still gets
/// takes the page along.
class AnswerWholeNotification extends Notification {
  const AnswerWholeNotification();
}

/// Holds an ended answer's buttons back while its last words are still being
/// prepared off the frame, so both come in one.
class AnswerWords {
  final Set<Object> _preparing = {};

  /// Told once the last text being prepared is laid out with the next frame.
  VoidCallback? onWhole;

  bool get isWhole => _preparing.isEmpty;

  void preparing(Object text) => _preparing.add(text);

  void prepared(Object text) {
    if (_preparing.remove(text) && _preparing.isEmpty) onWhole?.call();
  }
}

/// For an answer's row: [awaitsWords] from its end until its text is whole.
mixin AwaitsAnswerWords<T extends StatefulWidget> on State<T> {
  final AnswerWords answerWords = AnswerWords();
  bool awaitsWords = false;

  /// From the answer's end until the page no longer follows it.
  bool holdsSuggestions = false;
  int _end = 0;

  /// Follows the answer from [ran] to whether it still [runs]. Its stream can
  /// be [closed] only after that. An answer that [fits] is prepared within the
  /// frame it ends in.
  void followAnswerEnd({
    required bool ran,
    required bool runs,
    required bool closed,
    required bool fits,
  }) {
    if (runs) {
      _end++;
      awaitsWords = holdsSuggestions = false;
      return;
    }
    if (!ran && !closed) return;
    if (ran) {
      awaitsWords = !fits;
      holdsSuggestions = true;
    }
    final end = ++_end;
    answerWords.onWhole = () => _whole(end);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (answerWords.isWhole) _whole(end);
    });
  }

  void _whole(int end) {
    if (!mounted || end != _end) return;
    final scheduler = SchedulerBinding.instance;
    if (scheduler.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      scheduler.addPostFrameCallback((_) => _whole(end));
      return;
    }
    if (!awaitsWords) {
      const AnswerWholeNotification().dispatch(context);
      if (holdsSuggestions) setState(() => holdsSuggestions = false);
      return;
    }
    setState(() => awaitsWords = false);
    // Once the frame has laid the words out.
    scheduler.addPostFrameCallback((_) => _whole(end));
  }
}
