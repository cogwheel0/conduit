import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' show max;

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageByIdProvider;
import 'package:conduit_core/features/hermes/models/hermes_shown.dart';
import 'package:conduit_core/features/hermes/providers/hermes_is_here.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';

/// What a Hermes agent wanted to show beside the chat, a line for each, under the
/// last message of its answer. The
/// model was told that it is open. A web page opens on a tap, through
/// [onOpen]; what is on Hermes's computer can only be copied. Nothing for an
/// answer that isn't Hermes's.
class HermesShownLines extends ConsumerStatefulWidget {
  const HermesShownLines({
    super.key,
    required this.message,
    this.answerIds,
    required this.onOpen,
  });

  final ChatMessage message;

  /// The messages of the answer that ends with [message], none where it goes on
  /// below. Null for [message] alone.
  final List<String>? answerIds;

  /// Opens an address as a link in the answer.
  final ValueChanged<String> onOpen;

  @override
  ConsumerState<HermesShownLines> createState() => _HermesShownLinesState();
}

class _HermesShownLinesState extends ConsumerState<HermesShownLines> {
  // What [_shown] was read from: a tool's report makes another list, a token none.
  List<List<ChatStatusUpdate>> _tools = const [];
  List<HermesShown> _shown = const [];

  @override
  Widget build(BuildContext context) {
    final tools = switch (widget.answerIds) {
      null => [widget.message.statusHistory],
      final ids => [
        for (final id in ids)
          ?ref.watch(
            chatMessageByIdProvider(id).select((row) => row?.statusHistory),
          ),
      ],
    };
    if (!listEquals(tools, _tools)) {
      _tools = tools;
      _shown = hermesShown(tools.expand((reported) => reported));
    }
    if (_shown.isEmpty ||
        !ref.watch(
          activeConversationProvider.select(
            (chat) => isAnswerOfHermes(chat, widget.message),
          ),
        )) {
      return const SizedBox.shrink();
    }
    final hermesIsHere = ref.watch(hermesIsHereProvider);
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            AppLocalizations.of(context)!.hermesWantedToShow,
            style: AppTypography.bodySmallStyle.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
          for (final shown in _shown)
            _Line(
              key: ValueKey(shown.target),
              shown: shown,
              place: hermesShownPlace(shown.target, hermesIsHere: hermesIsHere),
              onOpen: () => widget.onOpen(shown.target),
            ),
        ],
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line({
    super.key,
    required this.shown,
    required this.place,
    required this.onOpen,
  });

  final HermesShown shown;
  final HermesShownPlace place;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final opens = place == HermesShownPlace.web;
    final address = AppTypography.bodyMediumStyle.copyWith(
      color: opens ? theme.accentText : theme.textPrimary,
      // As a link in the answer's text: some palettes have no colour for one.
      decoration: opens ? TextDecoration.underline : null,
      decorationColor: opens ? theme.accentText : null,
    );
    // Copy stands beside the address's first line, in a full touch target, and
    // the room that takes parts the entries from each other.
    final firstLine =
        MediaQuery.textScalerOf(context).scale(address.fontSize!) *
        (address.height ?? 1.3);
    final room = (TouchTarget.minimum - firstLine) / 2;
    final words = Padding(
      padding: EdgeInsets.symmetric(vertical: max(room, Spacing.sm)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // First and whole, so that it can be judged before it is opened.
          Text(
            shown.target,
            textDirection: TextDirection.ltr,
            // On the side its label is on, also where the app reads from the
            // right.
            textAlign: Directionality.of(context) == TextDirection.rtl
                ? TextAlign.right
                : TextAlign.left,
            style: address,
          ),
          if (shown.label.isNotEmpty)
            Text(
              shown.label,
              style: AppTypography.bodyMediumStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          if (place == HermesShownPlace.hermesComputer)
            Text(
              l10n.hermesShownOnItsComputer,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
        ],
      ),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          // No wider than its words, so that a tap beside them opens nothing.
          child: Align(
            alignment: AlignmentDirectional.topStart,
            heightFactor: 1,
            child: !opens
                ? words
                : MergeSemantics(
                    child: Semantics(
                      link: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onOpen,
                        child: words,
                      ),
                    ),
                  ),
          ),
        ),
        Padding(
          padding: EdgeInsets.only(top: max(0, Spacing.sm - room)),
          child: Semantics(
            container: true,
            button: true,
            // The address, too: there can be several Copy under each other.
            label: '${l10n.copy}, ${shown.target}',
            excludeSemantics: true,
            onTap: () => unawaited(_copy(context)),
            child: ConduitIconButton(
              tooltip: l10n.copy,
              isCompact: true,
              icon: Platform.isIOS
                  ? CupertinoIcons.doc_on_doc
                  : Icons.content_copy_outlined,
              onPressed: () => unawaited(_copy(context)),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: shown.target));
    if (!context.mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.copiedToClipboard,
      type: AdaptiveSnackBarType.success,
    );
  }
}
