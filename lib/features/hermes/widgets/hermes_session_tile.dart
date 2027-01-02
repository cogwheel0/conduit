import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:dio/dio.dart' show CancelToken, DioException, DioExceptionType;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart'
    show ProviderListenable, ProviderOrFamily;

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';

import '../../../core/services/haptic_service.dart';
import '../../../shared/services/navigation_service.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/read_settled.dart';

import '../../../l10n/app_localizations.dart';
import '../../../l10n/app_localizations_en.dart';
import '../../../shared/utils/chat_action_notices.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/themed_dialogs.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider, openHermesChat;

import '../../navigation/providers/chat_back_provider.dart';
import '../../navigation/widgets/conversation_tile.dart';
import 'hermes_chat_opening_page.dart';
import 'hermes_list_load_error.dart' show sayHermesNotOpened;

import 'package:conduit_core/features/chat/views/chat_page_rules.dart'
    show ChatPageMoreItem, hermesSessionRowItems;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_read_state.dart';
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_json_guard.dart';

export 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesDesktopSessionNotFoundCode;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show connectionFailureKind;

bool _isOpen(WidgetRef ref, HermesSessionSummary session) => ref.watch(
  activeConversationProvider.select(
    (chat) => chat?.id == '$kHermesSessionConversationIdPrefix${session.id}',
  ),
);

/// The session is "in progress" when its run is the one currently streaming.
bool _isGenerating(WidgetRef ref, HermesSessionSummary session) =>
    ref.watch(hermesActiveSessionProvider) == session.id &&
    ref.watch(isChatStreamingProvider);

/// Whether [session] has its unread dot, on its row or on the closed project that
/// holds it.
bool watchHermesSessionUnread(WidgetRef ref, HermesSessionSummary session) =>
    hermesSessionShowsUnread(
      session,
      selected: _isOpen(ref, session),
      generating: _isGenerating(ref, session),
      markingAll: ref.watch(hermesMarkAllReadProvider),
    );

/// A single Hermes session row, styled to match the chat conversation tiles —
/// single-line title, selected highlight, and an in-progress spinner while a
/// run is streaming. Shared by the Hermes sidebar tab and settings page.
class HermesSessionTile extends ConsumerWidget {
  const HermesSessionTile({required this.session, super.key});

  final HermesSessionSummary session;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selected = _isOpen(ref, session);
    final isGenerating = _isGenerating(ref, session);
    final isOpening = ref.watch(hermesOpeningSessionIdProvider) == session.id;

