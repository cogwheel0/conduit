import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart' show CancelToken;

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../navigation/widgets/conversation_tile.dart';

import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart'
    show resolveHermesBotChat;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import 'hermes_list_load_error.dart' show sayHermesNotOpened;
import 'hermes_session_tile.dart';
import 'hermes_bot_avatar.dart';

/// One Bot Mode agent in the sidebar roster. Tapping opens the bot's canonical
/// "Bot Chat" — the same forever-chat the Hermes desktop app opens.
class HermesBotTile extends ConsumerStatefulWidget {
  const HermesBotTile({required this.bot, super.key});

  final HermesBot bot;

  @override
  ConsumerState<HermesBotTile> createState() => _HermesBotTileState();
}

class _HermesBotTileState extends ConsumerState<HermesBotTile> {
  bool _opening = false;

  @override
  Widget build(BuildContext context) {
    final bot = widget.bot;
    final avatar = bot.hasAvatar
        ? ref.watch(hermesBotAvatarProvider(bot.name)).asData?.value
        : null;
    final activeSessionId = ref.watch(hermesActiveSessionProvider);
    final selected = bot.ownsSession(activeSessionId);
    return ChatStyleSidebarTile(
      selected: selected,
      enabled: !_opening,
      semanticLabel: bot.title,
      onTap: _open,
      tintKey: const ValueKey<String>('conversation-tile-active-tint'),
      pressedKey: const ValueKey<String>('conversation-tile-pressed-tint'),
      child: SidebarListTileContent(
        title: bot.title,
        selected: selected,
        leading: HermesBotAvatar(
          size: 32,
          imageUrl: avatar,
          label: bot.title,
          shape: bot.avatarShape,
          color: bot.avatarColor,
          imageKind: bot.avatarImageKind,
        ),
        trailing: _opening
            ? const SizedBox(
                width: IconSize.sm,
                height: IconSize.sm,
                child: AdaptiveProgressIndicator(
                  strokeWidth: BorderWidth.medium,
                ),
              )
            : null,
      ),
    );
  }

  Future<void> _open() async {
    if (ref.read(hermesApiServiceProvider) is! HermesDesktopApiService ||
        _opening) {
      return;
    }
    setState(() => _opening = true);
    try {
      await openHermesBotChat(context, ref, widget.bot);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }
}

/// Opens [bot]'s Bot Chat, as its row in the sidebar does: resolved on the
/// gateway ([resolveHermesBotChat]), then opened as a chat titled with the
/// bot. A refusal is said under the page. Says how it went.
///
/// The open is claimed when the bot is picked, before anything is waited
/// on, or [begun] by a caller that waited before this: a session picked
/// meanwhile cancels it and wins, and an older open still loading is
/// cancelled by it. The same open is carried through the transcript read.
Future<HermesSessionOpenOutcome> openHermesBotChat(
  BuildContext context,
  WidgetRef ref,
  HermesBot bot, {
  bool Function()? stillWanted,
  ({int epoch, CancelToken cancelToken})? begun,
}) async {
  final navigation = ref.read(hermesSessionNavigationEpochProvider.notifier);
  final opening = ref.read(hermesOpeningSessionIdProvider.notifier);
  final open = begun ?? beginHermesClaimedOpen(navigation, opening);
  final asked = ref.read(hermesApiServiceProvider);
  // The resolve and the open under one handler, as the row's own open was:
  // an open that breaks part-way says so instead of escaping the tap.
  try {
    final chat = await resolveHermesBotChat(ref, bot);
    // A newer pick meanwhile, or a connection edit during the resolve
    // (the id is the last connection's).
    if (chat == null || !context.mounted || open.cancelToken.isCancelled) {
      endHermesOpenUnread(navigation, opening, open.cancelToken);
      return HermesSessionOpenOutcome.overtaken;
    }
    return await openHermesSessionSaying(
      context,
      ref,
      HermesSessionSummary(
        id: chat.sessionId,
        title: bot.title,
        updatedAt: bot.lastActive,
      ),
      bot: bot,
      botAvatar: chat.avatar,
      stillWanted: stillWanted,
      begun: open,
    );
  } catch (error) {
    endHermesOpenUnread(navigation, opening, open.cancelToken);
    // A refusal that comes after a newer pick is no longer the person's,
    // nor one from a connection replaced meanwhile.
    if (open.cancelToken.isCancelled ||
        stillWanted?.call() == false ||
        (context.mounted &&
            !identical(ref.read(hermesApiServiceProvider), asked))) {
      return HermesSessionOpenOutcome.overtaken;
    }
    DebugLogger.error(
      'open-bot-chat-failed',
      scope: 'hermes/bots',
      data: {
        'errorType': error.runtimeType.toString(),
        if (error is HermesDesktopRpcException) 'rpcCode': error.code,
        if (error is HermesDesktopRpcException && error.reason != null)
          'rpcReason': error.reason,
      },
    );
    if (context.mounted) {
      sayHermesNotOpened(
        context,
        error,
        other: hermesSessionLoadFailureMessage(
          AppLocalizations.of(context)!,
          error,
        ),
      );
    }
    return HermesSessionOpenOutcome.failed;
  }
}

/// Opens the bot named [name] on the roster, for the native drawer, which
/// names it: as [openHermesBotChat], the open claimed before the roster is
/// read. Null when the roster of the connection in use has no such bot,
/// or cannot be read, while the bot is still the latest pick.
Future<HermesSessionOpenOutcome?> openHermesBot(
  BuildContext context,
  WidgetRef ref,
  String name, {
  bool Function()? stillWanted,
}) async {
  final navigation = ref.read(hermesSessionNavigationEpochProvider.notifier);
  final opening = ref.read(hermesOpeningSessionIdProvider.notifier);
  final open = beginHermesClaimedOpen(navigation, opening);
  final asked = ref.read(hermesApiServiceProvider);
  bool left() => open.cancelToken.isCancelled || stillWanted?.call() == false;
  List<HermesBot> roster;
  try {
    readFailedHermesRosterAgain(ProviderScope.containerOf(context));
    // The roster read now, never the one held from before a connection
    // change: during its rebuild the provider still holds the last one.
    roster = await ref.read(hermesBotsProvider.future);
  } catch (_) {
    endHermesOpenUnread(navigation, opening, open.cancelToken);
    return left() ? HermesSessionOpenOutcome.overtaken : null;
  }
  if (!context.mounted) {
    endHermesOpenUnread(navigation, opening, open.cancelToken);
    return null;
  }
  // Another connection came into use while the roster was read: a bot of
  // this name there is not the one the person picked. A newer pick wins.
  if (!identical(ref.read(hermesApiServiceProvider), asked) || left()) {
    endHermesOpenUnread(navigation, opening, open.cancelToken);
    return HermesSessionOpenOutcome.overtaken;
  }
  final bot = roster.where((bot) => bot.name == name).firstOrNull;
  if (bot == null) {
    endHermesOpenUnread(navigation, opening, open.cancelToken);
    return null;
  }
  return openHermesBotChat(
    context,
    ref,
    bot,
    stillWanted: stillWanted,
    begun: open,
  );
}
