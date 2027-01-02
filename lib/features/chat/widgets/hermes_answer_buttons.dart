import 'package:conduit_core/features/hermes/services/hermes_answer_choices.dart'
    show hermesAnswersChosen;
import 'package:conduit_markdown/conduit_markdown.dart'
    show HermesLineQuestion;
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import 'choice_row.dart';

/// The answers to a question Hermes asks in its answer, each a tap that sends
/// its words. Where it takes several, they are chosen first, and sent together.
class HermesAnswerButtons extends StatefulWidget {
  const HermesAnswerButtons({
    super.key,
    required this.question,
    required this.onAnswer,
  });

  final HermesLineQuestion question;

  /// Sends the words, and says whether the chat took them.
  final Future<bool> Function(String words) onAnswer;

  @override
  State<HermesAnswerButtons> createState() => _HermesAnswerButtonsState();
}

class _HermesAnswerButtonsState extends State<HermesAnswerButtons> {
  var _sent = false;

  /// Kept by the page: the answer is built anew when it scrolls back into view.
  late final Set<String> _chosen;

  @override
  void initState() {
    super.initState();
    _chosen =
        PageStorage.maybeOf(context)?.readState(context, identifier: widget.key)
            as Set<String>? ??
        {};
  }

  void _choose(String words) {
    setState(() => _chosen.remove(words) || _chosen.add(words));
    PageStorage.maybeOf(
      context,
    )?.writeState(context, _chosen, identifier: widget.key);
  }

  Future<void> _answer(String words) async {
    if (_sent) return;
    setState(() => _sent = true);
    final taken = await widget.onAnswer(words);
    // Once it is taken, the question is answered and these go.
    if (!taken && mounted) setState(() => _sent = false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final (:options, :danger, :several) = widget.question;
    if (several) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final words in options)
            ChoiceRow(
              label: words,
              multiSelect: true,
              selected: _chosen.contains(words),
              onTap: _sent ? null : () => _choose(words),
            ),
          const SizedBox(height: Spacing.xs),
          ConduitButton(
            text: l10n.send,
            isCompact: true,
            isSecondary: true,
            onPressed: _sent || _chosen.isEmpty
                ? null
                : () => _answer(hermesAnswersChosen(options, _chosen)),
          ),
        ],
      );
    }
    return Wrap(
      spacing: Spacing.sm,
      runSpacing: Spacing.sm,
      children: [
        for (final (index, words) in (options.isEmpty
                ? [l10n.openWebUiElicitationYes, l10n.openWebUiElicitationNo]
                : options)
            .indexed)
          ConduitButton(
            text: words,
            isCompact: true,
            isSecondary: true,
            isDestructive: danger && options.isEmpty && index == 0,
            onPressed: _sent ? null : () => _answer(words),
          ),
      ],
    );
  }
}
