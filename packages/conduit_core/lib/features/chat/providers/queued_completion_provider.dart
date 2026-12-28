import 'dart:async';
import 'dart:convert';

import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_update_edits.dart'
    show kRefusedRunsAgain;
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/database/daos/outbox_tailscale_release.dart';
import 'package:conduit_core/database/daos/outbox_timed_deferral.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show answerServerWords;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show isSettingsUnreadError;
import 'package:conduit_core/services/connectivity_service.dart';

import 'package:conduit_core/sync/clock.dart';

import 'package:conduit_core/sync/sync_api_client.dart' show kStaleParentError;
import 'package:conduit_core/sync/sync_engine.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';

import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';

import 'chat_providers.dart'
    show
        chatMessagesProvider,
        conversationUsesOpenWebUiStorage,
        errorMentionsReasoningEffort,
        followedMessages,
        stopAnswerProvider;
import 'reasoning_effort_provider.dart' show kAutomaticReasoningEffort;

part 'queued_completion_provider.g.dart';

enum QueuedCompletionPhase { pending, failed }

/// A pending completion is only surfaced as "queued" once it has failed at least
/// this many attempts (i.e. a retry is genuinely pending), so a single transient
/// first-attempt failure — e.g. a cold network/socket connection on the first
/// message of a session — auto-retries invisibly instead of flashing the banner.
const int _queuedCompletionStallAttempts = 2;

/// Why the account's server is refused now, when that is its being set to
/// always use Tailscale while Tailscale is not connected
/// (`TailscaleRouter.alwaysRefusalFor`): what its waiting queued answers say
/// in place of waiting for the server. Read again on every router change
/// (Tailscale's state, a saved routing) and with the server in use.
final queuedAlwaysRefusalProvider = Provider<TailscaleRefusalReason?>((ref) {
  final router = ref.watch(tailscaleRouterProvider);
  final changes = router.changes.listen((_) => ref.invalidateSelf());
  ref.onDispose(changes.cancel);
  final server = ref.watch(activeServerProvider).value;
  final uri = server == null ? null : Uri.tryParse(server.url);
  if (server == null || uri == null || uri.host.isEmpty) return null;
  return router.alwaysRefusalFor(uri, routing: server.tailscaleRouting);
});

/// Test seam at the final account/session admission point for queue writes.
/// Production resolves an already-completed future.
final queuedCompletionMutationAdmissionProvider =
    Provider<Future<void> Function()>(
      (_) =>
          () => Future<void>.value(),
    );

final class _QueuedCompletionSessionRetired implements Exception {
  const _QueuedCompletionSessionRetired();
}

/// What a queued answer shows that decides its recovery, read from the op
/// ([QueuedCompletionDisplay]) or followed for an answer on screen
/// ([QueuedCompletionInfo]).
abstract interface class QueuedCompletionShown {
  QueuedCompletionPhase get phase;
  bool get isOffline;
  String? get lastError;
  String? get frozenReasoningEffort;
  String? get frozenPickedReasoningEffort;
  bool get parentGone;
}

/// Why a queued answer stopped or waits, where the apps have words for it.
extension QueuedCompletionReason on QueuedCompletionShown {
  /// The account's settings, which hold a tool server or terminal picked for
  /// it, could not be read (`ChatSettingsUnread`). One that still waits says
  /// so between its tries, unless it waits for the connection.
  bool get settingsUnread =>
      (phase == QueuedCompletionPhase.failed || !isOffline) &&
      isSettingsUnreadError(lastError);

  /// It waits because its server takes messages at its https address only.
  bool get httpsOnly =>
      phase == QueuedCompletionPhase.pending && lastError == kHttpsOnlyError;

  /// The server answered 403 with no words of its own to show.
  bool get notAllowed =>
      serverWords() == null &&
      (lastError?.trimLeft().startsWith('SyncTerminalException(403): ') ??
          false);

  /// What the server said when it refused the request, without the type and
  /// status the outbox keeps before it, filtered as an answer's error is
  /// ([answerServerWords]) and without the account's [secrets]. Null for every
  /// other failure: its text is for
  /// developers, never for a screen.
  String? serverWords({Iterable<String> secrets = const <String>[]}) =>
      answerServerWords(
        _refusedByServer.firstMatch(lastError?.trim() ?? '')?[1],
        sensitiveValues: secrets,
      );
}

/// `status 403` alone is the app's own, for an answer it could not read.
final RegExp _refusedByServer = RegExp(
  r'^(?:SyncTerminalException\(\w*\): )?Chat completion failed \(\d+\):'
  r'(?!\s*status \d+$)\s*(.*)$',
  dotAll: true,
);

