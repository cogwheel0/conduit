import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, isChatStreamingProvider;
import 'package:conduit_core/features/chat/services/chat_message_actions.dart'
    show undoLastHermesTurn;
import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show hermesConnectionIdentity;
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/chat_action_notices.dart';
import '../../../shared/utils/ui_utils.dart';
import 'hermes_session_tile.dart' show openHermesSession;

/// What a Hermes reply's menu may offer for the chat's history.
typedef HermesReplyHistoryActions = ({bool branch, bool undo});

/// Whether reply [messageId] of the active chat can start a branch, and
/// whether it can undo the chat's last turn (only the last reply, and only
/// on the Desktop Gateway, whose session keeps the transcript). Neither
/// while a reply is streaming.
HermesReplyHistoryActions watchHermesReplyHistoryActions(
  WidgetRef ref,
  String messageId,
) {
  final hermesChat = ref.watch(
    activeConversationProvider.select(
      (conversation) =>
          isNativeHermesConversation(conversation) &&
          conversation!.metadata['hermesSessionId'] is String,
    ),
  );
  if (!hermesChat || messageId.isEmpty || ref.watch(isChatStreamingProvider)) {
    return (branch: false, undo: false);
  }
  final isLast = ref.watch(
    chatMessagesProvider.select(
      (messages) => messages.lastOrNull?.id == messageId,
    ),
  );
  final desktop =
      ref.watch(hermesApiServiceProvider) is HermesDesktopApiService;
  final actions = hermesSessionAbilities(
    gateway: desktop,
    readOnly: ref.watch(activeHermesSessionReadOnlyProvider),
  );
  return (branch: actions.branch, undo: isLast && actions.undo);
}

/// Opens a new chat that continues the active Hermes chat from reply
/// [messageId]: everything up to the end of that reply's turn.
Future<void> branchHermesChatFromMessage(
  BuildContext context,
  WidgetRef ref,
  String messageId,
) async {
  final l10n = AppLocalizations.of(context)!;
  final report = Navigator.of(context, rootNavigator: true).context;
  final conversation = ref.read(activeConversationProvider);
  final sessionId = conversation?.metadata['hermesSessionId'];
  if (conversation == null || sessionId is! String) return;
  final messages = ref.read(chatMessagesProvider);
  final index = messages.indexWhere((message) => message.id == messageId);
  if (index < 0) return;
  // A chat chosen while the branch is made wins: the branch waits in the
  // list.
  final navigation = ref.read(hermesSessionNavigationEpochProvider);
  final copied = startHermesSessionCopy(context, sessionId);
  if (copied == null) return;
  try {
    final branch = await ref
        .read(hermesSessionsProvider.notifier)
        .branchFromMessage(
          sessionId: sessionId,
          title: conversation.title,
          messages: messages,
          index: index,
        );
    if (branch == null ||
        !context.mounted ||
        ref.read(hermesSessionNavigationEpochProvider) != navigation) {
      return;
    }
    await openHermesSession(
      context,
      ref,
      branch.session,
      transcript: branch.transcript,
    );
  } catch (error) {
    copied();
    DebugLogger.error(
      'branch-from-message-failed',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
    if (report.mounted) {
      UiUtils.showMessage(report, l10n.hermesBranchFailed, isError: true);
    }
  } finally {
    copied();
  }
}

/// Undoes the active Hermes chat's last turn, in the chat and on the server.
Future<void> undoLastHermesTurnInChat(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;
  // The reply this was chosen from leaves the chat with the turn, and may
  // scroll out of a lazy list while Hermes undoes it: the chat is read from
  // the app's providers, not the reply's.
  final report = Navigator.of(context, rootNavigator: true).context;
  final providers = ProviderScope.containerOf(context, listen: false);
  final sessionId = providers
      .read(activeConversationProvider)
      ?.metadata['hermesSessionId'];
  if (sessionId is! String) return;
  final ended = startHermesUndo(context, sessionId);
  if (ended == null) return;
  // Another connection has nothing to hear of it.
  Object connection() =>
      hermesConnectionIdentity(providers.read(hermesConfigProvider));
  final asked = connection();
  bool isTold() => report.mounted && connection() == asked;
  try {
    final undone = await undoLastHermesTurn(providers);
    ended();
    if (undone && isTold()) {
      UiUtils.showMessage(report, l10n.hermesUndoLastTurnDone);
    }
  } catch (error) {
    ended();
    DebugLogger.error(
      'undo-last-turn-failed',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
    if (isTold()) {
      UiUtils.showMessage(report, l10n.hermesUndoLastTurnFailed, isError: true);
    }
  }
}
