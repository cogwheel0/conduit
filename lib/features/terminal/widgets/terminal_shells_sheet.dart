import 'dart:async';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_coordinator.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/undisguised_name.dart';
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../../../shared/widgets/utility_components.dart';
import '../models/terminal_models.dart';
import 'terminal_console_section.dart';
import 'terminal_section_components.dart';

/// The shells of [coordinator]'s page that run on the server, whether or not
/// the page shows one: each to open there, or to end.
Future<void> showTerminalShellsSheet(
  BuildContext context,
  TerminalCoordinator coordinator,
) async {
  final page = coordinator.shellsPage;
  if (page == null) return;
  await ThemedSheets.showSurface<void>(
    context: context,
    useSafeArea: true,
    builder: (_) => TerminalShellsSheet(coordinator: coordinator, page: page),
  );
}

class TerminalShellsSheet extends StatefulWidget {
  const TerminalShellsSheet({
    required this.coordinator,
    required this.page,
    super.key,
  });

  final TerminalCoordinator coordinator;
  final TerminalShellsPage page;

  @override
  State<TerminalShellsSheet> createState() => _TerminalShellsSheetState();
}

class _TerminalShellsSheetState extends State<TerminalShellsSheet> {
  List<TerminalLiveShell>? _shells;
  bool _failed = false;

  /// The shell being opened, and whether the last one could not be.
  String? _opening;
  bool _notOpened = false;
  bool _left = false;

  bool get _current => widget.coordinator.shellsPage == widget.page;

  @override
  void initState() {
    super.initState();
    widget.coordinator.addListener(_pageMayHaveChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_pageMayHaveChanged);
    super.dispose();
  }

  /// These shells are of one page: with another, or another account, the
  /// sheet goes.
  void _pageMayHaveChanged() {
    if (!_current) _close();
  }

  void _close() {
    if (_left || !mounted) return;
    _left = true;
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  /// Counts the lists asked for: an older one's answer is dropped.
  int _round = 0;

  Future<void> _load() async {
    final round = ++_round;
    List<TerminalLiveShell>? shells;
    try {
      shells = await widget.page.service.runningShells(
        widget.page.server,
        sessionScopeId: widget.page.scope,
      );
    } on Object catch (error) {
      DebugLogger.warning(
        'shells could not be listed',
        scope: 'terminal/shell',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    if (!mounted || round != _round) return;
    if (!_current) return _close();
    setState(() {
      _shells = shells;
      _failed = shells == null;
    });
  }

  /// The list stays until the shell is there: one that isn't any more is said
  /// here, and no other opens in its place.
  Future<void> _open(TerminalLiveShell shell) async {
    setState(() {
      _opening = shell.id;
      _notOpened = false;
    });
    final shown = await widget.coordinator.openShell(widget.page, shell.id);
    if (!mounted) return;
    if (shown || !_current) return _close();
    setState(() {
      _opening = null;
      _notOpened = true;
    });
    await _load();
  }

  Future<void> _end(TerminalLiveShell shell) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.terminalEndShellTitle,
      message: l10n.terminalEndShellMessage,
      confirmText: l10n.terminalEndShell,
      isDestructive: true,
    );
    if (!confirmed || !mounted) return;
    if (!_current) return _close();
    try {
      await widget.coordinator.endShell(widget.page, shell.id);
    } on Object catch (error) {
      DebugLogger.warning(
        'a shell could not be ended',
        scope: 'terminal/shell',
        data: {'errorType': error.runtimeType.toString()},
      );
      if (mounted && _current) {
        AdaptiveSnackBar.show(
          context,
          message: l10n.terminalEndShellFailed,
          type: AdaptiveSnackBarType.error,
        );
      }
    }
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final shells = _shells;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(
            l10n.terminalShells,
            style: AppTypography.headlineSmallStyle.copyWith(
              color: theme.textPrimary,
            ),
          ),
        ),
        const SizedBox(height: Spacing.md),
        if (_notOpened) ...[
          TerminalInfoCard(l10n.terminalOpenShellFailed),
          const SizedBox(height: Spacing.sm),
        ],
        if (_failed)
          TerminalInfoCard(l10n.terminalShellsFailed)
        else if (shells == null)
          const Padding(
            padding: EdgeInsets.all(Spacing.lg),
            child: Center(child: AdaptiveProgressIndicator()),
          )
        else if (shells.isEmpty)
          TerminalInfoCard(l10n.terminalShellsNone)
        else
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [for (final shell in shells) _row(l10n, shell)],
            ),
          ),
        const SizedBox(height: Spacing.md),
        Text(
          l10n.terminalShellsNote,
          style: AppTypography.bodySmallStyle.copyWith(
            color: theme.textSecondary,
          ),
        ),
      ],
    );
  }

  Widget _row(AppLocalizations l10n, TerminalLiveShell shell) {
    final shown = shell.id == widget.coordinator.shownShellId;
    final program = shell.program?.trim() ?? '';
    final started = shell.startedAt;
    return UtilityRow(
      key: ValueKey<String>('terminal-shell-${shell.id}'),
      preserveTrailingSemantics: true,
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      onTap: shown || _opening != null ? null : () => unawaited(_open(shell)),
      title: program.isEmpty
          ? l10n.terminalShellUnnamed
          : sanitizeUtf16(undisguisedName(program)),
      subtitle: [
        if (started != null)
          l10n.terminalShellStarted(
            LocaleDisplayFormatters.compactRelativeTime(context, started),
          ),
        if (shown) l10n.terminalShellShown,
      ].join(' \u2022 '),
      trailing: _opening == shell.id
          ? const AdaptiveProgressIndicator()
          : TerminalEndShellButton(onPressed: () => unawaited(_end(shell))),
    );
  }
}