/// Whether queued answer [info], replayed through [model], offers Retry
/// Without Reasoning Effort (issue #779): it failed, its parent is there, the
/// error names the parameter, and the request was sent an effort [model]
/// takes. [liveOptIn] is that the chat or the picker opts in to one for
/// [model] now ([reasoningEffortOptedIn]); otherwise only the effort frozen in
/// the request counts. The error text alone never qualifies: unrelated
/// failures can mention the parameter. Nor does a frozen value alone, as the
/// request boundary strips it for a model that refuses reasoning effort, and
/// a model that does not advertise support was sent only the picker's frozen
/// value, never the chat's (issue #611).
bool queuedCompletionRejectsReasoningEffort(
  QueuedCompletionShown info,
  Model? model, {
  required bool liveOptIn,
}) {
  if (info.phase != QueuedCompletionPhase.failed || info.parentGone) {
    return false;
  }
  if (!errorMentionsReasoningEffort(info.lastError ?? '')) return false;
  if (liveOptIn) return true;
  if (model?.explicitlyRejectsReasoningEffort ?? false) return false;
  final frozen = model == null || model.advertisesReasoningEffort
      ? info.frozenReasoningEffort
      : info.frozenPickedReasoningEffort;
  return frozen != null;
}

class QueuedCompletionInfo implements QueuedCompletionShown {
  const QueuedCompletionInfo({
    required Object databaseOwner,
    required this.seq,
    required this.chatId,
    required this.scopedChatId,
    required this.assistantMessageId,
    required this.phase,
    required this.isOffline,
    this.lastError,
    this.nextAttemptAt,
    this.frozenReasoningEffort,
    this.frozenPickedReasoningEffort,
    this.blockedBySeq,
    this.parentGone = false,
    this.changeRefused = false,
    this.answerIds = const <String>{},
  }) : _databaseOwner = databaseOwner,
       _ownership = null;

  QueuedCompletionInfo._owned({
    required _QueuedCompletionOwnership ownership,
    required this.seq,
    required this.chatId,
    required this.scopedChatId,
    required this.assistantMessageId,
    required this.phase,
    required this.isOffline,
    this.lastError,
    this.nextAttemptAt,
    this.frozenReasoningEffort,
    this.frozenPickedReasoningEffort,
    this.blockedBySeq,
    this.parentGone = false,
    this.changeRefused = false,
    this.answerIds = const <String>{},
  }) : _databaseOwner = ownership.session.database!,
       _ownership = ownership;

  final Object _databaseOwner;
  final _QueuedCompletionOwnership? _ownership;
  final int seq;

  /// The earlier op of the same chat that holds this answer up, when that is
  /// why it shows: a Retry re-arms it too, or the answer stays behind it.
  final int? blockedBySeq;
  final String chatId;
  final String scopedChatId;
  final String assistantMessageId;
  @override
  final QueuedCompletionPhase phase;
  @override
  final bool isOffline;
  @override
  final String? lastError;
  final int? nextAttemptAt;

  /// The non-automatic `reasoning_effort` frozen in the op's settings
  /// snapshot — the value a manual replay would still send even after the
  /// picker and the chat override moved on. Null when the snapshot holds no
  /// explicit effort (or only the automatic one, e.g. after a prior
  /// without-effort recovery froze it).
  @override
  final String? frozenReasoningEffort;

  /// The picker's non-automatic value frozen in the snapshot: the only effort
  /// a replay sends a model that does not advertise support (issue #611).
  @override
  final String? frozenPickedReasoningEffort;

  /// The server refused the request because the message it follows is no
  /// longer in the chat: sent again it is refused again, so only Remove is
  /// offered.
  @override
  final bool parentGone;

  /// The server refused the change of the chat that goes first, which only a
  /// Retry sends again.
  final bool changeRefused;

  /// Every answer the request asks for: [assistantMessageId] and, for a
  /// comparison, each column's. Read from the op [seq] names, so it needs no
  /// place in [==].
  final Set<String> answerIds;

  bool get isFailed => phase == QueuedCompletionPhase.failed;

  /// Shown as failed: failed itself, held up behind a request refused for its
  /// gone parent, which is not sent again (only Remove is offered), or behind
  /// a refused change of the chat ([changeRefused]).
  bool get showsFailed => isFailed || parentGone || changeRefused;

  bool _isCurrent(dynamic ref) {
    final ownership = _ownership;
    return ownership != null && ownership.sessionIsCurrent(ref);
  }

  bool _ownsActiveConversation(dynamic ref) {
    final ownership = _ownership;
    return ownership != null && ownership.activeConversationIsCurrent(ref);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is QueuedCompletionInfo &&
          identical(_databaseOwner, other._databaseOwner) &&
          identical(_ownership, other._ownership) &&
          seq == other.seq &&
          chatId == other.chatId &&
          scopedChatId == other.scopedChatId &&
          assistantMessageId == other.assistantMessageId &&
          phase == other.phase &&
          isOffline == other.isOffline &&
          lastError == other.lastError &&
          nextAttemptAt == other.nextAttemptAt &&
          frozenReasoningEffort == other.frozenReasoningEffort &&
          frozenPickedReasoningEffort == other.frozenPickedReasoningEffort &&
          blockedBySeq == other.blockedBySeq &&
          parentGone == other.parentGone &&
          changeRefused == other.changeRefused;

  @override
  int get hashCode => Object.hash(
    identityHashCode(_databaseOwner),
    identityHashCode(_ownership),
    seq,
    chatId,
    scopedChatId,
    assistantMessageId,
    phase,
    isOffline,
    lastError,
    nextAttemptAt,
    frozenReasoningEffort,
    frozenPickedReasoningEffort,
    blockedBySeq,
    parentGone,
    changeRefused,
  );
}

/// One synchronous snapshot of the database/account session and the active
/// OpenWebUI conversation that surfaced a queued-completion row.
final class _QueuedCompletionOwnership {
  const _QueuedCompletionOwnership({
    required this.session,
    required this.scopedChatId,
  });