    return ConduitContextMenu(
      actions: _contextMenuActions(context, ref),
      previewBuilder: buildConversationTileContextPreview,
      child: ConversationTile(
        title: _displayTitle(context),
        pinned: session.pinned,
        selected: selected,
        isLoading: isOpening,
        isGenerating: isGenerating,
        unread: watchHermesSessionUnread(ref, session),
        onTap: () {
          closeSidebarDrawerIfOverlay(context);
          unawaited(openHermesSessionOnItsPage(context, session));
        },
      ),
    );
  }

  /// Single-line label, by the lists' rule ([hermesSessionListTitle]).
  String _displayTitle(BuildContext context) =>
      hermesSessionListTitle(session) ??
      (AppLocalizations.of(context) ?? AppLocalizationsEn())
          .hermesSessionUntitled;

  List<ConduitContextMenuAction> _contextMenuActions(
    BuildContext context,
    WidgetRef ref,
  ) {
    final l10n = AppLocalizations.of(context) ?? AppLocalizationsEn();
    final owner = hermesSessionOwner(ref);
    return [
      for (final item in hermesSessionRowItems(
        pinned: session.pinned,
        archived: session.archived,
      ))
        switch (item) {
          ChatPageMoreItem.hermesHide => ConduitContextMenuAction(
            cupertinoIcon: CupertinoIcons.eye_slash,
            sfSymbol: 'eye.slash',
            materialIcon: Icons.visibility_off_outlined,
            label: l10n.hermesSessionHide,
            onBeforeClose: () => ConduitHaptics.lightImpact(),
            onSelected: () => _hide(context, ref, owner),
          ),
          ChatPageMoreItem.hermesFork => ConduitContextMenuAction(
            cupertinoIcon: CupertinoIcons.arrow_branch,
            sfSymbol: 'arrow.triangle.branch',
            materialIcon: Icons.call_split,
            label: l10n.hermesSessionFork,
            onSelected: () => _fork(context, ref, owner),
          ),
          _ => hermesSessionCommandAction(context, ref, session, item)!,
        },
    ];
  }

  Future<void> _hide(
    BuildContext context,
    WidgetRef ref,
    String owner,
  ) async {
    final l10n = AppLocalizations.of(context) ?? AppLocalizationsEn();
    final sessions = ref.read(hermesSessionsProvider.notifier);
    final messenger = Navigator.of(context, rootNavigator: true).context;
    final isSame = sameHermesConnection(context);
    var hidden = false;
    await runHermesSessionAction(
      context,
      l10n.hermesSessionUpdateFailed,
      () async {
        requireHermesSessionOwner(ref, owner);
        await sessions.setHidden(session, true);
        hidden = true;
      },
    );
    if (hidden && messenger.mounted && isSame()) {
      UiUtils.showMessage(messenger, l10n.hermesSessionHiddenNotice);
    }
  }

  Future<void> _fork(
    BuildContext context,
    WidgetRef ref,
    String owner,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final copied = startHermesSessionCopy(context, session.id);
    if (copied == null) return;
    await runHermesSessionAction(
      context,
      AppLocalizations.of(context)!.hermesSessionForkFailed,
      () async {
        try {
          requireHermesSessionOwner(ref, owner);
          final copy = await ref
              .read(hermesSessionsProvider.notifier)
              .fork(session.id);
          if (copy == null) return;
          // It is made, and there once the list, read again for it, has it.
          try {
            await readFirstAnswer(container, hermesSessionsProvider);
          } catch (_) {
            // The list says itself that it could not be read.
          }
        } finally {
          copied();
        }
      },
    );
  }
}

// A Hermes session's commands, shared by its drawer row ([HermesSessionTile])
// and the chat page's More for the open session.

AppLocalizations _sessionL10n(BuildContext context) =>
    AppLocalizations.of(context) ?? AppLocalizationsEn();

/// The gateway in use: whose the listed sessions are. The same for each client
/// built for it (its secrets read after a start, its tokens renewed).
String hermesSessionOwner(WidgetRef ref) =>
    hermesConnectionIdentity(ref.read(hermesConfigProvider));

/// Refuses a change to a session of [owner] ([hermesSessionOwner]), as its menu
/// was made for, once another gateway is in use: that one can have a session
/// of the same id.
void requireHermesSessionOwner(WidgetRef ref, String owner) {
  if (hermesSessionOwner(ref) != owner) {
    throw StateError('The Hermes connection changed.');
  }
}

/// Whether the Hermes connection in use is still the one in use as this was called.
/// How a change ended is told only then: another one has nothing to hear of it.
bool Function() sameHermesConnection(BuildContext context) {
  final providers = ProviderScope.containerOf(context, listen: false);
  String inUse() =>
      hermesConnectionIdentity(providers.read(hermesConfigProvider));
  final asked = inUse();
  return () => inUse() == asked;
}

