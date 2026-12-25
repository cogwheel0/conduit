import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart'
    show OutboxKind, OutboxStatus;
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/database/daos/outbox_tailscale_release.dart'
    show isTailscaleHeld;
import 'package:conduit_core/database/daos/outbox_timed_deferral.dart'
    show kTimedDeferral, kUntimedDeferral;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        chatMessagesProvider,
        clearReasoningEffortForRetry,
        errorMentionsReasoningEffort,
        modelByIdOrSelected,
        reasoningEffortOptedIn;
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show isSettingsUnreadError;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'event_bus.dart';

/// Answers whose request is waiting in the outbox: sent while offline, or
/// retried after failing (the core's queued completions, as the mobile app
/// shows them on the answer with Retry and Cancel).
///
/// * [forChat] says what each answer of a chat shows, for `chats.get`.
/// * Every queued completion of the account's database is watched: when a
///   chat's change (one goes out, fails, is removed) or the connection
///   comes or goes, `chats.changed` names the chat, so a window showing it
///   fetches it again, and [onChanged] tells the turns service, which keeps
///   a chat's scope open while it has answers waiting.
final class QueuedCompletionsService {
  QueuedCompletionsService(this._container, this._events) {
    _database = _container.listen<AppDatabase?>(
      appDatabaseProvider,
      (_, next) => _watch(next),
      fireImmediately: true,
    );
    // Each queued answer says whether it waits for the connection, and a
    // request that failed before the connection went is queued only while
    // it stays down (`queuedCompletionDisplaysOf`).
    _online = _container.listen<bool>(isOnlineProvider, (previous, next) {
      if (previous != next) _show(connectionChanged: true);
    });
    // Why an answer waits can change with Tailscale or a routing
    // ([queuedAlwaysRefusalProvider]): each queued chat is named again when
    // it does.
    _reason = _container.listen(queuedAlwaysRefusalProvider, (previous, next) {
      if (previous != next) _show(connectionChanged: true);
    });
  }

  final ProviderContainer _container;
  final EventBus _events;

  late final ProviderSubscription<AppDatabase?> _database;
  late final ProviderSubscription<bool> _online;
  late final ProviderSubscription<Object?> _reason;
  StreamSubscription<List<OutboxOp>>? _ops;

  /// The ops [_show] last showed: the live ops of every chat with a queued
  /// completion.
  List<OutboxOp> _lastOps = const <OutboxOp>[];

  /// Each chat's queued ops, as a signature of what they show.
  Map<String, String> _byChat = <String, String>{};

  /// The answers of each chat shown queued now.
  Map<String, Set<String>> _queued = <String, Set<String>>{};

  /// Answers seen queued in each chat, kept until their answer streams: a
  /// queued answer that goes out streams into the chat's open scope, and
  /// the turns service follows it as a turn of its own.
  final Map<String, Set<String>> _seen = <String, Set<String>>{};

  /// A chat's queued answers changed.
  void Function(String chatId)? onChanged;

  /// Whether [chatId] has answers waiting to go out.
  bool hasQueued(String chatId) => _byChat.containsKey(chatId);

  /// Whether [messageId]'s answer in [chatId] shows as queued now: its
  /// request waits in the outbox, and is not going out at this moment.
  bool isQueued(String chatId, String messageId) =>
      _queued[chatId]?.contains(messageId) ?? false;

  /// [chatId]'s answers with a request in the outbox ([answerStates]).
  Map<String, AnswerState> answersOf(String chatId) =>
      answerStates(
        _lastOps.where((op) => op.chatId == chatId),
        isOnline: _container.read(isOnlineProvider),
      )[chatId] ??
      const {};

  /// Whether [messageId] in [chatId] was waiting to go out, and has not
  /// been followed since ([followed]).
  bool wasQueued(String chatId, String messageId) =>
      _seen[chatId]?.contains(messageId) ?? false;