  final OpenWebUiConversationReadSnapshot session;
  final String scopedChatId;

  bool sessionIsCurrent(dynamic ref) =>
      openWebUiConversationReadIsCurrent(ref, session);

  bool activeConversationIsCurrent(dynamic ref) {
    if (!sessionIsCurrent(ref)) return false;
    final active = ref.read(activeConversationProvider);
    return active != null &&
        conversationUsesOpenWebUiStorage(active) &&
        conversationMatchesScopedId(active, scopedChatId);
  }
}

/// Watches one optional input of the retry/cancel ownership fence.
///
/// Mirrors the tolerance of `_readOpenWebUiConversationContext`: a narrow test
/// or a teardown window can make one of these providers unreadable, and the
/// snapshot capture below stays fail-closed on its own guarded reads. When a
/// watched provider is in an error state the dependency is still registered,
/// so a later recovery rebuilds this stream.
void _watchOwnershipFenceInput(Ref ref, ProviderListenable<Object?> input) {
  try {
    ref.watch(input);
  } catch (_) {}
}

@riverpod
Stream<Map<String, QueuedCompletionInfo>> queuedCompletionInfoByMessage(
  Ref ref,
) {
  final activeTarget = ref.watch(
    activeConversationProvider.select(
      (conversation) => (
        chatId: conversation?.id,
        isOpenWebUi: conversationUsesOpenWebUiStorage(conversation),
      ),
    ),
  );
  final db = ref.watch(appDatabaseProvider);
  // The same database object may be reused across an account transition.
  // Rebuild the stream owner when that session epoch changes, even when the
  // active chat id and database identity happen to be unchanged.
  ref.watch(openWebUiAuthSessionEpochProvider);
  // The retry/cancel ownership fence (openWebUiConversationReadIsCurrent)
  // compares more than the database and auth epoch: it also requires the exact
  // ApiService instance plus the database access phase, certified database
  // server, and active server captured at snapshot time. Watch each of those
  // fence inputs too, so identity churn that leaves the auth epoch untouched
  // (for example `ref.invalidate(apiServiceProvider)` during an auth-state
  // rollback or a logout-fence toggle) rebuilds this stream with a fresh
  // snapshot instead of leaving the banner's Retry/Cancel actions permanently
  // fenced out against a stale one. The rebuild cost is one re-subscription of
  // the chat-scoped Drift outbox watcher, and these inputs only change on
  // auth/server/service transitions.
  _watchOwnershipFenceInput(ref, apiServiceProvider);
  _watchOwnershipFenceInput(ref, openWebUiDatabaseAccessProvider);
  _watchOwnershipFenceInput(ref, openWebUiCertifiedDatabaseServerProvider);
  _watchOwnershipFenceInput(ref, activeServerProvider);
  final isOnline = ref.watch(isOnlineProvider);
  if (db == null ||
      !activeTarget.isOpenWebUi ||
      (activeTarget.chatId?.isEmpty ?? true)) {
    return Stream<Map<String, QueuedCompletionInfo>>.value(
      const <String, QueuedCompletionInfo>{},
    );
  }
  final chatId = activeTarget.chatId!;
  final scopedChatId = ChatStorageIdentity(
    rawId: chatId,
    storage: ChatStorageKind.openWebUi,
  ).scopedId;
  final session = captureOpenWebUiConversationRead(ref, database: db);
  if (session == null) {
    return Stream<Map<String, QueuedCompletionInfo>>.value(
      const <String, QueuedCompletionInfo>{},
    );
  }
  final ownership = _QueuedCompletionOwnership(
    session: session,
    scopedChatId: scopedChatId,
  );

  return db.outboxDao.watchChatQueuesWithCompletions(chatId: chatId).map((ops) {
    final infos = <String, QueuedCompletionInfo>{};
    for (final (:op, :shown, :blocker) in _queuedCompletionDisplayEntries(
      ops,
      isOnline: isOnline,
    )) {
      if (infos.containsKey(shown.assistantMessageId)) continue;
      infos[shown.assistantMessageId] = QueuedCompletionInfo._owned(
        ownership: ownership,
        seq: op.seq,
        blockedBySeq: blocker?.seq,
        chatId: chatId,
        scopedChatId: scopedChatId,
        assistantMessageId: shown.assistantMessageId,
        phase: shown.phase,
        isOffline: shown.isOffline,
        lastError: shown.lastError,
        nextAttemptAt: op.nextAttemptAt,
        frozenReasoningEffort: shown.frozenReasoningEffort,
        frozenPickedReasoningEffort: shown.frozenPickedReasoningEffort,
        parentGone: shown.parentGone,
        changeRefused: shown.changeRefused,
        answerIds: requestCompletionAnswerIds(op.payload),
      );
    }
    return Map<String, QueuedCompletionInfo>.unmodifiable(infos);
  });
}

/// What a queued request-completion [op] shows on its answer, or null when
/// it shows nothing (yet).
///
/// A failed (parked) op always shows, for a manual retry. A pending one
/// shows only when it genuinely needs the user's attention, never for a
/// transient auto-retry: a normal send (especially the first of a session,
/// which can race a cold connection) often fails once and is retried after
/// about a second, and a banner for that one attempt flashes on screen. So
/// a pending op shows when it is offline-deferred (queued until the
/// connection returns), could not read the account's settings, has stalled
/// across [_queuedCompletionStallAttempts] attempts, or failed an attempt and the connection is gone since: the
/// drainer tries nothing more until it is back. An op never tried shows
/// nothing for [isOnline] alone, which can be briefly false while
/// connectivity resolves at startup.
///
/// [blockedBy] is an earlier op of the same chat that is stuck the same way
/// (see [queuedCompletionDisplaysOf]): a pending op behind it shows too, as
/// waiting for what holds it up. So does one [behind] an earlier request of the
/// chat, whatever that one does: it goes out once that answer has ended.
/// A refused change it waits behind [runsAgain] with a newer one of the chat.
///
/// A pending op the server has accepted never shows: its answer is being
/// written there, and Retry and Cancel are for one still to go out.
QueuedCompletionDisplay? queuedCompletionDisplayOf(
  OutboxOp op, {
  required bool isOnline,
  OutboxOp? blockedBy,
  bool behind = false,
  bool runsAgain = false,
}) {
  final id = _assistantMessageIdFromPayload(op.payload);
  if (id == null) return null;
  final phase = op.status == OutboxStatus.failed
      ? QueuedCompletionPhase.failed
      : QueuedCompletionPhase.pending;
  if (phase == QueuedCompletionPhase.pending &&
      ((!_queuedOpIsStuck(op, isOnline: isOnline) &&
              blockedBy == null &&
              !behind) ||
          requestCompletionSubmitted(op.payload))) {
    return null;
  }
  final frozen = phase == QueuedCompletionPhase.failed
      ? _frozenReasoningEffortsFromPayload(op.payload)
      : null;
  final recorded = phase == QueuedCompletionPhase.pending
      ? (op.lastError ?? blockedBy?.lastError)
      : op.lastError;
  final parentGone = recorded == kStaleParentError;
  final lastError = parentGone || recorded == kRefusedRunsAgain
      ? null
      : recorded;
  return QueuedCompletionDisplay(
    assistantMessageId: id,
    phase: phase,
    parentGone: parentGone,
    changeRefused:
        !runsAgain &&
        blockedBy?.status == OutboxStatus.failed &&
        blockedBy?.kind != OutboxKind.requestCompletion.name,
    isOffline: lastError == 'offline' || !isOnline,
    lastError: lastError,
    frozenReasoningEffort: frozen?.chat ?? frozen?.picked,
    frozenPickedReasoningEffort: frozen?.picked,
  );
}

/// What each queued request-completion in [ops] shows, by its answer's
/// message id; [ops] are the live outbox ops of one or more chats, seq
/// ascending (`OutboxDao.watchChatQueuesWithCompletions`).
///
/// As [queuedCompletionDisplayOf], and more: a chat's ops run in order, so
/// an answer whose request waits behind an earlier op of its chat (the
/// chat's create or update, sent first) has not been tried itself, and on
/// its own would never show. Once that op is offline-deferred, has stalled,
/// or is parked, the answer is just as stuck, and shows as waiting.
Map<String, QueuedCompletionDisplay> queuedCompletionDisplaysOf(
  Iterable<OutboxOp> ops, {
  required bool isOnline,
}) {
  final displays = <String, QueuedCompletionDisplay>{};
  for (final (op: _, :shown, blocker: _) in _queuedCompletionDisplayEntries(
    ops,
    isOnline: isOnline,
  )) {
    displays.putIfAbsent(shown.assistantMessageId, () => shown);
  }
  return displays;
}

/// What an answer with a request in the outbox is at.
enum AnswerState {
  /// Its request waits to be sent, and it shows as queued
  /// ([queuedCompletionDisplaysOf]): nothing writes it, there is nothing to
  /// stop, and Cancel takes it back.
  waiting,

