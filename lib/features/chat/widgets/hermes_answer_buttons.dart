import 'package:conduit_markdown/conduit_markdown.dart'
    show HermesLineQuestion;
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';

/// The answers to a question Hermes asks in its answer, each a tap that sends
/// its words.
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
    final (:options, :danger, several: _) = widget.question;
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
