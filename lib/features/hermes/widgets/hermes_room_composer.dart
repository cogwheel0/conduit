import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import 'hermes_room_avatars.dart';

/// A room's message field: @mention completion for its bots, Send, and
/// Stop while the room works and nothing is typed.
class HermesRoomComposer extends StatefulWidget {
  const HermesRoomComposer({
    super.key,
    required this.members,
    required this.words,
    required this.onTyped,
    required this.onSend,
    this.onStop,
    this.enabled = true,
  });

  final List<HermesRoomMember> members;

  /// What was typed here before; a key for each room gives each its own.
  final Future<String> Function() words;

  /// What is in the field now.
  final ValueChanged<String> onTyped;

  /// Takes the words, which leave the field at once.
  final ValueChanged<String> onSend;

  /// Stops the room's work; shown instead of Send while nothing is typed.
  final VoidCallback? onStop;
  final bool enabled;

  @override
  State<HermesRoomComposer> createState() => _HermesRoomComposerState();
}

class _HermesRoomComposerState extends State<HermesRoomComposer> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  HermesRoomMentionQuery? _mention;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    unawaited(_bring());
  }

  String _known = '';

  Future<void> _bring() async {
    final words = await widget.words();
    // Not over what was typed meanwhile.
    if (!mounted || words.isEmpty || _controller.text.isNotEmpty) return;
    _known = words;
    _controller.text = words;
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (_controller.text != _known) {
      _known = _controller.text;
      widget.onTyped(_known);
    }
    final selection = _controller.selection;
    final mention = selection.isValid && selection.isCollapsed
        ? hermesRoomMentionQuery(_controller.text, selection.baseOffset)
        : null;
    setState(() => _mention = mention);
  }

  void _insert(String handle) {
    final mention = _mention;
    if (mention == null) return;
    final next = insertHermesRoomMention(
      _controller.text,
      mention,
      _controller.selection.baseOffset,
      handle,
    );
    _controller.value = TextEditingValue(
      text: next.text,
      selection: TextSelection.collapsed(offset: next.caret),
    );
    _focus.requestFocus();
  }

  ({String? send, bool stop}) get _actions => hermesRoomComposerActions(
    draft: _controller.text,
    enabled: widget.enabled,
    canStop: widget.onStop != null,
  );

  void _send() {
    final text = _actions.send;
    if (text == null) return;
    widget.onSend(text);
    _controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final actions = _actions;
    final targets = hermesRoomMentionTargets(
      widget.members,
      _mention,
      enabled: widget.enabled,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (targets.members.isNotEmpty || targets.everyone)
          Container(
            key: const ValueKey<String>('hermes-room-mentions'),
            margin: const EdgeInsets.only(bottom: Spacing.xs),
            padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
            decoration: BoxDecoration(
              color: theme.surfaceBackground,
              borderRadius: BorderRadius.circular(AppBorderRadius.card),
              border: Border.all(color: theme.cardBorder),
              boxShadow: ConduitShadows.card(context),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final member in targets.members)
                  _MentionRow(
                    key: ValueKey<String>(
                      'hermes-room-mention-${member.handle}',
                    ),
                    leading: HermesRoomMemberAvatar(member: member, size: 24),
                    title: member.name,
                    handle: member.handle,
                    onTap: () => _insert(member.handle),
                  ),
                if (targets.everyone)
                  _MentionRow(
                    key: const ValueKey<String>('hermes-room-mention-everyone'),
                    leading: Icon(
                      Icons.groups_outlined,
                      size: 24,
                      color: theme.iconSecondary,
                    ),
                    title: l10n.hermesRoomEveryone,
                    handle: 'everyone',
                    onTap: () => _insert('everyone'),
                  ),
              ],
            ),
          ),
        Container(
          padding: const EdgeInsets.fromLTRB(
            Spacing.md,
            Spacing.xs,
            Spacing.xs,
            Spacing.xs,
          ),
          decoration: BoxDecoration(
            color: theme.inputBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.card),
            border: Border.all(color: theme.inputBorder),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
                  child: Shortcuts(
                    shortcuts: const {
                      SingleActivator(LogicalKeyboardKey.enter, meta: true):
                          _SendIntent(),
                      SingleActivator(LogicalKeyboardKey.enter, control: true):
                          _SendIntent(),
                    },
                    child: Actions(
                      actions: {
                        _SendIntent: CallbackAction<_SendIntent>(
                          onInvoke: (_) => _send(),
                        ),
                      },
                      child: AdaptiveTextField(
                        key: const ValueKey<String>('hermes-room-composer'),
                        controller: _controller,
                        focusNode: _focus,
                        placeholder: l10n.hermesRoomMessageHint,
                        enabled: widget.enabled,
                        minLines: 1,
                        maxLines: 6,
                        keyboardType: TextInputType.multiline,
                        textCapitalization: TextCapitalization.sentences,
                        style: AppTypography.chatMessageStyle.copyWith(
                          color: theme.textPrimary,
                        ),
                        padding: EdgeInsets.zero,
                        cupertinoDecoration: const BoxDecoration(),
                        decoration: context.conduitInputStyles
                            .borderless()
                            .copyWith(
                              isCollapsed: true,
                              contentPadding: EdgeInsets.zero,
                            ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: Spacing.xs),
              if (actions.stop)
                ConduitIconButton(
                  key: const ValueKey<String>('hermes-room-stop'),
                  icon: Icons.stop_rounded,
                  tooltip: l10n.hermesRoomStopWork,
                  isActive: true,
                  isCompact: true,
                  onPressed: widget.onStop,
                )
              else
                ConduitIconButton(
                  key: const ValueKey<String>('hermes-room-send'),
                  icon: Icons.arrow_upward_rounded,
                  tooltip: l10n.send,
                  isActive: _controller.text.trim().isNotEmpty,
                  isCompact: true,
                  onPressed: actions.send != null ? _send : null,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SendIntent extends Intent {
  const _SendIntent();
}

class _MentionRow extends StatelessWidget {
  const _MentionRow({
    super.key,
    required this.leading,
    required this.title,
    required this.handle,
    required this.onTap,
  });

  final Widget leading;
  final String title;
  final String handle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.md,
          vertical: Spacing.xs,
        ),
        child: Row(
          children: [
            leading,
            const SizedBox(width: Spacing.sm),
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.standard.copyWith(
                  color: theme.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: Spacing.xs),
            Text(
              '@$handle',
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
