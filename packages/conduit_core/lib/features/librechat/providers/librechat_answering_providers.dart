import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Conversations whose LibreChat reply, run in this app session, waits for
/// the user to approve a tool call or answer a question. Per account, as
/// [libreChatActiveGenerationsProvider] is.
final libreChatAwaitingApprovalProvider =
    NotifierProvider<LibreChatAwaitingApproval, Set<String>>(
      LibreChatAwaitingApproval.new,
    );

class LibreChatAwaitingApproval extends Notifier<Set<String>> {
  String? _accountId;

  @override
  Set<String> build() {
    _accountId = ref.watch(
      activeLibreChatAccountProvider.select((account) => account?.id),
    );
    return const <String>{};
  }

  /// Lists the chats of the account in use among [paused], every pause of
  /// a run still going, by the account the run writes for.
  void publish(Iterable<({String? accountId, String conversationId})> paused) {
    final next = <String>{
      for (final pause in paused)
        if (pause.accountId == _accountId) pause.conversationId,
    };
    if (next.length == state.length && state.containsAll(next)) return;
    state = next;
  }
}

/// Conversations the LibreChat server lists as generating for the account
/// in use (`GET /api/agents/chat/active`), as [libreChatServerAnsweringPollProvider]
/// last read them: replies started on another device, or before this app
/// was relaunched. The server lists a run paused on an approval too. Empty
/// wherever nothing polls.
final libreChatServerAnsweringProvider =
    NotifierProvider<LibreChatServerAnswering, Set<String>>(
      LibreChatServerAnswering.new,
    );

class LibreChatServerAnswering extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.watch(activeLibreChatAccountProvider.select((account) => account?.id));
    return const <String>{};
  }

  void _replace(Set<String> conversationIds) {
    if (conversationIds.length == state.length &&
        state.containsAll(conversationIds)) {
      return;
    }
    state = Set<String>.unmodifiable(conversationIds);
  }

  void _forget(Iterable<String> conversationIds) {
    final next = {...state}..removeAll(conversationIds);
    if (next.length != state.length) state = next;
  }
}

/// Each list [libreChatServerAnsweringPollProvider] reads from the server, as
/// it lands, unchanged ones too; no failed ask.
final libreChatServerAnsweringReadsProvider =
    Provider<StreamController<Set<String>>>((ref) {
      final reads = StreamController<Set<String>>.broadcast(sync: true);
      ref.onDispose(reads.close);
      return reads;
    });

/// How often the server is asked while it lists a chat: a reply that ends
/// elsewhere stops showing within this. While it lists none, nothing waits:
/// it is asked again when the app comes to the front, signs in or comes
/// back online, and after each pull of the LibreChat chat list.
const Duration kLibreChatAnsweringPollWhileListed = Duration(seconds: 10);

/// Starts the wait before the next ask. Tests replace it to run without
/// real time.
final libreChatAnsweringPollTimerProvider =
    Provider<Timer Function(Duration, void Function())>((ref) => Timer.new);

/// Keeps [libreChatServerAnsweringProvider] current while LibreChat owns the
/// Chats tab, the app is in front and online. Anything else empties it: a
/// listing that cannot be refreshed would keep a row spinning after its
/// reply ended. So does a failed ask. A server without the list (older than
/// LibreChat 0.8.2) is not asked again until the account or session changes.
///
/// Held by the phone app's startup only. The Mac's windows do not draw a
/// chat's answering, and its daemon reports the turns it runs itself, so
/// `conduitd` leaves this unheld and asks the server nothing.
final libreChatServerAnsweringPollProvider = Provider<void>((ref) {
  final poll = _LibreChatAnsweringPoll(ref);
  ref.onDispose(poll._dispose);
  poll._start();
});

final class _LibreChatAnsweringPoll {
  _LibreChatAnsweringPoll(this._ref);

  final Ref _ref;
  StreamSubscription<AppLifecyclePhase>? _lifecycle;
  AppLifecyclePhase? _phase;
  Timer? _wait;
  bool _disposed = false;

  /// Bumped whenever an answer in flight stops being worth applying.
  int _generation = 0;
  bool _asking = false;

  /// Something asked while an ask was out: that answer may predate it, so
  /// one more goes once it lands.
  bool _askAgain = false;

  /// The session whose server has no list, and the one a failure was last
  /// logged for: each is said once, not on every ask.
  LibreChatStreamClient? _withoutList;
  LibreChatStreamClient? _failureLoggedFor;

  /// When each chat's reply last ended here, on [_clock]: an answer asked
  /// for before then may still list it.
  int _clock = 0;
  final Map<String, int> _endedHereAt = <String, int>{};

  /// The chats a failed ask took off the list: one the next answer leaves
  /// out has ended, and its answer is pulled.
  final Set<String> _clearedByFailure = <String>{};

  LibreChatServerAnswering get _listed =>
      _ref.read(libreChatServerAnsweringProvider.notifier);