/// Runs a session change, saying [failureMessage] if it fails instead of
/// dropping the future (menu callbacks are fire-and-forget).
Future<void> runHermesSessionAction(
  BuildContext context,
  String failureMessage,
  Future<void> Function() action,
) async {
  // The row leaves its list before Hermes has answered.
  final page = Navigator.of(context, rootNavigator: true).context;
  final isSame = sameHermesConnection(context);
  try {
    await action();
  } catch (error) {
    DebugLogger.error(
      'session-action-failed',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
    if (page.mounted && isSame()) {
      UiUtils.showMessage(page, failureMessage, isError: true);
    }
  }
}

/// Changes the flag (pin, archive, its read mark) of a session of [owner]
/// ([requireHermesSessionOwner]). The notifier is
/// read before anything is awaited: a drawer row leaves its list as soon as
/// its chat is archived.
Future<void> setHermesSessionFlag(
  BuildContext context,
  WidgetRef ref,
  String owner,
  Future<void> Function(HermesSessionsController sessions) change, {
  String? failure,
}) {
  final sessions = ref.read(hermesSessionsProvider.notifier);
  return runHermesSessionAction(
    context,
    failure ?? _sessionL10n(context).hermesSessionUpdateFailed,
    () {
      requireHermesSessionOwner(ref, owner);
      return change(sessions);
    },
  );
}

/// Rename: asks for the new name, then saves it.
Future<void> renameHermesSessionAsking(
  BuildContext context,
  WidgetRef ref,
  String owner,
  HermesSessionSummary session,
) async {
  final l10n = _sessionL10n(context);
  final name = await ThemedDialogs.promptTextInput(
    context,
    title: l10n.hermesSessionRenameTitle,
    hintText: l10n.hermesSessionNameHint,
    initialValue: session.title,
  );
  final title = hermesSessionRename(name);
  if (title == null || !context.mounted) return;
  await runHermesSessionAction(context, l10n.hermesSessionRenameFailed, () {
    requireHermesSessionOwner(ref, owner);
    return ref.read(hermesSessionsProvider.notifier).rename(session.id, title);
  });
}

/// Delete: asked first (it cannot be undone), then the session goes and its
/// chat with it where it is the open one ([deleteHermesSessionLeavingIt]).
/// [context] is where the menu was opened, which the question anchors to.
Future<void> deleteHermesSessionAsking(
  BuildContext context,
  WidgetRef ref,
  String owner,
  String sessionId,
) async {
  final l10n = _sessionL10n(context);
  final confirmed = await ThemedDialogs.confirm(
    context,
    title: l10n.hermesSessionDeleteTitle,
    message: l10n.hermesSessionDeleteMessage,
    confirmText: l10n.delete,
    isDestructive: true,
    anchorContext: context,
  );
  if (!confirmed || !context.mounted) return;
  await runHermesSessionAction(context, l10n.hermesSessionDeleteFailed, () {
    requireHermesSessionOwner(ref, owner);
    return deleteHermesSession(ref, sessionId);
  });
}

/// Session [session]'s command for [item] (one of a Hermes chat's own items
/// in `chatPageMoreItems`), as its drawer row and the chat page's More both
/// offer it; null for an item that is not a session's.
ConduitContextMenuAction? hermesSessionCommandAction(
  BuildContext context,
  WidgetRef ref,
  HermesSessionSummary session,
  ChatPageMoreItem item,
) {
  final l10n = _sessionL10n(context);
  final owner = hermesSessionOwner(ref);
  Future<void> flag(
    Future<void> Function(HermesSessionsController) change, {
    String? failure,
  }) => setHermesSessionFlag(context, ref, owner, change, failure: failure);
  return switch (item) {
    ChatPageMoreItem.pin || ChatPageMoreItem.unpin => ConduitContextMenuAction(
      cupertinoIcon: item == ChatPageMoreItem.unpin
          ? CupertinoIcons.pin_slash
          : CupertinoIcons.pin_fill,
      sfSymbol: item == ChatPageMoreItem.unpin ? 'pin.slash' : 'pin.fill',
      materialIcon: item == ChatPageMoreItem.unpin
          ? Icons.push_pin_outlined
          : Icons.push_pin_rounded,
      label: item == ChatPageMoreItem.unpin ? l10n.unpin : l10n.pin,
      onBeforeClose: () => ConduitHaptics.lightImpact(),
      onSelected: () =>
          flag((s) => s.setPinned(session, item == ChatPageMoreItem.pin)),
      item: item,
    ),
    ChatPageMoreItem.archive ||
    ChatPageMoreItem.unarchive => ConduitContextMenuAction(
      cupertinoIcon: item == ChatPageMoreItem.unarchive
          ? CupertinoIcons.archivebox_fill
          : CupertinoIcons.archivebox,
      sfSymbol: item == ChatPageMoreItem.unarchive
          ? 'archivebox.fill'
          : 'archivebox',
      materialIcon: item == ChatPageMoreItem.unarchive
          ? Icons.unarchive_rounded
          : Icons.archive_rounded,
      label: item == ChatPageMoreItem.unarchive ? l10n.unarchive : l10n.archive,
      onBeforeClose: () => ConduitHaptics.lightImpact(),
      onSelected: () =>
          flag((s) => s.setArchived(session, item == ChatPageMoreItem.archive)),
      item: item,
    ),
    ChatPageMoreItem.markRead ||
    ChatPageMoreItem.markUnread => ConduitContextMenuAction(
      cupertinoIcon: item == ChatPageMoreItem.markRead
          ? CupertinoIcons.envelope_open
          : CupertinoIcons.envelope_badge,
      sfSymbol: item == ChatPageMoreItem.markRead
          ? 'envelope.open'
          : 'envelope.badge',
      materialIcon: item == ChatPageMoreItem.markRead
          ? Icons.mark_email_read_outlined
          : Icons.mark_email_unread_outlined,
      label: item == ChatPageMoreItem.markRead
          ? l10n.markAsRead
          : l10n.markAsUnread,
      onSelected: () => flag(
        (s) => s.setUnread(session, item == ChatPageMoreItem.markUnread),
        failure: item == ChatPageMoreItem.markRead
            ? l10n.hermesMarkAllReadPartly(1)
            : null,
      ),
      item: item,
    ),
    ChatPageMoreItem.rename => ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.pencil,
      sfSymbol: 'pencil',
      materialIcon: Icons.edit_outlined,
      label: l10n.rename,
      onSelected: () => renameHermesSessionAsking(context, ref, owner, session),
      item: item,
    ),
    ChatPageMoreItem.delete => ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.delete,
      sfSymbol: 'trash',
      materialIcon: Icons.delete_outline,
      label: l10n.delete,
      destructive: true,
      onSelected: () => deleteHermesSessionAsking(context, ref, owner, session.id),
      item: item,
    ),
    _ => null,
  };
}

