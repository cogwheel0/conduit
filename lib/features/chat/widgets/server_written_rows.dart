import 'dart:async';

import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/assistant_detail_header.dart';
import '../../../shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveSelectionArea;
import '../services/message_link_opener.dart';
import 'unlisted_chat_navigation.dart';

/// What the transcript draws for [message] in place of the user's bubble
/// when Open WebUI's server wrote it (a sub-agent's report, a timer that
/// fired, a message another chat sent, a command's result); null for any
/// other message.
Widget? serverWrittenRowsFor(ChatMessage message) {
  final rows = serverWrittenRows(message);
  return rows == null ? null : ServerWrittenRows(rows: rows);
}

/// A message Open WebUI's server wrote, as its web client draws it: a quiet
/// line for each report, timer, message or command, collapsed, that opens to
/// what it holds. It offers no action; an opened report links to the
/// sub-agent's own chat (Thread), as the web's Open thread does.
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
  /// ([openMessageLink]).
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
              (url, _) => unawaited(
                openMessageLink(
                  context,
                  ref,
                  url,
                  scope: 'chat/server-written',
                ),
              ),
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
      ServerWrittenKind.process => [
        switch (row.outcome) {
          SubAgentOutcome.finished => l10n.commandFinished,
          SubAgentOutcome.lost => l10n.commandLost,
          _ => l10n.commandFailed,
        },
        oneLine(row.title),
        ?row.exitCode?.toString(),
      ].join(' · '),
    };
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final command = row.kind == ServerWrittenKind.process;
    final hasBody = command || row.body.trim().isNotEmpty;
    // A report that names its chat opens to its Thread, with no result too.
    final opens = hasBody || row.chatId != null;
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
          if (_open && hasBody)
            Padding(
              padding: const EdgeInsets.only(top: Spacing.xs),
              child: switch (row.kind) {
                ServerWrittenKind.timer => Text(row.body),
                ServerWrittenKind.process => CommandOutputBox(
                  output: row.body.isEmpty
                      ? AppLocalizations.of(context)!.commandNoOutput
                      : row.body,
                ),
                _ => ConduitMarkdownWidget(
                  data: row.body,
                  onLinkTap: widget.onLinkTap,
                ),
              },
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

/// A line under an opened row, drawn as the row's own title is (its type and
/// ink, for the word and the arrow up and out alike: it opens another chat),
/// reached from a keyboard too.
class _Link extends StatelessWidget {
  const _Link({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final style = AssistantDetailHeader.titleStyle(context);
    return Semantics(
      button: true,
      label: label,
      // The glyph is left unread, so the node carries the tap itself.
      excludeSemantics: true,
      onTap: onTap,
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
            constraints: const BoxConstraints(
              minHeight: TouchTarget.minimum,
              minWidth: TouchTarget.minimum,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: 1,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label, style: style),
                  const SizedBox(width: Spacing.xs),
                  Icon(
                    UiUtils.openChatIcon,
                    size: style.fontSize,
                    color: style.color,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A command's output, as the program printed it, in a fixed width: as tall
/// as it is up to [maxHeight], past which it scrolls on its own, so the
/// answer below stays in reach. A drag that runs past the box's top or bottom
/// moves the transcript on. Its text can be selected and copied, all of it.
///
/// It is one paragraph, laid out once when the row opens: in a box that
/// scrolls, the transcript row no longer grows with it, and a scroll frame
/// paints only what shows.
class CommandOutputBox extends StatelessWidget {
  const CommandOutputBox({super.key, required this.output});

  final String output;

  /// The tallest the box grows, as the Mac's output boxes.
  static const double maxHeight = 320;

  /// The most of an output laid out: the server keeps this much by default
  /// (`TOOL_OUTPUT_MAX_CHARS`). Of a longer one, with that limit turned off,
  /// the box shows the end, from a line's start, after "…".
  static const int shownAtMost = 100000;

  /// [output], or its end when it is longer than [shownAtMost].
  static String shown(String output) {
    if (output.length <= shownAtMost) return output;
    var from = output.length - shownAtMost;
    final line = output.indexOf('\n', from);
    if (line != -1 && line - from < 1000) {
      from = line + 1;
    } else if (_lowSurrogate(output.codeUnitAt(from))) {
      from++;
    }
    return '…\n${output.substring(from)}';
  }

  static bool _lowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

  /// Hands a drag the box can't follow any further to the transcript.
  static bool _handOff(
    BuildContext context,
    OverscrollNotification notification,
  ) {
    if (notification.depth != 0 || notification.dragDetails == null) {
      return false;
    }
    final outer = Scrollable.maybeOf(context)?.position;
    if (outer == null || outer.axis != notification.metrics.axis) return false;
    final flipped =
        axisDirectionIsReversed(outer.axisDirection) !=
        axisDirectionIsReversed(notification.metrics.axisDirection);
    outer.pointerScroll(
      flipped ? -notification.overscroll : notification.overscroll,
    );
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<OverscrollNotification>(
      onNotification: (notification) => _handOff(context, notification),
      child: AdaptiveSelectionArea(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: maxHeight),
          child: SingleChildScrollView(
            physics: const ClampingScrollPhysics(),
            child: Text(shown(output), style: AppTypography.codeStyle),
          ),
        ),
      ),
    );
  }
}