  /// Its request is on its way, or the server has it: it is being written, and
  /// Stop ends it.
  written,
}

/// The one answer to whether an unfinished answer waits or is being written, by
/// chat and answer, from the requests in [ops], every column of a comparison
/// among them. An answer that is not here has no request: it is being written
/// if its message says so. One stopped is neither.
Map<String, Map<String, AnswerState>> answerStates(
  Iterable<OutboxOp> ops, {
  required bool isOnline,
}) {
  final waiting = {
    for (final (:op, shown: _, blocker: _) in _queuedCompletionDisplayEntries(
      ops,
      isOnline: isOnline,
    ))
      op.seq,
  };
  final states = <String, Map<String, AnswerState>>{};
  for (final op in ops) {
    final chatId = op.chatId;
    if (chatId == null || op.kind != OutboxKind.requestCompletion.name) {
      continue;
    }
    if (requestCompletionStopped(op.payload)) continue;
    final waits = waiting.contains(op.seq);
    for (final id in requestCompletionAnswerIds(op.payload)) {
      (states[chatId] ??= {})[id] = waits
          ? AnswerState.waiting
          : AnswerState.written;
    }
  }
  return states;
}

/// Only a chat's own ops hold its answers up: a note or folder op that shares
/// the id runs in its own domain.
bool _isOfChat(OutboxOp op) {
  final kind = OutboxKind.fromName(op.kind);
  return kind != null && !kind.isFolderKind && !kind.isNoteKind;
}

/// Each request-completion in [ops] that shows, with what it shows and the
/// earlier op of its chat that holds it up, if any, in order
/// ([queuedCompletionDisplaysOf]).
Iterable<({OutboxOp op, QueuedCompletionDisplay shown, OutboxOp? blocker})>
_queuedCompletionDisplayEntries(
  Iterable<OutboxOp> ops, {
  required bool isOnline,
}) sync* {
  final stuck = <String, OutboxOp>{};
  final asked = <String>{};
  // The last update of each chat still to be sent. It takes the refused ones
  // before it along (`OutboxUpdateEdits.refusedUpdatesBefore`).
  final updates = <String, int>{
    for (final op in ops)
      if (op.chatId case final chatId?
          when op.kind == OutboxKind.updateChat.name &&
              op.status != OutboxStatus.failed)
        chatId: op.seq,
  };
  for (final op in ops) {
    final chatId = op.chatId;
    final blocker = chatId == null ? null : stuck[chatId];
    if (op.kind == OutboxKind.requestCompletion.name) {
      final shown = queuedCompletionDisplayOf(
        op,
        isOnline: isOnline,
        blockedBy: blocker,
        behind: chatId != null && !asked.add(chatId),
        runsAgain:
            blocker?.kind == OutboxKind.updateChat.name &&
            (updates[chatId] ?? 0) > blocker!.seq,
      );
      // A stopped one is not sent again: nothing to retry or cancel.
      if (shown != null && !requestCompletionStopped(op.payload)) {
        yield (op: op, shown: shown, blocker: blocker);
      }
    }
    if (chatId != null &&
        _isOfChat(op) &&
        !stuck.containsKey(chatId) &&
        (op.status != OutboxStatus.inFlight ||
            op.lastError == kRefusedRunsAgain) &&
        ((op.status == OutboxStatus.failed &&
                OutboxDao.parkedOpHoldsUpLaterOps(op)) ||
            op.lastError == kRefusedRunsAgain ||
            _queuedOpIsStuck(op, isOnline: isOnline))) {
      stuck[chatId] = op;
    }
  }
}

/// A pending op that genuinely waits: offline-deferred, held until
/// Tailscale connects ([isTailscaleHeld]), sent on to https by a server set
/// to http ([kHttpsOnlyError]), refused for settings that could not be read, put off because the server does not
/// say whether it took the request (`lookForSentTurn`), stalled across
/// [_queuedCompletionStallAttempts] attempts, or tried and failed with the
/// connection gone since ([queuedCompletionDisplayOf]). One being sent right
/// now is not waiting, whatever its history: Retry and Cancel only reach a
/// pending op, so it is not shown as queued.
bool _queuedOpIsStuck(OutboxOp op, {required bool isOnline}) =>
    op.status == OutboxStatus.pending &&
    (op.lastError == 'offline' ||
        isTailscaleHeld(op.lastError) ||
        op.lastError == kHttpsOnlyError ||
        isSettingsUnreadError(op.lastError) ||
        (op.lastError == kTimedDeferral &&
            !requestCompletionSubmitted(op.payload)) ||
        op.attempts >= _queuedCompletionStallAttempts ||
        (!isOnline && op.attempts > 0));

/// What one queued completion shows ([queuedCompletionDisplayOf]).
final class QueuedCompletionDisplay implements QueuedCompletionShown {
  const QueuedCompletionDisplay({
    required this.assistantMessageId,
    required this.phase,
    required this.isOffline,
    this.lastError,
    this.frozenReasoningEffort,
    this.frozenPickedReasoningEffort,
    this.parentGone = false,
    this.changeRefused = false,
  });