/// Deletes a Hermes session and leaves its chat where it is the open one
/// ([deleteHermesSessionLeavingIt]).
Future<void> deleteHermesSession(WidgetRef ref, String sessionId) =>
    deleteHermesSessionLeavingIt(
      ProviderScope.containerOf(ref.context, listen: false),
      sessionId,
    );

/// How an open asked for by id went.
enum HermesSessionOpenOutcome {
  opened,

  /// A newer open came first: this one stopped, and says nothing.
  overtaken,

  /// It did not open; where Hermes said why, the person was told.
  failed,
}

/// Opens Hermes session [sessionId] as its row in the sidebar's Hermes list
/// does, for the native drawer, which names it by id: from the summary the
/// lists hold, or by its id alone, as a tapped notification opens one. Once
/// it is read, it opens only while [stillWanted] says so: the person may
/// have gone somewhere else meanwhile.
Future<HermesSessionOpenOutcome> openHermesSessionById(
  BuildContext context,
  WidgetRef ref,
  String sessionId, {
  bool Function()? stillWanted,
}) async {
  final session =
      hermesListedSession(
        sessionId,
        ref.read(hermesApiServiceProvider),
        sessions: ref.read(hermesSessionsProvider),
        archived: ref.read(hermesArchivedSessionsProvider),
      ) ??
      HermesSessionSummary(id: sessionId, title: '');
  return openHermesSessionSaying(
    context,
    ref,
    session,
    stillWanted: stillWanted,
  );
}

/// [openHermesSession] for [session], saying how it went: opened, overtaken
/// by a newer open or by the person going elsewhere ([stillWanted]), or
/// failed. A bot's chat carries [bot] and its picture [botAvatar]. [begun]
/// is an open the caller already began, as [openHermesSessionReading] takes
/// it.
Future<HermesSessionOpenOutcome> openHermesSessionSaying(
  BuildContext context,
  WidgetRef ref,
  HermesSessionSummary session, {
  bool Function()? stillWanted,
  void Function(Object error)? onFailed,
  HermesBot? bot,
  String? botAvatar,
  ({int epoch, CancelToken cancelToken})? begun,
}) async {
  final outcome = await openHermesSessionReading(
    context,
    ref.read,
    session,
    invalidate: ref.invalidate,
    bot: bot,
    botAvatar: botAvatar,
    begun: begun,
    stillWanted: stillWanted,
    onFailed: onFailed,
  );
  return context.mounted ? outcome : HermesSessionOpenOutcome.overtaken;
}

