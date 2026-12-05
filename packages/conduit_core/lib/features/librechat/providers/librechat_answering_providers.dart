import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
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

  /// Records whether [conversationId], a chat of account [accountId], waits;
  /// a chat of an account left since is not this account's.
  void setFor(
    String? accountId,
    String conversationId, {
    required bool awaiting,
  }) {
    if (accountId != _accountId) return;
    if (state.contains(conversationId) == awaiting) return;
    state = awaiting
        ? {...state, conversationId}
        : ({...state}..remove(conversationId));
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

/// How often the server is asked while it lists a chat: a reply that ends
/// elsewhere stops showing within this.
const Duration kLibreChatAnsweringPollWhileListed = Duration(seconds: 10);

/// How often it is asked while it lists none: a reply started on another
/// device shows within this.
const Duration kLibreChatAnsweringPollIdle = Duration(seconds: 60);

/// The waits between asks. Tests replace it to run without real time.
final libreChatAnsweringPollSleepProvider =
    Provider<Future<void> Function(Duration)>((ref) => Future<void>.delayed);

/// Keeps [libreChatServerAnsweringProvider] current while LibreChat owns the
/// Chats tab, the app is in front and online. Anything else empties it: a
/// listing that cannot be refreshed would keep a row spinning after its
/// reply ended. So does a failed ask.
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
  bool _disposed = false;

  /// Bumped whenever an answer in flight stops being worth applying.
  int _generation = 0;
  bool _asking = false;

  /// When each chat's reply last ended here, on [_clock]: an answer asked
  /// for before then may still list it.
  int _clock = 0;
  final Map<String, int> _endedHereAt = <String, int>{};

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
    // A reply that ended here is over, whatever the last answer said.
    _ref.listen(libreChatActiveGenerationsProvider, (previous, next) {
      final ended = (previous ?? const <String>{}).difference(next);
      if (ended.isEmpty) return;
      _clock++;
      for (final id in ended) {
        _endedHereAt[id] = _clock;
      }
      _listed._forget(ended);
    });
    _restart();
  }

  bool get _foreground => !(_phase?.isBackground ?? false);

  bool get _mayAsk =>
      !_disposed &&
      _foreground &&
      _ref.read(isOnlineProvider) &&
      _ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat &&
      _ref.read(libreChatStreamClientProvider) != null;

  void _restart() {
    _generation++;
    _asking = false;
    _endedHereAt.clear();
    _listed._replace(const <String>{});
    if (_mayAsk) unawaited(_ask());
  }

  /// Asks again after [after], unless something restarted the asking
  /// meanwhile.
  void _schedule(Duration after) {
    final generation = _generation;
    unawaited(
      _ref.read(libreChatAnsweringPollSleepProvider)(after).then((_) {
        if (!_disposed && generation == _generation) unawaited(_ask());
      }),
    );
  }

  Future<void> _ask() async {
    if (_asking || !_mayAsk) return;
    final client = _ref.read(libreChatStreamClientProvider)!;
    final generation = _generation;
    final askedAt = _clock;
    _asking = true;
    Set<String>? listed;
    try {
      listed = (await client.activeConversations()).toSet();
    } on Object catch (error) {
      DebugLogger.warning(
        'active-list-failed',
        scope: 'librechat/answering',
        data: {'error': error.runtimeType.toString()},
      );
    }
    if (_disposed || generation != _generation) return;
    _asking = false;
    if (!identical(client, _ref.read(libreChatStreamClientProvider))) return;
    if (listed == null) {
      _listed._replace(const <String>{});
      _schedule(kLibreChatAnsweringPollIdle);
      return;
    }
    listed.removeWhere((id) => (_endedHereAt[id] ?? 0) > askedAt);
    final left = _ref.read(libreChatServerAnsweringProvider).difference(listed);
    _listed._replace(listed);
    if (left.isNotEmpty) _pullEndedReplies();
    _schedule(
      listed.isEmpty
          ? kLibreChatAnsweringPollIdle
          : kLibreChatAnsweringPollWhileListed,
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
    unawaited(_lifecycle?.cancel());
  }
}