  /// [messageId]'s answer is streaming and followed as a turn.
  void followed(String chatId, String messageId) {
    final seen = _seen[chatId];
    seen?.remove(messageId);
    if (seen != null && seen.isEmpty) _seen.remove(chatId);
  }

  /// What each queued answer of [chatId] shows, by its message id, and the
  /// [answerStates] of the chat, from one read of the outbox: what one says of
  /// an answer, Cancel or Stop, the other does too.
  Future<
    ({Map<String, QueuedCompletionDto> queued, Map<String, AnswerState> states})
  >
  forChat(String chatId) async {
    const none = (
      queued: <String, QueuedCompletionDto>{},
      states: <String, AnswerState>{},
    );
    final db = _container.read(appDatabaseProvider);
    if (db == null) return none;
    final List<OutboxOp> ops;
    try {
      ops = await db.outboxDao.chatQueueWithCompletions(chatId);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'queued-completions-read-failed',
        scope: 'daemon/queued',
        error: error,
        stackTrace: stackTrace,
      );
      return none;
    }
    final online = _container.read(isOnlineProvider);
    final states = answerStates(ops, isOnline: online)[chatId] ?? const {};
    final queued = <String, QueuedCompletionDto>{
      for (final MapEntry(:key, :value) in queuedCompletionDisplaysOf(
        ops,
        isOnline: online,
      ).entries)
        key: queuedCompletionDto(
          value,
          reasoningEffortRejected: await _rejectsEffort(db, chatId, value),
          alwaysRefused: _container.read(queuedAlwaysRefusalProvider)?.name,
        ),
    };
    return (queued: queued, states: states);
  }

  /// [queuedCompletionRejectsReasoningEffort] for [shown], through the model
  /// that wrote its answer and the chat's saved params, as the phone's answer
  /// decides it. Only a failure that names the parameter reads them.
  Future<bool> _rejectsEffort(
    AppDatabase db,
    String chatId,
    QueuedCompletionDisplay shown,
  ) async {
    if (!shown.isFailed ||
        !errorMentionsReasoningEffort(shown.lastError ?? '')) {
      return false;
    }
    try {
      final answer = await db.messagesDao.getMessage(
        chatId,
        shown.assistantMessageId,
      );
      final params = await db.chatsDao.getChatParams(chatId);
      final model = modelByIdOrSelected(_container, answer?.model);
      return queuedCompletionRejectsReasoningEffort(
        shown,
        model,
        liveOptIn: reasoningEffortOptedIn(
          _container,
          chatParams: params,
          model: model,
        ),
      );
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'queued-effort-read-failed',
        scope: 'daemon/queued',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  void _watch(AppDatabase? db) {
    unawaited(_ops?.cancel());
    _ops = null;
    final before = _byChat.keys.toList();
    _byChat = <String, String>{};
    _queued = <String, Set<String>>{};
    _lastOps = const <OutboxOp>[];
    _seen.clear();
    for (final chatId in before) {
      _announce(chatId);
    }
    if (db == null) return;
    _ops = db.outboxDao.watchChatQueuesWithCompletions().listen(
      (ops) {
        _lastOps = ops;
        _show();
      },
      onError: (Object error, StackTrace stackTrace) => DebugLogger.error(
        'queued-completions-watch-failed',
        scope: 'daemon/queued',
        error: error,
        stackTrace: stackTrace,
      ),
    );
  }

  /// Works out which answers show queued now, and names every chat whose
  /// queued answers changed (all of them when the connection did).
  void _show({bool connectionChanged = false}) {
    final online = _container.read(isOnlineProvider);
    final next = <String, StringBuffer>{};
    final byChat = <String, List<OutboxOp>>{};
    // A chat whose only request is being sent has nothing queued to show.
    final waiting = {
      for (final op in _lastOps)
        if (op.kind == OutboxKind.requestCompletion.name &&
            op.status != OutboxStatus.inFlight)
          op.chatId,
    };
    for (final op in _lastOps) {
      final chatId = op.chatId;
      if (chatId == null || chatId.isEmpty || !waiting.contains(chatId)) {
        continue;
      }
      next
          .putIfAbsent(chatId, StringBuffer.new)
          .write(
            '${op.seq}:${op.kind}:${op.status}:${op.attempts}:${op.lastError};',
          );
      (byChat[chatId] ??= <OutboxOp>[]).add(op);
    }
    final queued = <String, Set<String>>{};
    for (final MapEntry(key: chatId, value: chatOps) in byChat.entries) {
      final shown = queuedCompletionDisplaysOf(chatOps, isOnline: online).keys;
      if (shown.isEmpty) continue;
      queued[chatId] = shown.toSet();
      (_seen[chatId] ??= <String>{}).addAll(shown);
    }
    _queued = queued;
    final signatures = <String, String>{
      for (final entry in next.entries) entry.key: entry.value.toString(),
    };
    final changed = <String>{
      for (final chatId in {..._byChat.keys, ...signatures.keys})
        if (connectionChanged || _byChat[chatId] != signatures[chatId]) chatId,
    };
    _byChat = signatures;
    for (final chatId in changed) {
      _announce(chatId);
      onChanged?.call(chatId);
    }
  }

  void _announce(String chatId) => _events.emit(
    ConduitEventSpecs.chatsChanged,
    ChatsChanged(chatId: chatId),
  );

  void dispose() {
    _database.close();
    _online.close();
    _reason.close();
    unawaited(_ops?.cancel());
  }
}

/// The type and status the outbox keeps before a refusal's words
/// (`SyncTerminalException(400): Chat completion failed (400): …`).
final RegExp _refusalPrefix = RegExp(
  r'^(?:SyncTerminalException\(\w*\): )?(?:Chat completion failed \(\d+\): )?',
);

/// [display] as the wire carries it: a refusal's error is the server's
/// words alone, without the type and status the outbox keeps before them.
/// [alwaysRefused] is said only for an answer still waiting, not one that
/// failed.
QueuedCompletionDto queuedCompletionDto(
  QueuedCompletionDisplay display, {
  bool reasoningEffortRejected = false,
  String? alwaysRefused,
}) {
  // `offline` alone, a Tailscale hold or another wait is the outbox's own
  // mark, not a server's words.
  final raw = display.lastError?.trim();
  // Stripped before trimming: a refusal with no words ends in a prefix's
  // own space.
  final error =
      isSettingsUnreadError(raw) ||
          raw == 'offline' ||
          raw == kTimedDeferral ||
          (raw?.startsWith(kUntimedDeferral) ?? false) ||
          isTailscaleHeld(raw) ||
          raw == kHttpsOnlyError
      ? null
      : display.lastError?.trimLeft().replaceFirst(_refusalPrefix, '').trim();
  return QueuedCompletionDto(
    failed: display.showsFailed,
    offline: display.isOffline,
    error: error == null || error.isEmpty ? null : error,
    errorType: display.settingsUnread
        ? 'settingsUnread'
        : display.httpsOnly
        ? 'httpsOnly'
        : null,
    reasoningEffortRejected: reasoningEffortRejected,
    parentGone: display.parentGone,
    alwaysRefused: display.showsFailed ? null : alwaysRefused,
  );
}

/// Retry Without Reasoning Effort's first step, as the phone's answer takes
/// it: the picker's effort for the model that wrote [info]'s answer in
/// [scope]'s chat, and for a model sent it, the chat's saved one, go back to
/// Automatic. Best effort: the retry strips the effort from its own request
/// whatever this says, and false says an opt-in may outlive it for later
/// sends ([clearReasoningEffortForRetry]).
Future<bool> clearEffortForQueuedRetry(
  ProviderContainer scope,
  QueuedCompletionInfo info,
) {
  final answer = scope
      .read(chatMessagesProvider)
      .where((message) => message.id == info.assistantMessageId)
      .firstOrNull;
  return clearReasoningEffortForRetry(
    scope,
    modelByIdOrSelected(scope, answer?.model),
  );
}
