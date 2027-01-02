import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../chat/services/voice_input_service.dart'
    show accountComposerSpeech;
import '../../chat/providers/composer_draft_provider.dart';
import '../../chat/widgets/modern_chat_input.dart';

/// [channelAcceptsPosts] for channel [channelId], read with [read]
/// (`ref.watch` in a build, `ref.read` in a callback).
bool? channelAcceptsPostsHere(
  T Function<T>(ProviderListenable<T>) read,
  String channelId,
) => channelAcceptsPosts(
  channelId,
  active: read(activeChannelProvider),
  listed: read(channelsListProvider).value,
  userId: read(currentUserProvider2)?.id,
);

/// Puts the cursor behind the words of the message box within [composer], with the
/// keyboard: also where the box has it already and the keyboard is put away.
void writeInMessageBox(BuildContext composer) {
  void visit(Element element) {
    if (element case StatefulElement(state: final EditableTextState field)) {
      final words = field.widget.controller;
      words.selection = TextSelection.collapsed(offset: words.text.length);
      field.requestKeyboard();
    } else {
      element.visitChildElements(visit);
    }
  }

  composer.visitChildElements(visit);
}

/// The open channel's composer, or the "Read-only" notice in its place where
/// the user may not post ([channelAcceptsPosts]). Until either the channel or
/// its list row has come, the composer takes no input and offers no
/// attachment, unless the channel could not be read ([lookupFailed]): only
/// what is known takes posting away.
class ChannelComposer extends ConsumerWidget {
  const ChannelComposer({
    super.key,
    required this.channelId,
    required this.onSendMessage,
    required this.placeholder,
    required this.overflowButtonBuilder,
    this.lookupFailed = false,
    this.replyTo,
    this.replyIsGone = false,
    this.onClearReply,
  });

  final String channelId;

  /// Posts the text; the composer keeps it until this answers true.
  final Future<bool> Function(String) onSendMessage;
  final String placeholder;
  final Widget Function(double size) overflowButtonBuilder;
  final bool lookupFailed;

  /// The message a post would reply to: its banner shows only while the
  /// channel takes posts.
  final ChannelMessage? replyTo;

  /// It was deleted: a post answers nothing then.
  final bool replyIsGone;
  final VoidCallback? onClearReply;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accepts = channelAcceptsPostsHere(ref.watch, channelId);
    final enabled = accepts ?? lookupFailed;
    final input = ChannelReadOnlyGate(
      accepts: accepts,
      input: (onHasWords) => ProviderScope(
        overrides: [
          ...accountComposerSpeech(ref),
          composerDraftContextProvider.overrideWithValue(
            channelDraftContext(ref.watch, channelId: channelId),
          ),
        ],
        child: ModernChatInput(
          onSendMessage: onSendMessage,
          onPostDraft: onSendMessage,
          onHasWords: onHasWords,
          placeholder: placeholder,
          // The input's own button honours `enabled`; this one would not.
          overflowButtonBuilder: accepts == false
              ? noComposerOverflowButton
              : enabled
              ? overflowButtonBuilder
              : null,
          bottomPadding: 0,
          enabled: accepts != null || lookupFailed,
          canSend: accepts != false,
        ),
      ),
    );
    final reply = replyTo;
    // One shape whatever the banner does: the input keeps its place, and so
    // its draft and focus.
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (reply != null && enabled)
          _ReplyBanner(reply, isGone: replyIsGone, onClear: onClearReply)
        else
          const SizedBox.shrink(),
        input,
      ],
    );
  }
}

/// In a box that takes no posts. Without a builder the box would have the
/// button of a chat's.
Widget noComposerOverflowButton(double size) => const SizedBox.shrink();

/// A message box, or [ChannelReadOnlyNotice] in its place while [accepts] is
/// false. A box that holds words as that becomes so stays under the notice
/// until they are gone: the server may have refused them, and nobody else has
/// them.
class ChannelReadOnlyGate extends StatefulWidget {
  const ChannelReadOnlyGate({
    super.key,
    required this.accepts,
    required this.input,
  });

  final bool? accepts;
  final Widget Function(ValueChanged<bool> onHasWords) input;

  @override
  State<ChannelReadOnlyGate> createState() => _ChannelReadOnlyGateState();
}

class _ChannelReadOnlyGateState extends State<ChannelReadOnlyGate> {
  bool _words = false;

  void _onHasWords(bool words) {
    if (words == _words) return;
    _words = words;
    if (mounted && widget.accepts == false) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final readOnly = widget.accepts == false;
    if (readOnly && !_words) return const ChannelReadOnlyNotice();
    // One shape with and without the notice: the box keeps its words.
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (readOnly)
          const Padding(
            padding: EdgeInsets.only(bottom: Spacing.sm),
            child: ChannelReadOnlyNotice(),
          )
        else
          const SizedBox.shrink(),
        RepaintBoundary(child: widget.input(_onHasWords)),
      ],
    );
  }
}

class _ReplyBanner extends StatelessWidget {
  const _ReplyBanner(this.message, {required this.isGone, this.onClear});

  final ChannelMessage message;
  final bool isGone;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      color: theme.surfaceContainer,
      child: Row(
        children: [
          Icon(Icons.reply, size: 16, color: theme.textSecondary),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Semantics(
              liveRegion: isGone,
              child: Text(
                isGone
                    ? l10n.replyMessageDeleted
                    : l10n.replyingToUser(message.userName),
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.textSecondary,
                ),
                maxLines: isGone ? null : 1,
                overflow: isGone ? null : TextOverflow.ellipsis,
              ),
            ),
          ),
          ConduitIconButton(
            icon: Icons.close,
            iconColor: theme.textSecondary,
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onClear,
            isCompact: true,
          ),
        ],
      ),
    );
  }
}

/// Stands where a message box would, in a channel and in its threads.
class ChannelReadOnlyNotice extends StatelessWidget {
  const ChannelReadOnlyNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Container(
      key: const ValueKey<String>('channel-read-only-notice'),
      margin: const EdgeInsets.symmetric(horizontal: Spacing.md),
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Row(
        children: [
          Icon(
            context.usesCupertinoChrome
                ? CupertinoIcons.eye
                : Icons.visibility_outlined,
            size: IconSize.sm,
            color: theme.iconSecondary,
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Text(
              AppLocalizations.of(context)!.readOnly,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