  final String assistantMessageId;
  @override
  final QueuedCompletionPhase phase;
  @override
  final bool isOffline;
  @override
  final String? lastError;

  /// As [QueuedCompletionInfo.frozenReasoningEffort].
  @override
  final String? frozenReasoningEffort;

  /// As [QueuedCompletionInfo.frozenPickedReasoningEffort].
  @override
  final String? frozenPickedReasoningEffort;

  /// As [QueuedCompletionInfo.parentGone].
  @override
  final bool parentGone;

  /// As [QueuedCompletionInfo.changeRefused].
  final bool changeRefused;

  bool get isFailed => phase == QueuedCompletionPhase.failed;

  /// Shown as failed: failed itself, held up behind a request refused for its
  /// gone parent, which is not sent again (only Remove is offered), or behind
  /// a refused change of the chat ([changeRefused]).
  bool get showsFailed => isFailed || parentGone || changeRefused;
}

/// A chat session scope's own queued-completion state and actions, so they
/// follow the scope's conversation rather than the root's (see
/// `chatSessionScopeOverrides`).
List<Override> chatSessionScopedQueuedCompletionOverrides() => <Override>[
  queuedCompletionInfoByMessageProvider.overrideWith(
    queuedCompletionInfoByMessage,
  ),
  // A family with no overrides is mounted in the root, where it would read
  // the root's map; the per-answer banner must read the scope's.
  queuedCompletionInfoForMessageProvider.overrideWith(
    queuedCompletionInfoForMessage,
  ),
  queuedCompletionActionsProvider.overrideWith(queuedCompletionActions),
];

/// Per-row compatibility selector backed by one chat-scoped Drift watcher.
///
/// Keeping this as a StreamProvider family preserves the existing override
/// surface used by focused widget tests while avoiding one database watcher and
/// one JSON scan for every mounted assistant row in production.
@riverpod
Stream<QueuedCompletionInfo?> queuedCompletionInfoForMessage(
  Ref ref,
  String assistantMessageId,
) {
  final id = assistantMessageId.trim();
  if (id.isEmpty) {
    return Stream<QueuedCompletionInfo?>.value(null);
  }

  final selected = ref.watch(
    queuedCompletionInfoByMessageProvider.select(
      (asyncInfos) => asyncInfos.whenData((infos) => infos[id]),
    ),
  );
  return selected.when(
    data: (info) => Stream<QueuedCompletionInfo?>.value(info),
    error: (error, stackTrace) =>
        Stream<QueuedCompletionInfo?>.error(error, stackTrace),
    loading: () => const Stream<QueuedCompletionInfo?>.empty(),
  );
}

@Riverpod(keepAlive: true)
QueuedCompletionActions queuedCompletionActions(Ref ref) =>
    QueuedCompletionActions(ref);

class QueuedCompletionActions {
  QueuedCompletionActions(this._ref);

