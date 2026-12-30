import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_chat_opening.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/connection_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../chat/services/tailscale_held_answer.dart';
import 'hermes_list_load_error.dart';
import 'hermes_session_tile.dart';

/// Opens a Hermes chat called [title] on its page, which is there at once and
/// says what it waits for; [open] is tried again by itself
/// ([HermesChatOpenings]).
///
/// The chat [sessionId] already open is only brought to the front, and read
/// again behind it, as nothing of it has to be waited for.
Future<HermesSessionOpenOutcome> openHermesChatOnItsPage(
  ProviderContainer container, {
  required String? sessionId,
  required String title,
  required Future<HermesSessionOpenOutcome> Function({
    bool Function()? stillWanted,
    void Function(Object error)? onFailed,
  })
  open,
}) async {
  final shown = container.read(activeConversationProvider)?.id;
  if (sessionId != null && shown == 'local:hermes_$sessionId') {
    NavigationService.router.go(Routes.chat);
    return open();
  }
  FocusManager.instance.primaryFocus?.unfocus();
  final openings = container.read(hermesChatOpeningProvider.notifier);
  final opened = openings.open(
    title,
    ({required stillWanted, required onFailed}) async =>
        switch (await open(stillWanted: stillWanted, onFailed: onFailed)) {
          HermesSessionOpenOutcome.opened => HermesOpenTry.opened,
          HermesSessionOpenOutcome.overtaken => HermesOpenTry.overtaken,
          HermesSessionOpenOutcome.failed => HermesOpenTry.failed,
        },
  );
  NavigationService.router.go(Routes.chat);
  // As the app starts, its first page comes before the chat's.
  var arrived = false;
  void look() {
    final onTop = NavigationService.isChatOnTop;
    if (arrived && !onTop) openings.leave();
    arrived = arrived || onTop;
  }

  look();
  final pages = NavigationService.router.routerDelegate..addListener(look);
  final HermesOpenTry outcome;
  try {
    outcome = await opened;
  } finally {
    pages.removeListener(look);
  }
  return switch (outcome) {
    HermesOpenTry.opened => HermesSessionOpenOutcome.opened,
    HermesOpenTry.overtaken => HermesSessionOpenOutcome.overtaken,
    HermesOpenTry.failed => HermesSessionOpenOutcome.failed,
  };
}

/// Opens [session] from a list, on its page ([openHermesChatOnItsPage]).
Future<HermesSessionOpenOutcome> openHermesSessionOnItsPage(
  BuildContext context,
  HermesSessionSummary session,
) {
  final container = ProviderScope.containerOf(context, listen: false);
  // The list may be gone by the time the chat is read.
  final app = NavigationService.context ?? context;
  return openHermesChatOnItsPage(
    container,
    sessionId: session.id,
    title: session.title,
    open: ({stillWanted, onFailed}) => openHermesSessionReading(
      app,
      container.read,
      session,
      invalidate: container.invalidate,
      stillWanted: stillWanted,
      onFailed: onFailed,
    ),
  );
}

/// The chat page, [child], with the page of the Hermes chat being opened over
/// it. The chat below stays as it is, for Back, which it handles for both. It
/// is not drawn, as a page below another is not: its native buttons would cut
/// what is drawn over them.
class HermesChatOpeningOver extends ConsumerWidget {
  const HermesChatOpeningOver({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final opening = ref.watch(hermesChatOpeningProvider);
    final covered = opening != null;
    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: covered,
          child: Offstage(
            offstage: covered,
            child: TickerMode(enabled: !covered, child: child),
          ),
        ),
        if (opening != null) _OpeningPage(opening),
      ],
    );
  }
}

class _OpeningPage extends ConsumerWidget {
  const _OpeningPage(this.opening);

  final HermesChatOpening opening;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final openings = ref.read(hermesChatOpeningProvider.notifier);
    final title = opening.title.trim();
    final failure = opening.failure;
    return ConnectionWebAuthScaffold(
      title: title.isEmpty ? l10n.hermesSessionUntitled : title,
      backLabel: l10n.back,
      onBack: openings.leave,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: Semantics(
            container: true,
            liveRegion: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: Spacing.md,
              children: [
                if (failure == null)
                  ExcludeSemantics(
                    child: AdaptiveProgressIndicator(
                      color: context.conduitTheme.textSecondary,
                    ),
                  ),
                Text(
                  failure == null ? l10n.connecting : _why(l10n, ref, failure),
                  textAlign: TextAlign.center,
                  style: AppTypography.bodyMediumStyle.copyWith(
                    color: context.conduitTheme.textSecondary,
                  ),
                ),
                if (failure != null)
                  HermesListRetry(
                    error: failure,
                    onPressed: openings.readAgain,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _why(AppLocalizations l10n, WidgetRef ref, Object failure) =>
      hermesListErrorText(
        l10n,
        failure,
        name: ref.watch(hermesActiveConnectionNameProvider),
        other:
            tailscaleHeldAnswerText(l10n, failure) ??
            hermesSessionLoadFailureMessage(l10n, failure),
      );
}