  void _start() {
    final lifecycle = _ref.read(appLifecycleProvider);
    _phase = lifecycle.current;
    _lifecycle = lifecycle.changes.listen((phase) {
      final wasForeground = _foreground;
      _phase = phase;
      if (wasForeground != _foreground) _restart();
    });
    _ref.listen(libreChatStreamClientProvider, (previous, next) {
      if (!identical(previous, next)) _restart();
    });
    _ref.listen(primaryAccountKindProvider, (previous, next) {
      if (previous != next) _restart();
    });
    _ref.listen(isOnlineProvider, (previous, next) {
      if (previous != next) _restart();
    });
    _ref.listen(libreChatListPullsProvider, (_, _) => unawaited(_ask()));
    // A reply that ended here is over, whatever the last answer said.
    _ref.listen(libreChatActiveGenerationsProvider, (previous, next) {
      final ended = (previous ?? const <String>{}).difference(next);
      if (ended.isEmpty) return;
      _clock++;
      for (final id in ended) {
        _endedHereAt[id] = _clock;
      }
      _clearedByFailure.removeAll(ended);
      _listed._forget(ended);
    });
    // After this build: a list an earlier poll left is emptied, and a
    // provider may not change another while it builds.
    scheduleMicrotask(_restart);
  }

  bool get _foreground => !(_phase?.isBackground ?? false);

  bool get _mayAsk {
    if (_disposed || !_foreground || !_ref.read(isOnlineProvider)) {
      return false;
    }
    if (_ref.read(primaryAccountKindProvider) != PrimaryAccountKind.libreChat) {
      return false;
    }
    final client = _ref.read(libreChatStreamClientProvider);
    return client != null && !identical(client, _withoutList);
  }

  void _restart() {
    if (_disposed) return;
    _generation++;
    _asking = false;
    _askAgain = false;
    _cancelWait();
    _endedHereAt.clear();
    _clearedByFailure.clear();
    _listed._replace(const <String>{});
    if (_mayAsk) unawaited(_ask());
  }

  void _cancelWait() {
    _wait?.cancel();
    _wait = null;
  }

  Future<void> _ask() async {
    if (!_mayAsk) return;
    if (_asking) {
      _askAgain = true;
      return;
    }
    final client = _ref.read(libreChatStreamClientProvider)!;
    final generation = _generation;
    final askedAt = _clock;
    _asking = true;
    Set<String>? listed;
    Object? failure;
    try {
      listed = (await client.activeConversations()).toSet();
    } on Object catch (error) {
      failure = error;
    }
    if (_disposed || generation != _generation) return;
    _asking = false;
    if (!identical(client, _ref.read(libreChatStreamClientProvider))) return;
    _land(client, listed, failure, askedAt);
    if (_askAgain) {
      _askAgain = false;
      unawaited(_ask());
    }
  }

  void _land(
    LibreChatStreamClient client,
    Set<String>? listed,
    Object? failure,
    int askedAt,
  ) {
    if (listed == null) {
      _failed(client, failure);
      return;
    }
    final known = listed.length;
    listed.removeWhere((id) => (_endedHereAt[id] ?? 0) > askedAt);
    // A chat whose reply ended here after this ask went out may have
    // started again elsewhere: ask once more. That ask goes out after the
    // end, so the end no longer removes the chat from its answer.
    if (listed.length < known) _askAgain = true;
    final left = {
      ..._ref.read(libreChatServerAnsweringProvider),
      ..._clearedByFailure,
    }.difference(listed);
    _clearedByFailure.clear();
    _listed._replace(listed);
    _ref.read(libreChatServerAnsweringReadsProvider).add({...listed});
    _cancelWait();
    if (listed.isNotEmpty) {
      _wait = _ref.read(libreChatAnsweringPollTimerProvider)(
        kLibreChatAnsweringPollWhileListed,
        () {
          _wait = null;
          unawaited(_ask());
        },
      );
    }
    // A reply that ended elsewhere: the list fetches what it wrote. That
    // pull asks once more, finding none left, so it pulls nothing again.
    if (left.isNotEmpty) _pullEndedReplies();
  }

  void _failed(LibreChatStreamClient client, Object? error) {
    _clearedByFailure.addAll(_ref.read(libreChatServerAnsweringProvider));
    _listed._replace(const <String>{});
    _cancelWait();
    final unsupported =
        error is LibreChatApiException && error.statusCode == 404;
    if (unsupported) _withoutList = client;
    if (identical(_failureLoggedFor, client)) return;
    _failureLoggedFor = client;
    DebugLogger.warning(
      unsupported ? 'active-list-unsupported' : 'active-list-failed',
      scope: 'librechat/answering',
      data: {'error': error.runtimeType.toString()},
    );
  }

  /// A reply that ended elsewhere: the list fetches what it wrote rather
  /// than wait for the next pull.
  void _pullEndedReplies() {
    try {
      unawaited(
        _ref
            .read(libreChatPrimarySyncProvider)
            .requestPull(reason: 'librechat-answer-ended')
            .then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    } on Object catch (error) {
      DebugLogger.warning(
        'ended-pull-failed',
        scope: 'librechat/answering',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }

  void _dispose() {
    _disposed = true;
    _generation++;
    _cancelWait();
    unawaited(_lifecycle?.cancel());
  }
}
