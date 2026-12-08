import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../navigation/widgets/conversation_tile.dart';

import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart'
    show resolveHermesBotChat;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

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
Future<HermesSessionOpenOutcome> openHermesBotChat(
  BuildContext context,
  WidgetRef ref,
  HermesBot bot, {
  bool Function()? stillWanted,
  int? openEpoch,
}) async {
  // An open begun while the Bot Chat resolves (another chat or bot picked)
  // is the newer pick: this one gives way rather than cancel it. A caller
  // that waited before this ([openHermesBot]) passes when it began.
  final epoch = openEpoch ?? ref.read(hermesSessionNavigationEpochProvider);
  // The resolve and the open under one handler, as the row's own open was:
  // an open that breaks part-way says so instead of escaping the tap.
  try {
    final chat = await resolveHermesBotChat(ref, bot);
    // A connection edit during the resolve: the id is the last connection's.
    if (chat == null ||
        !context.mounted ||
        ref.read(hermesSessionNavigationEpochProvider) != epoch) {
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
    );
  } catch (error) {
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
      UiUtils.showMessage(
        context,
        hermesSessionLoadFailureMessage(AppLocalizations.of(context)!, error),
        isError: true,
      );
    }
    return HermesSessionOpenOutcome.failed;
  }
}

/// Opens the bot named [name] on the roster, for the native drawer, which
/// names it: as [openHermesBotChat]. Null when the roster has no such bot.
Future<HermesSessionOpenOutcome?> openHermesBot(
  BuildContext context,
  WidgetRef ref,
  String name, {
  bool Function()? stillWanted,
}) async {
  final asked = ref.read(hermesApiServiceProvider);
  final epoch = ref.read(hermesSessionNavigationEpochProvider);
  List<HermesBot> roster;
  try {
    roster =
        ref.read(hermesBotsProvider).value ??
        await ref.read(hermesBotsProvider.future);
  } catch (_) {
    return null;
  }
  if (!context.mounted) return null;
  // Another connection came into use while the roster was read: a bot of
  // this name there is not the one the person picked.
  if (!identical(ref.read(hermesApiServiceProvider), asked)) {
    return HermesSessionOpenOutcome.overtaken;
  }
  final bot = roster.where((bot) => bot.name == name).firstOrNull;
  if (bot == null) return null;
  return openHermesBotChat(
    context,
    ref,
    bot,
    stillWanted: stillWanted,
    openEpoch: epoch,
  );
}
