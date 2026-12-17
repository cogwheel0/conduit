import 'dart:async';

import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/external_link_launcher.dart';
import '../../../shared/widgets/assistant_detail_header.dart';
import '../../../shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import 'unlisted_chat_navigation.dart';

/// What the transcript draws for [message] in place of the user's bubble
/// when Open WebUI's server wrote it (a sub-agent's report, a timer that
/// fired, a message another chat sent); null for any other message.
Widget? serverWrittenRowsFor(ChatMessage message) {
  final rows = serverWrittenRows(message);
  return rows == null ? null : ServerWrittenRows(rows: rows);
}

/// A message Open WebUI's server wrote, as its web client draws it: a quiet
/// line for each report, timer or message, collapsed, that opens to what it
/// holds. It offers no action; an opened report links to the sub-agent's own
/// chat (Thread), as the web's Open thread does.
class ServerWrittenRows extends ConsumerWidget {
  const ServerWrittenRows({
    super.key,
    required this.rows,
    this.onLinkTap,
    this.onOpenChat,
  });

  final List<ServerWrittenRow> rows;

  /// Opens a report's sub-agent chat ([ServerWrittenRow.chatId]); by
  /// default on the chat page, read-only ([openSubAgentChat]).
  final void Function(ServerWrittenRow row)? onOpenChat;

  /// Opens a link in an opened row; by default as a reply's links open
  /// ([launchExternalLink]: allowlisted schemes only).
  final void Function(String url, String title)? onLinkTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final (index, row) in rows.indexed)
        _ServerWrittenRow(
          key: ValueKey<int>(index),
          row: row,
          onLinkTap:
              onLinkTap ??
              (url, _) => launchExternalLink(url, scope: 'chat/server-written'),
          onOpenChat:
              onOpenChat ??
              (row) => unawaited(openSubAgentChat(context, ref, row)),
        ),
    ],
  );
}

class _ServerWrittenRow extends StatefulWidget {
  const _ServerWrittenRow({
    super.key,
    required this.row,
    required this.onLinkTap,
    required this.onOpenChat,
  });

  final ServerWrittenRow row;
  final void Function(String url, String title) onLinkTap;
  final void Function(ServerWrittenRow row) onOpenChat;

  @override
  State<_ServerWrittenRow> createState() => _ServerWrittenRowState();
}

class _ServerWrittenRowState extends State<_ServerWrittenRow> {
  bool _open = false;

  void _toggle() => setState(() => _open = !_open);

  String _line(AppLocalizations l10n) {
    final row = widget.row;
    String oneLine(String text) => text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return switch (row.kind) {
      ServerWrittenKind.subagent => [
        switch (row.outcome) {
          SubAgentOutcome.finished => l10n.subAgentFinished,
          SubAgentOutcome.stopped => l10n.subAgentStopped,
          _ => l10n.subAgentFailed,
        },
        row.title,
        if (row.duration.isNotEmpty) row.duration,
      ].join(' · '),
      ServerWrittenKind.timer => '${l10n.chatTimer} · ${oneLine(row.body)}',
      ServerWrittenKind.message => '${row.title} · ${oneLine(row.body)}',
    };
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final opens = row.body.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(bottom: Spacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: opens,
            expanded: opens ? _open : null,
            // Reached and opened from a keyboard or a switch too.
            child: FocusableActionDetector(
              enabled: opens,
              mouseCursor: opens ? SystemMouseCursors.click : MouseCursor.defer,
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    _toggle();
                    return null;
                  },
                ),
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: opens ? _toggle : null,
                child: AssistantDetailHeader(
                  title: _line(AppLocalizations.of(context)!),
                  showShimmer: false,
                  showChevron: opens,
                  useInlineChevron: true,
                  isExpanded: _open,
                ),
              ),
            ),
          ),
          if (_open)
            Padding(
              padding: const EdgeInsets.only(top: Spacing.xs),
              child: row.kind == ServerWrittenKind.timer
                  ? Text(row.body)
                  : ConduitMarkdownWidget(
                      data: row.body,
                      onLinkTap: widget.onLinkTap,
                    ),
            ),
          if (_open && row.chatId != null)
            _Link(
              label: AppLocalizations.of(context)!.thread,
              onTap: () => widget.onOpenChat(row),
            ),
        ],
      ),
    );
  }
}

/// A quiet text control under an opened row, reached from a keyboard too.
class _Link extends StatelessWidget {
  const _Link({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    child: FocusableActionDetector(
      mouseCursor: SystemMouseCursors.click,
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            onTap();
            return null;
          },
        ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: TouchTarget.minimum),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            widthFactor: 1,
            child: Text(
              label,
              style: AppTypography.bodySmallStyle.copyWith(
                color: context.conduitTheme.textSecondary,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
