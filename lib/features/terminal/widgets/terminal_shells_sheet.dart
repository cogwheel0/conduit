import 'dart:async';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_coordinator.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell_list.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/undisguised_name.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../../../shared/widgets/utility_components.dart';
import 'terminal_console_section.dart';
import 'terminal_section_components.dart';

/// The shells of [coordinator]'s page that run on the server, whether or not
/// the page shows one, and those of the account's other chats: each to open
/// there, or to end.
Future<void> showTerminalShellsSheet(
  BuildContext context,
  TerminalCoordinator coordinator,
) async {
  final page = coordinator.shellsPage;
  if (page == null) return;
  await ThemedSheets.showSurface<void>(
    context: context,
    routeSettings: const ClosesForChat(),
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

class _TerminalShellsSheetState extends State<TerminalShellsSheet>
    with HoldsOpen {
  List<TerminalListedShell>? _shells;
  bool _failed = false;

  /// The shell being opened, and whether the last one could not be.
  String? _opening;
  bool _notOpened = false;
  bool _left = false;
  late final StreamSubscription<void> _refused;

  /// The shells being ended, which aren't shown: several can be at once.
  final _ending = <String>{};

  @override
  bool get holdsOpen => _opening != null;

  bool get _current => widget.coordinator.shellsPage == widget.page;

  @override
  void initState() {
    super.initState();
    widget.coordinator.addListener(_pageMayHaveChanged);
    // Also of one that was ended from a list closed since.
    _refused = refusedShellEndings(
      widget.page.service,
    ).listen((_) => unawaited(_load()));
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_pageMayHaveChanged);
    unawaited(_refused.cancel());
    super.dispose();
  }

  /// This list is of one page: with another, or another account, the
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
    List<TerminalListedShell>? shells;
    try {
      shells = await widget.coordinator.listShells(widget.page);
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
  Future<void> _open(String id) async {
    setState(() {
      _opening = id;
      _notOpened = false;
    });
    final shown = await widget.coordinator.openShell(widget.page, id);
    if (!mounted) return;
    if (shown || !_current) return _close();
    setState(() {
      _opening = null;
      _notOpened = true;
    });
    await _load();
  }

  Future<void> _end(String id) async {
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
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _ending.add(id));
    bool isCurrent() => identical(
      container.read(terminalServiceProvider),
      widget.page.service,
    );
    try {
      await widget.coordinator.endShell(widget.page, id, isCurrent: isCurrent);
      _shells = [...?_shells?.where((listed) => listed.shell.id != id)];
      if (mounted) unawaited(_load());
    } on Object catch (error) {
      DebugLogger.warning(
        'a shell could not be ended',
        scope: 'terminal/shell',
        data: {'errorType': error.runtimeType.toString()},
      );
      // The row went at the press: that it is back is said wherever the person is
      // by now, but not to another account.
      final shown = mounted ? context : NavigationService.context;
      if (shown != null && shown.mounted && isCurrent()) {
        AdaptiveSnackBar.show(
          shown,
          message: l10n.terminalEndShellFailed,
          type: AdaptiveSnackBarType.error,
        );
      }
    }
    _ending.remove(id);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final shells = _shells
        ?.where((listed) => !_ending.contains(listed.shell.id))
        .toList();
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
              children: _rows(l10n, theme, shells),
            ),
          ),
        const SizedBox(height: Spacing.md),
        Text(
          [
            // The server can't tell whose the others are.
            if (widget.page.server.isDirect) l10n.terminalShellsNoteDirect,
            l10n.terminalShellsNote,
          ].join(' '),
          style: AppTypography.bodySmallStyle.copyWith(
            color: theme.textSecondary,
          ),
        ),
      ],
    );
  }

  List<Widget> _rows(
    AppLocalizations l10n,
    ConduitThemeExtension theme,
    List<TerminalListedShell> shells,
  ) {
    final own = shells.where((shell) => shell.origin == null);
    final others = shells.where((shell) => shell.origin != null);
    return [
      if (own.isEmpty) TerminalInfoCard(l10n.terminalShellsNone),
      for (final shell in own) _row(l10n, shell),
      if (others.isNotEmpty) ...[
        const SizedBox(height: Spacing.md),
        Semantics(
          header: true,
          child: Text(
            l10n.terminalShellsOtherChats,
            style: AppTypography.bodySmallStyle.copyWith(
              color: theme.textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        for (final shell in others) _row(l10n, shell),
      ],
    ];
  }

  /// The chat a shell of another page is of; null for this page's.
  String? _chatOf(AppLocalizations l10n, TerminalListedShell shell) =>
      switch (shell.origin) {
        null => null,
        TerminalShellOrigin.chat => switch (shell.title?.trim() ?? '') {
          '' => l10n.terminalShellAnotherChat,
          final title => sanitizeUtf16(undisguisedName(title)),
        },
        TerminalShellOrigin.deletedChat => l10n.terminalShellDeletedChat,
        TerminalShellOrigin.temporaryChat => l10n.temporaryChat,
        TerminalShellOrigin.noChat => l10n.terminalShellNoChat,
        TerminalShellOrigin.other => l10n.terminalShellElsewhere,
      };

  Widget _row(AppLocalizations l10n, TerminalListedShell listed) {
    final shell = listed.shell;
    final shown = shell.id == widget.coordinator.shownShellId;
    final program = shell.program?.trim() ?? '';
    final started = shell.startedAt;
    return UtilityRow(
      key: ValueKey<String>('terminal-shell-${shell.id}'),
      preserveTrailingSemantics: true,
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      onTap: shown || !listed.opens || _opening != null
          ? null
          : () => unawaited(_open(shell.id)),
      title: program.isEmpty
          ? l10n.terminalShellUnnamed
          : sanitizeUtf16(undisguisedName(program)),
      subtitle: [
        ?_chatOf(l10n, listed),
        if (started != null)
          l10n.terminalShellStarted(
            LocaleDisplayFormatters.compactRelativeTime(context, started),
          ),
        if (shown) l10n.terminalShellShown,
      ].join(' \u2022 '),
      trailing: _opening == shell.id
          ? const AdaptiveProgressIndicator()
          : TerminalEndShellButton(onPressed: () => unawaited(_end(shell.id))),
    );
  }
}