  final Ref _ref;

  /// Answer [messageId] of the open chat for [retry], also while it doesn't
  /// show as queued, as when a change its request goes behind is being sent:
  /// that is waited for. [asked] says whether it had a request at all; without
  /// an info that request is gone since, or on its way.
  Future<({bool asked, QueuedCompletionInfo? info})> onceTried(
    String messageId,
  ) async {
    const none = (asked: false, info: null);
    final db = _ref.read(appDatabaseProvider);
    final chat = _ref.read(activeConversationProvider);
    if (db == null || chat == null) return none;
    final session = captureOpenWebUiConversationRead(_ref, database: db);
    if (session == null) return none;
    final waited = await _untilChangeTried(db, chat.id, messageId);
    if (!waited.asked) return none;
    final op = _requestIn(
      await db.outboxDao.chatQueueWithCompletions(chat.id),
      messageId,
    );
    if (op == null ||
        op.status == OutboxStatus.inFlight ||
        requestCompletionSubmitted(op.payload) ||
        requestCompletionStopped(op.payload)) {
      return (asked: true, info: null);
    }
    final scopedChatId = ChatStorageIdentity(
      rawId: chat.id,
      storage: ChatStorageKind.openWebUi,
    ).scopedId;
    return (
      asked: true,
      info: QueuedCompletionInfo._owned(
        ownership: _QueuedCompletionOwnership(
          session: session,
          scopedChatId: scopedChatId,
        ),
        seq: op.seq,
        blockedBySeq: waited.change,
        chatId: chat.id,
        scopedChatId: scopedChatId,
        assistantMessageId: messageId,
        phase: op.status == OutboxStatus.failed
            ? QueuedCompletionPhase.failed
            : QueuedCompletionPhase.pending,
        isOffline: false,
        lastError: op.lastError,
        nextAttemptAt: op.nextAttemptAt,
        parentGone: op.lastError == kStaleParentError,
      ),
    );
  }

  static OutboxOp? _requestIn(List<OutboxOp> ops, String messageId) => ops
      .where(
        (op) =>
            op.kind == OutboxKind.requestCompletion.name &&
            requestCompletionAnswerIds(op.payload).contains(messageId),
      )
      .firstOrNull;

  /// Waits for an attempt under way of a change that answer [messageId]'s
  /// request goes behind: a retry can't bring that attempt forward, and what
  /// comes of it is retried. An earlier answer is not waited for. Returns
  /// whether the answer has a request, and the first [change] still ahead of
  /// it then, also one whose failure shows nowhere yet.
  static Future<({bool asked, int? change})> _untilChangeTried(
    AppDatabase db,
    String chatId,
    String messageId,
  ) async {
    Iterable<OutboxOp> ahead(List<OutboxOp> ops) {
      final request = _requestIn(ops, messageId)?.seq ?? 0;
      return ops.where(
        (op) =>
            op.seq < request &&
            _isOfChat(op) &&
            op.kind != OutboxKind.requestCompletion.name,
      );
    }

    bool tried(List<OutboxOp> ops) =>
        !ahead(ops).any((op) => op.status == OutboxStatus.inFlight);

    var ops = await db.outboxDao.chatQueueWithCompletions(chatId);
    if (_requestIn(ops, messageId) == null) return (asked: false, change: null);
    if (!tried(ops)) {
      ops = await db.outboxDao
          .watchChatQueuesWithCompletions(chatId: chatId)
          .firstWhere(tried, orElse: () => const []);
    }
    final change = ahead(ops)
        .where(
          (op) =>
              op.status == OutboxStatus.pending ||
              OutboxDao.parkedOpHoldsUpLaterOps(op),
        )
        .firstOrNull;
    return (asked: true, change: change?.seq);
  }