/// Picks the user-facing message for a failed session open.
///
/// Server-provided text is bounded and stripped of control characters before
/// it reaches the UI; anything unrecognised falls back to the generic message.
String hermesSessionLoadFailureMessage(AppLocalizations l10n, Object error) {
  if (error is HermesResponseTooLargeException) {
    return l10n.hermesSessionTooLarge;
  }
  if (error is DioException && error.response?.statusCode == 404) {
    return l10n.hermesSessionNotFound;
  }
  if (error is HermesDesktopRpcException) {
    if (isHermesDesktopSessionNotFound(error)) {
      return l10n.hermesSessionNotFound;
    }
    final detail = hermesDesktopRpcFailureDetail(error);
    if (detail != null) {
      return l10n.hermesSessionLoadFailedDetail(detail);
    }
  }
  return l10n.hermesSessionLoadFailed;
}

/// Loads a Hermes session's transcript, binds it as the active chat, selects the
/// Hermes model, and navigates to the chat view. Subsequent sends continue the
/// same server-side session.
///
/// [transcript], when given, opens a new session that continues it, such as a
/// copy of another app's chat. Hermes' API server never stores the history
/// a turn replays, so on REST the transcript is saved on this device as the
/// session's earlier messages: every later open shows them before the
/// server's own, and every turn replays them. When they cannot be saved, the
/// new session is deleted and nothing opens.
Future<void> openHermesSession(
  BuildContext context,
  WidgetRef ref,
  HermesSessionSummary session, {
  HermesBot? bot,
  String? botAvatar,
  List<Map<String, dynamic>>? transcript,
}) => openHermesSessionReading(
  context,
  ref.read,
  session,
  invalidate: ref.invalidate,
  bot: bot,
  botAvatar: botAvatar,
  transcript: transcript,
);

/// Claims an open before anything is waited on, as a bot's open must (its
/// chat resolves first): a newer pick meanwhile cancels it, and the claim
/// owns the opening mark, so a session read it cancelled leaves no row
/// spinning while the bot resolves. The read that follows marks its own.
({int epoch, CancelToken cancelToken}) beginHermesClaimedOpen(
  HermesSessionNavigationEpoch navigation,
  HermesOpeningSessionId opening,
) {
  final open = navigation.beginOpen();
  opening.set(null);
  return open;
}

/// Ends an open that never reached its transcript read (a bot's that gave
/// way or failed, one begun and already cancelled, or one not admitted). An older session it
/// cancelled may have left its row's spinner on, since that read ended
/// while this open was in flight: with no open in flight now the spinner
/// goes. A newer open in flight keeps the mark, which is its own.
void endHermesOpenUnread(
  HermesSessionNavigationEpoch navigation,
  HermesOpeningSessionId opening,
  CancelToken cancelToken,
) {
  navigation.finishOpen(cancelToken);
  if (!navigation.openInFlight) opening.set(null);
}

