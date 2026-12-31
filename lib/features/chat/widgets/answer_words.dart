import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';

import '../../../shared/widgets/markdown/answer_keeper.dart';
import '../../../shared/widgets/markdown/renderer/markdown_style.dart';

import 'package:conduit_core/features/chat/views/chat_turn_render_state.dart';

import 'assistant_message_widget.dart' show AssistantMessageWidget;
import 'chat_timeline_row.dart' show TimelineRowLayout;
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

/// The room of an answer's buttons until they come.
class AnswerButtonsRoom extends StatelessWidget {
  const AnswerButtonsRoom({super.key});

  @override
  Widget build(BuildContext context) => SizedBox(
    height:
        ConduitMarkdownStyle.fromTheme(context).paragraphSpacing +
        kStreamingTurnFooterRowHeight,
  );
}

/// What an answer's row says of the words of an answer that ended.
sealed class AnswerNotification extends Notification {
  AnswerNotification(BuildContext answer)
    : row = answer
          .findAncestorWidgetOfExactType<TimelineRowLayout>()
          ?.messageId;

  /// The transcript's row it is in.
  final String? row;
}

/// They are prepared beside the frames, and come later.
class AnswerComesNotification extends AnswerNotification {
  AnswerComesNotification(super.answer, {this.hasText = true});

  /// Whether they are prepared, and only laid out over several frames now.
  final bool hasText;
}

/// All of them are on screen: nothing it still gets takes the page along.
class AnswerWholeNotification extends AnswerNotification {
  AnswerWholeNotification(super.answer);
}

/// Another version of the answer comes, by a press on what stands [below] its
/// words or above them. That stays where it is.
class AnswerVersionNotification extends AnswerNotification {
  AnswerVersionNotification(super.answer, {required this.below});

  final bool below;
}

/// For an answer's row: tells the page once an ended answer is laid out whole.
mixin TellsAnswerWhole on ConsumerState<AssistantMessageWidget> {
  final AnswerKeeper answerKeeper = AnswerKeeper();

  /// From the answer's end until the page no longer follows it.
  bool holdsSuggestions = false;
  bool _ended = false;
  Timer? _formulas;

  /// How long an answer's end waits for its formulas at most.
  static const _formulaWait = Duration(seconds: 1);

  @override
  void initState() {
    super.initState();
    answerKeeper
      ..awaitsFormulas = answerRuns(widget)
      ..drawsAtOnce = answerRuns(widget)
      ..onText = _tellText
      ..addListener(_nothingLeft);
    comesOnScreen();
    if (answerRuns(widget)) return;
    // Its text says what it lacks as it is built.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted || answerKeeper.isWhole || answerRuns(widget)) return;
      _ended = true;
      _tellText();
    });
  }

  /// The row is built for its answer now: what that has already is not new.
  /// In a row that had [another] it comes with the next frame.
  void comesOnScreen({bool another = false}) {
    answerKeeper.isOnScreen = false;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (another) return comesOnScreen();
      answerKeeper.isOnScreen = true;
    });
  }

  void _tellText() {
    if (!mounted || !_ended) return;
    AnswerComesNotification(
      context,
      hasText: answerKeeper.hasText,
    ).dispatch(context);
  }

  @override
  void dispose() {
    _formulas?.cancel();
    answerKeeper.dispose();
    super.dispose();
  }

  /// Follows the answer from [ran] to whether it still [runs]. Its stream can
  /// be [closed] only after that.
  void followAnswerEnd({
    required bool ran,
    required bool runs,
    required bool closed,
  }) {
    if (runs) {
      _ended = holdsSuggestions = false;
      _formulas?.cancel();
      answerKeeper
        ..awaitsFormulas = true
        ..drawsAtOnce = true;
      return;
    }
    answerKeeper.drawsAtOnce = false;
    if (!ran && !closed) return;
    _ended = true;
    if (ran) {
      holdsSuggestions = true;
      _formulas = Timer(_formulaWait, answerKeeper.stopAwaitingFormulas);
    }
    _laidOutNext();
  }

  /// The whole row, not its buttons alone: the text above them may only now
  /// find that it takes several frames.
  void _nothingLeft() {
    if (!mounted) return;
    setState(() {});
    _laidOutNext();
  }

  /// Once the frame to come has laid out what there is now.
  void _laidOutNext() {
    if (!_ended) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_ended || !answerKeeper.isWhole) return;
      _formulas?.cancel();
      answerKeeper.stopAwaitingFormulas();
      AnswerWholeNotification(context).dispatch(context);
      if (holdsSuggestions) setState(() => holdsSuggestions = false);
    });
  }
}
