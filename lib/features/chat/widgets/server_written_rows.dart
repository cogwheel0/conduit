import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/services.dart' show SystemMouseCursors;
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/external_link_launcher.dart';
import '../../../shared/widgets/assistant_detail_header.dart';
import '../../../shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveSelectionArea;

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
/// what it holds. It offers no action.
class ServerWrittenRows extends StatelessWidget {
  const ServerWrittenRows({super.key, required this.rows, this.onLinkTap});

  final List<ServerWrittenRow> rows;

  /// Opens a link in an opened row; by default as a reply's links open
  /// ([launchExternalLink]: allowlisted schemes only).
  final void Function(String url, String title)? onLinkTap;

  @override
  Widget build(BuildContext context) => Column(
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
        ),
    ],
  );
}

class _ServerWrittenRow extends StatefulWidget {
  const _ServerWrittenRow({
    super.key,
    required this.row,
    required this.onLinkTap,
  });

  final ServerWrittenRow row;
  final void Function(String url, String title) onLinkTap;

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
          null => l10n.commandLost,
          _ => l10n.commandFailed,
        },
        oneLine(row.title),
        if (row.duration.isNotEmpty) row.duration,
      ].join(' · '),
    };
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final command = row.kind == ServerWrittenKind.process;
    final opens = command || row.body.trim().isNotEmpty;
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
        ],
      ),
    );
  }
}

/// A command's output, as the program printed it, in a fixed width: as tall
/// as it is up to [maxHeight], past which it scrolls on its own, so the
/// answer below stays in reach. A drag that runs past the box's top or bottom
/// moves the transcript on. Its text can be selected and copied.
class CommandOutputBox extends StatefulWidget {
  const CommandOutputBox({super.key, required this.output});

  final String output;

  /// The tallest the box grows, as the Mac's output boxes.
  static const double maxHeight = 320;

  /// Output up to this many characters is laid out whole; a longer one (up
  /// to 100,000 by the server's default) is built a line at a time where it
  /// shows, so opening it costs what is on screen.
  static const int laidOutWhole = 4000;

  /// A longer line is built in pieces of this many characters.
  static const int _piece = 1000;

  @override
  State<CommandOutputBox> createState() => _CommandOutputBoxState();
}

class _CommandOutputBoxState extends State<CommandOutputBox> {
  late List<String> _pieces;

  @override
  void initState() {
    super.initState();
    _pieces = _split(widget.output);
  }

  @override
  void didUpdateWidget(CommandOutputBox old) {
    super.didUpdateWidget(old);
    if (old.output != widget.output) _pieces = _split(widget.output);
  }

  static List<String> _split(String output) {
    if (output.length <= CommandOutputBox.laidOutWhole) return const [];
    return [
      for (final line in output.split('\n'))
        if (line.length <= CommandOutputBox._piece)
          line
        else
          for (var at = 0; at < line.length; at += CommandOutputBox._piece)
            line.substring(
              at,
              (at + CommandOutputBox._piece).clamp(0, line.length),
            ),
    ];
  }

  /// Hands a drag the box can't follow any further to the transcript.
  bool _handOff(OverscrollNotification notification) {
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
    final style = AppTypography.codeStyle;
    const physics = ClampingScrollPhysics();
    return NotificationListener<OverscrollNotification>(
      onNotification: _handOff,
      child: AdaptiveSelectionArea(
        child: _pieces.isEmpty
            ? ConstrainedBox(
                constraints: const BoxConstraints(
                  maxHeight: CommandOutputBox.maxHeight,
                ),
                child: SingleChildScrollView(
                  physics: physics,
                  child: Text(widget.output, style: style),
                ),
              )
            : SizedBox(
                height: CommandOutputBox.maxHeight,
                child: ListView.builder(
                  physics: physics,
                  padding: EdgeInsets.zero,
                  itemCount: _pieces.length,
                  itemBuilder: (context, index) =>
                      Text(_pieces[index], style: style),
                ),
              ),
      ),
    );
  }
}