/// [openHermesSession] for a caller that reads providers without a widget
/// ref, such as a tapped notification. Says how its own attempt went: opened
/// only when it committed this session; overtaken when a newer open, the
/// person going elsewhere ([stillWanted]) or a connection edit came first;
/// failed otherwise. [onFailed] tells why in place of a message.
Future<HermesSessionOpenOutcome> openHermesSessionReading(
  BuildContext context,
  T Function<T>(ProviderListenable<T> provider) read,
  HermesSessionSummary session, {
  required void Function(ProviderOrFamily provider) invalidate,
  HermesBot? bot,
  String? botAvatar,
  List<Map<String, dynamic>>? transcript,
  bool Function()? stillWanted,
  void Function(Object error)? onFailed,
  ({int epoch, CancelToken cancelToken})? begun,
}) async {
  // Held rather than read again: the tile that started this can leave the
  // tree while the read is pending, and its `ref` cannot be used after.
  final navigation = read(hermesSessionNavigationEpochProvider.notifier);
  final opening = read(hermesOpeningSessionIdProvider.notifier);
  // A caller that had to wait before this (a bot's chat resolving) began
  // its open when it was picked, so a newer pick meanwhile cancels it.
  final open = begun ?? navigation.beginOpen();
  final openEpoch = open.epoch;
  final cancelToken = open.cancelToken;
  if (cancelToken.isCancelled) {
    endHermesOpenUnread(navigation, opening, cancelToken);
    return HermesSessionOpenOutcome.overtaken;
  }
  final configController = read(hermesConfigProvider.notifier);
  final admission = configController.captureSessionActionAdmission();
  if (admission == null) {
    endHermesOpenUnread(navigation, opening, cancelToken);
    return HermesSessionOpenOutcome.failed;
  }
  final service = read(hermesApiServiceProvider);
  if (service == null) {
    endHermesOpenUnread(navigation, opening, cancelToken);
    return HermesSessionOpenOutcome.failed;
  }
  opening.set(session.id);
  try {
    final trustPrincipalId = configController.documentTrustPrincipalId();
    final connectionIdentity = hermesSessionConnectionIdentity(
      service,
      trustPrincipalId,
    ).connectionIdentity;
    final reader = _ProviderReader(read);
    final copiedHistory = hermesCopiedHistoryFor(
      reader,
      service,
      connectionIdentity,
    );

    final deletes = hermesSessionDeletes(
      reader,
      connectionIdentity,
      session.id,
    );
    List<Map<String, dynamic>> raw;
    HermesTranscriptPage? tailPage;
    var pendingDecisions = const <HermesPendingDesktopDecision>[];
    try {
      if (transcript != null) {
        raw = transcript;
      } else if (service is HermesDesktopApiService) {
        tailPage = await service.getSessionMessagesPage(
          session.id,
          cancelToken: cancelToken,
        );
        raw = tailPage.messages;
      } else {
        raw = await withHermesCopiedHistory(
          copiedHistory,
          connectionIdentity,
          session.id,
          await service.getSessionMessages(
            session.id,
            cancelToken: cancelToken,
          ),
        );
      }
    } catch (error) {
      if (error is DioException &&
          (CancelToken.isCancel(error) ||
              error.type == DioExceptionType.cancel)) {
        return HermesSessionOpenOutcome.overtaken;
      }
      // Don't silently open an existing session with an empty transcript — that
      // reads as data loss. Surface the failure and abort the open.
      DebugLogger.error(
        'open-session-failed',
        scope: 'hermes/sessions',
        data: {
          'errorType': error.runtimeType.toString(),
          'kind': ?connectionFailureKind(error),
          if (error is HermesDesktopRpcException) 'rpcCode': error.code,
          if (error is DioException) 'httpStatus': error.response?.statusCode,
        },
      );
      if (onFailed != null) {
        onFailed(error);
      } else if (context.mounted) {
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
    if (transcript != null && copiedHistory != null) {
      // Saved even if this open is superseded: the session exists either way.
      try {
        raw = await saveHermesCopyHistory(
          store: copiedHistory,
          connectionIdentity: connectionIdentity!,
          service: service,
          sessionId: session.id,
          transcript: transcript,
        );
      } on HermesCopyHistoryException {
        // The copy is removed: unsaved, its earlier messages would vanish
        // from it on its next open and from what its turns replay.
        if (context.mounted) {
          invalidate(hermesSessionsProvider);
          UiUtils.showMessage(
            context,
            AppLocalizations.of(context)!.hermesContinueInCopyFailed,
            isError: true,
          );
        }
        return HermesSessionOpenOutcome.failed;
      }
    }
    if (service is HermesDesktopApiService) {
      try {
        pendingDecisions = await service.pendingDecisionsForSession(session.id);
      } catch (_) {
        // Pending presentation is recoverable; the transcript is still useful.
      }
    }
    // Hermes v0.22.1+ refuses REST turns into sessions another Hermes surface
    // owns. Open those read-only so the chat offers a copy instead of failing.
    final readOnly = await hermesSessionOpensReadOnly(reader, service, session);

    var hermesModel = hermesSyntheticModel(name: service.config.name);
    try {
      final models = await read(modelsProvider.future);
      hermesModel = hermesSessionChatModel(models) ?? hermesModel;
    } catch (_) {
      // The model list may not be ready in Hermes-only or degraded startup.
      // Keep the locally minted fallback so transport routing stays Hermes-safe.
    }

    await settleHermesEdits(reader, service, connectionIdentity, session.id);

    // Connection edits rebuild the service. Never bind a transcript fetched
    // with an old endpoint or principal into the newly configured account.
    if (!context.mounted ||
        cancelToken.isCancelled ||
        stillWanted?.call() == false ||
        openEpoch != read(hermesSessionNavigationEpochProvider) ||
        !configController.sessionActionAdmissionIsCurrent(admission) ||
        !identical(read(hermesApiServiceProvider), service) ||
        configController.documentTrustPrincipalId() != trustPrincipalId ||
        !hermesSessionOpened(
          reader,
          connectionIdentity,
          session.id,
          deletes: deletes,
        )) {
      return HermesSessionOpenOutcome.overtaken;
    }

    final trustedDocuments = connectionIdentity == null
        ? const <String>{}
        : HermesLocalDocumentTrustStore.trustedDocumentKeys(
            connectionIdentity: connectionIdentity,
            sessionId: session.id,
          );
    var messages =
        hermesMessagesToChatMessages(
          raw,
          modelId: hermesModel.id,
          trustedLocalDocumentKeys: trustedDocuments,
          sensitiveValues: hermesSentSecrets(service),
        )..addAll(
          hermesPendingDesktopDecisionMessages(
            pendingDecisions,
            modelId: hermesModel.id,
          ),
        );
    if (service is HermesDesktopApiService) {
      messages = restoreHermesDesktopRunningMessage(
        messages,
        sessionId: session.id,
        modelId: hermesModel.id,
        isRunning:
            service.turnStateFor(session.id) == HermesDesktopTurnState.running,
      );
    }

    if (readOnly) {
      read(hermesReadOnlySessionsProvider.notifier)
          .mark(session.id, source: session.source);
    }
    if (tailPage != null) {
      read(hermesTranscriptPagingProvider.notifier).set(
        HermesTranscriptPagingState(
          sessionId: session.id,
          loadedRaw: tailPage.messages,
          hasOlder: tailPage.hasOlder,
          nextOffset: tailPage.nextOffset,
          nextCursor: tailPage.nextCursor,
          honoredLatest: tailPage.honoredLatest,
          byCursor: tailPage.byCursor,
        ),
      );
    } else {
      read(hermesTranscriptPagingProvider.notifier).clear();
    }
    read(hermesActiveSessionProvider.notifier).set(session.id);

    final now = DateTime.now();
    // `local:` prefix keeps the OpenWebUI socket/Drift machinery out of this chat
    // (isTemporaryChat == true); the real session id lives in metadata + the
    // hermesActiveSessionProvider binding.
    final conversation = markNativeHermesConversation(
      Conversation(
        id: 'local:hermes_${session.id}',
        title: session.title,
        createdAt: now,
        updatedAt: session.updatedAt ?? now,
        model: hermesModel.id,
        messages: messages,
        metadata: {
          'backend': 'hermes',
          'hermesSessionId': session.id,
          ...hermesBotChatMetadata(bot: bot, avatar: botAvatar),
          kHermesConnectionIdentityMetadataKey: ?connectionIdentity,
        },
      ),
    );
    read(chatBackOpensListProvider.notifier)
        .switchTo(conversation, chatOnScreen: chatPageOnScreen());
    openHermesChat(read, conversation, hermesModel);

    if (context.mounted) {
      NavigationService.router.go(Routes.chat);
      closeSidebarDrawerIfOverlay(context);
    }
    return HermesSessionOpenOutcome.opened;
  } finally {
    navigation.finishOpen(cancelToken);
    if (!navigation.openInFlight) opening.set(null);
  }
}

/// Hands a provider reader to core helpers that read through a `ref`.
final class _ProviderReader {
  const _ProviderReader(this._read);

  final T Function<T>(ProviderListenable<T> provider) _read;

  T read<T>(ProviderListenable<T> provider) => _read(provider);
}