  Future<void> retry(QueuedCompletionInfo info) async {
    final db = _ref.read(appDatabaseProvider);
    if (info.parentGone ||
        db == null ||
        !identical(info._databaseOwner, db) ||
        !info._isCurrent(_ref)) {
      return;
    }
    final (asked: _, :change) = await _untilChangeTried(
      db,
      info.chatId,
      info.assistantMessageId,
    );

    final result = await _runSessionAtomicMutation<bool>(
      info: info,
      database: db,
      mutation: () async {
        if (await _parentGone(db, info.seq)) return false;
        await _rearm(db, info, change);
        return true;
      },
      afterCommit: () async {
        if (!info._isCurrent(_ref)) return;
        await _ref.read(syncEngineProvider.notifier).drainNowForDatabase(db);
      },
    );
    if (!result.committed) return;
  }

  /// Re-arms [info]'s request, and first the op that holds it up, also the
  /// [change] ahead of it that [info] doesn't know of: neither
  /// one refused, as stored now, for a gone parent (sent again it would be
  /// refused again). Each re-arm touches the op only in the state it names.
  Future<void> _rearm(
    AppDatabase db,
    QueuedCompletionInfo info,
    int? change,
  ) async {
    final now = _ref.read(syncClockProvider).nowEpochSeconds();
    for (final blocker in {?info.blockedBySeq, ?change}) {
      if (await _parentGone(db, blocker)) return;
      await db.outboxDao.noteRetryAsked(blocker);
      await db.outboxDao.requeueParked(blocker, nowEpochSeconds: now);
      await db.outboxDao.retryPendingNow(blocker, nowEpochSeconds: now);
    }
    if (info.phase == QueuedCompletionPhase.failed) {
      await db.outboxDao.noteRetryAsked(info.seq);
      await db.outboxDao.requeueParked(info.seq, nowEpochSeconds: now);
    } else {
      await db.outboxDao.retryPendingNow(info.seq, nowEpochSeconds: now);
    }
  }

  /// Manual retry without the frozen `reasoning_effort` (issue #779
  /// recovery): freezes an explicit automatic into the queued completion's
  /// settings snapshot before re-arming, so the replay can neither resend
  /// the rejected value nor fall back to the admitted global default.
  /// Plain [retry] replays the stored snapshot verbatim.
  Future<void> retryWithoutReasoningEffort(QueuedCompletionInfo info) async {
    final db = _ref.read(appDatabaseProvider);
    if (db == null ||
        !identical(info._databaseOwner, db) ||
        !info._isCurrent(_ref)) {
      return;
    }
    final (asked: _, :change) = await _untilChangeTried(
      db,
      info.chatId,
      info.assistantMessageId,
    );

    final result = await _runSessionAtomicMutation<bool>(
      info: info,
      database: db,
      mutation: () async {
        if (await _parentGone(db, info.seq)) return false;
        if (!await db.outboxDao.freezeAutomaticReasoningEffortOnCompletion(
          info.seq,
        )) {
          return false;
        }
        await _rearm(db, info, change);
        return true;
      },
      afterCommit: () async {
        if (!info._isCurrent(_ref)) return;
        await _ref.read(syncEngineProvider.notifier).drainNowForDatabase(db);
      },
    );
    if (!result.committed) return;
  }

  /// Whether request [seq] was refused, as stored now, because the message
  /// it follows is gone: a [QueuedCompletionInfo] read before that refusal
  /// still offers Retry, and sent again it would be refused again.
  static Future<bool> _parentGone(AppDatabase db, int seq) async =>
      (await db.outboxDao.opBySeq(seq))?.lastError == kStaleParentError;

