import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit_core/features/hermes/models/hermes_shown.dart';
import 'package:conduit_core/features/hermes/providers/hermes_is_here.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';

/// What a Hermes agent wanted to show beside the chat, a line for each. The
/// model was told that it is open. A web page opens on a tap, through
/// [onOpen]; what is on Hermes's computer can only be copied. Nothing for an
/// answer that isn't Hermes's.
class HermesShownLines extends ConsumerStatefulWidget {
  const HermesShownLines({
    super.key,
    required this.message,
    required this.onOpen,
  });

  final ChatMessage message;

  /// Opens an address as a link in the answer.
  final ValueChanged<String> onOpen;

  @override
  ConsumerState<HermesShownLines> createState() => _HermesShownLinesState();
}

class _HermesShownLinesState extends ConsumerState<HermesShownLines> {
  // Read again only when a tool reports, not with each token.
  late List<HermesShown> _shown = hermesShown(widget.message.statusHistory);

  @override
  void didUpdateWidget(HermesShownLines oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(
      oldWidget.message.statusHistory,
      widget.message.statusHistory,
    )) {
      _shown = hermesShown(widget.message.statusHistory);
    }
  }

  @override
  Widget build(BuildContext context) {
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
            style: AppTypography.labelStyle.copyWith(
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
    final words = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: TouchTarget.minimum),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // First and whole, so that it can be judged before it is opened.
          Text(
            shown.target,
            textDirection: TextDirection.ltr,
            style: AppTypography.labelStyle.copyWith(
              color: opens ? theme.accentText : theme.textPrimary,
            ),
          ),
          if (shown.label.isNotEmpty)
            Text(
              shown.label,
              style: AppTypography.labelStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          if (place == HermesShownPlace.hermesComputer)
            Text(
              l10n.hermesShownOnItsComputer,
              style: AppTypography.labelStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
        ],
      ),
    );
    return Row(
      children: [
        Flexible(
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
        Semantics(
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