  Future<int> cancel(QueuedCompletionInfo info) async {
    final db = _ref.read(appDatabaseProvider);
    if (db == null ||
        !identical(info._databaseOwner, db) ||
        !info._isCurrent(_ref)) {
      return 0;
    }

    final result = await _runSessionAtomicMutation<int>(
      info: info,
      database: db,
      mutation: () => db.chatsDao.cancelQueuedCompletion(
        info.chatId,
        assistantMessageId: info.assistantMessageId,
        followed: info._ownsActiveConversation(_ref)
            ? followedMessages(_ref.read(chatMessagesProvider))
            : const {},
      ),
    );
    if (!result.committed) return 0;
    final removed = result.value ?? 0;
    if (removed == 0) return await _stoppedOnItsWay(info) ? 1 : 0;
    if (!info._isCurrent(_ref)) return removed;

    final active = _ref.read(activeConversationProvider);
    if (active != null && info._ownsActiveConversation(_ref)) {
      final messages = _ref.read(chatMessagesProvider);
      // One that a message follows stays, ended, as it does in storage.
      final followed = messages.any(
        (m) => m.metadata?['parentId'] == info.assistantMessageId,
      );
      final updatedMessages = [
        for (final message in messages)
          if (message.id != info.assistantMessageId)
            message
          else if (followed)
            message.copyWith(isStreaming: false),
      ];
      if (followed || updatedMessages.length != messages.length) {
        _ref.read(chatMessagesProvider.notifier).setMessages(updatedMessages);
      }

      final updatedActive = inheritNativeHermesConversationProvenance(
        active,
        active.copyWith(messages: updatedMessages, updatedAt: DateTime.now()),
      );
      _ref.read(activeConversationProvider.notifier).set(updatedActive);
      _ref.read(conversationsProvider.notifier).recordActivity(updatedActive);
    }

    DebugLogger.log(
      'cancelled',
      scope: 'chat/queued-completion',
      data: {
        'chatId': info.chatId,
        'assistantMessageId': info.assistantMessageId,
      },
    );
    return removed;
  }

  /// A Cancel that came as the request went out is Stop: whether [info]'s
  /// answer is now being written in the open chat, and was stopped. As for a
  /// Stop, one the server did not take is owed, and asked again.
  Future<bool> _stoppedOnItsWay(QueuedCompletionInfo info) async {
    if (!info._isCurrent(_ref) || !info._ownsActiveConversation(_ref)) {
      return false;
    }
    return await _ref.read(stopAnswerProvider)(info.assistantMessageId) != null;
  }

  /// Holds a managed database lifetime lease and wraps the complete DAO write
  /// in an outer Drift transaction. The session is checked immediately before
  /// and after the mutation; a transition in any awaited admission/DAO window
  /// throws from inside that transaction and rolls every nested DAO write back.
  ///
  /// An auth transition that begins in the final SQLite commit window cannot
  /// close or expose this executor to another account: the manager must wait
  /// for this lease, then the account-isolation coordinator purges it before a
  /// different owner can be certified.
  Future<({bool committed, T? value})> _runSessionAtomicMutation<T>({
    required QueuedCompletionInfo info,
    required AppDatabase database,
    required Future<T> Function() mutation,
    Future<void> Function()? afterCommit,
  }) async {
    final manager = _ref.read(databaseManagerProvider);
    final managedServerId = manager.serverIdForDatabase(database);
    final lease = manager.tryAcquireLease(database);
    if (managedServerId != null && lease == null) {
      return (committed: false, value: null);
    }

    try {
      if (!info._isCurrent(_ref)) {
        return (committed: false, value: null);
      }
      try {
        final value = await database.transaction<T>(() async {
          if (!info._isCurrent(_ref)) {
            throw const _QueuedCompletionSessionRetired();
          }
          await _ref.read(queuedCompletionMutationAdmissionProvider)();
          if (!info._isCurrent(_ref)) {
            throw const _QueuedCompletionSessionRetired();
          }
          final value = await mutation();
          if (!info._isCurrent(_ref)) {
            throw const _QueuedCompletionSessionRetired();
          }
          return value;
        });
        if (info._isCurrent(_ref)) {
          await afterCommit?.call();
        }
        return (committed: true, value: value);
      } on _QueuedCompletionSessionRetired {
        return (committed: false, value: null);
      }
    } finally {
      await lease?.release();
    }
  }
}

String? _assistantMessageIdFromPayload(String rawPayload) {
  try {
    final decoded = jsonDecode(rawPayload);
    if (decoded is Map && decoded['assistantMessageId'] is String) {
      final id = decoded['assistantMessageId'] as String;
      return id.isEmpty ? null : id;
    }
  } catch (_) {}
  return null;
}

/// The non-automatic `reasoning_effort` values frozen in the op's settings
/// snapshot, [chat] saved on the chat and [picked] the picker's admitted one:
/// what a manual replay can put on the wire whatever the picker and the chat
/// hold now (issue #779). A default saved on the chat outranks the pick, so
/// [picked] is null then too. Both are null after a without-effort recovery
/// froze `automatic`.
({String? chat, String? picked})? _frozenReasoningEffortsFromPayload(
  String rawPayload,
) {
  String? explicit(Object? value) =>
      value is String &&
          value.trim().isNotEmpty &&
          value.trim().toLowerCase() != kAutomaticReasoningEffort
      ? value
      : null;
  try {
    final decoded = jsonDecode(rawPayload);
    if (decoded is! Map) return null;
    final settings = OpenWebUiChatSettingsSnapshot.tryFromJson(
      decoded['chatSettings'],
    );
    if (settings == null) return null;
    final chat = explicit(settings.params[kChatParamReasoningEffort]);
    final chatSavedDefault =
        settings.params.containsKey(kChatParamReasoningEffort) && chat == null;
    return (
      chat: chat,
      picked: chatSavedDefault ? null : explicit(settings.reasoningEffort),
    );
  } catch (_) {}
  return null;
}
