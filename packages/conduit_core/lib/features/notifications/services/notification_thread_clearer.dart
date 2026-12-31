import 'dart:async';

import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart'
    show isHermesScheduledSessionSource;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/sync/read_state_sync.dart' show ListedReads;
import 'package:conduit_core/utils/debug_logger.dart';

import '../models/app_notification.dart';
import 'in_app_banners.dart';
import 'notification_threads.dart';

/// The host's [DeliveredNotificationsPort]. Tests override it with a fake.
final deliveredNotificationsPortProvider = Provider<DeliveredNotificationsPort>(
  (ref) => DeliveredNotificationsPort.hostDefault,
);

/// How long a clear waits for the system's list.
const _listWait = Duration(seconds: 5);

DeliveredNotificationsPort _port(dynamic ref) =>
    ref.read(deliveredNotificationsPortProvider) as DeliveredNotificationsPort;

/// What the system shows now. A read that waits on anything asks for it at
/// the press, before its first wait, and hands the answer to its clear, so a
/// notification that arrives during the wait stays. Only the clear waits for
/// it: the read itself never does. Empty when it can't be listed, or not
/// within [_listWait]: then nothing is known to have been there, and nothing
/// is removed. [ref] is a `Ref` or a `ProviderContainer`.
Future<List<DeliveredNotification>> notificationsDeliveredNow(dynamic ref) {
  final delivered = _delivered(ref);
  _bannersThen[delivered] = _banners(ref).newest;
  return delivered;
}

InAppBanners _banners(dynamic ref) =>
    ref.read(inAppBannersProvider) as InAppBanners;

/// The newest banner as [notificationsDeliveredNow] was asked for its answer: one
/// that comes during the read's wait stays, too.
final _bannersThen = Expando<int>();

Future<List<DeliveredNotification>> _delivered(dynamic ref) async {
  try {
    return await _port(ref).delivered().timeout(_listWait);
  } catch (error) {
    DebugLogger.warning(
      'list-delivered-failed',
      scope: 'notifications/system',
      data: {'errorType': error.runtimeType.toString()},
    );
    return const [];
  }
}

/// Removes what is listed under [threads], and the app's own banners of them: of
/// [among] only, when given.
/// [ref] is a `Ref` or a `ProviderContainer`.
void _clear(
  dynamic ref,
  Set<String> threads, {
  Future<List<DeliveredNotification>>? among,
}) {
  if (threads.isEmpty) return;
  _banners(ref).takeAway(
    (notification) => threads.contains(notificationThreadOf(notification)),
    upTo: among == null ? null : _bannersThen[among],
  );
  final port = _port(ref);
  Future<void> clear() async {
    if (among == null) return port.cancelThreads(threads.toList());
    final ids = [
      for (final shown in await among)
        if (threads.contains(shown.thread)) shown.id,
    ];
    if (ids.isNotEmpty) await port.cancel(ids);
  }

  unawaited(
    clear().catchError((Object error) {
      DebugLogger.warning(
        'clear-threads-failed',
        scope: 'notifications/system',
        data: {'errorType': error.runtimeType.toString()},
      );
    }),
  );
}

/// Removes those of [among] that are of Hermes session [sessionId] of
/// [service]'s connection, once the gateway has marked it read. [among] was
/// asked for at the press ([notificationsDeliveredNow]).
void clearHermesSessionThread(
  ProviderContainer container,
  HermesBackendService service,
  String sessionId,
  Future<List<DeliveredNotification>> among,
) {
  final connectionId = service.config.connectionId;
  if (connectionId == null) return;
  _clear(container, {
    notificationThreadOfHermesSession(connectionId, sessionId),
  }, among: among);
}

/// Removes the delivered notifications of chats [chatIds] (scoped ids) of
/// Open WebUI account [openWebUiAccountId], once the user's own Mark as
/// Read or Mark All as Read of them is stored. The account is the one the
/// read was made for, taken before it was stored: a switch meanwhile does
/// not move the clear to another account. A read that waited on the server
/// passes [among], asked for at the press ([notificationsDeliveredNow]).
/// A LibreChat chat, which has no Mark as Read, clears in
/// [libreChatAccountId] as it comes to show.
/// [ref] is a `Ref` or a `ProviderContainer`.
void clearReadChatThreads(
  dynamic ref,
  Iterable<String> chatIds,
  String? openWebUiAccountId, {
  String? libreChatAccountId,
  Future<List<DeliveredNotification>>? among,
}) {
  _clear(ref, {
    for (final id in chatIds)
      ...notificationThreadsOfChat(
        id,
        openWebUiAccountId: openWebUiAccountId,
        libreChatAccountId: libreChatAccountId,
      ),
  }, among: among);
}

/// Removes the pushes for replies in Open WebUI chats that were read after the
/// push was built, on whatever device; for the account in use now, null
/// without one. It is told when each chat was last read, by its id, as the
/// server listed them. Both times are that server's, in whole seconds: a push
/// from the same second may be the newer one, and stays, as does one without a
/// time. So does a notification of the app's own, which has this device's
/// time, and one that says a chat waits, which reading does not answer.
///
/// The app's own banners go for the chats read since their last change, by that
/// server's times in the same list, which holds the reply of a banner that was
/// there before it was asked for: the server stores a reply before it tells of it.
ListedReads? repliesReadElsewhereClearer(Ref ref) {
  final accountId = ref.read(settledActiveAccountIdProvider);
  if (accountId == null) return null;
  final session = ref.read(openWebUiAuthSessionEpochProvider);
  final banners = ref.read(inAppBannersProvider);
  final newest = banners.newest;
  bool stillInUse() =>
      ref.mounted &&
      ref.read(settledActiveAccountIdProvider) == accountId &&
      identical(ref.read(openWebUiAuthSessionEpochProvider), session);
  return (lastReadAts, {readSinceChange = const {}}) {
    if (lastReadAts.isEmpty || !stillInUse()) return;
    final read = {
      for (final id in readSinceChange)
        notificationThreadOfOpenWebUiChat(accountId, id),
    };
    banners.takeAway(
      (notification) =>
          notification.kind != NotificationKind.chatWaiting &&
          read.contains(notificationThreadOf(notification)),
      upTo: newest,
    );
    _logged(
      _clearReadBefore(ref, {
        for (final MapEntry(key: chatId, :value) in lastReadAts.entries)
          notificationThreadOfOpenWebUiChat(accountId, chatId): value,
      }, (_) => stillInUse()),
    );
  };
}

/// Removes the pushes for replies that were built before their thread was
/// read, by the times of [readAt], of the threads for which that
/// [stillCounts].
Future<void> _clearReadBefore(
  Ref ref,
  Map<String, int> readAt,
  bool Function(String thread) stillCounts,
) async {
  final port = _port(ref);
  final ids = [
    for (final (:id, :thread, :built) in await _timedReplies(port))
      if (readAt[thread] case final read?
          when built < read && stillCounts(thread))
        id,
  ];
  if (ids.isNotEmpty) await port.cancel(ids);
}

/// The pushes for replies shown now, with when the server built each.
Future<List<({String id, String thread, int built})>> _timedReplies(
  DeliveredNotificationsPort port,
) async {
  // The times last: one replaced by a newer alert meanwhile has that one's.
  final shown = await port.delivered().timeout(_listWait);
  final builtAt = await port.replyTimes().timeout(_listWait);
  return [
    for (final (:id, :thread) in shown)
      if (builtAt[id] case final built? when built > 0)
        (id: id, thread: thread, built: built),
  ];
}

void _logged(Future<void> clear) => unawaited(
  clear.catchError((Object error) {
    DebugLogger.warning(
      'clear-read-elsewhere-failed',
      scope: 'notifications/system',
      data: {'errorType': error.runtimeType.toString()},
    );
  }),
);

/// Tells what an answer about read Hermes sessions no longer says: nothing
/// once a newer one was asked for, and nothing of a session marked unread
/// here after it was asked for, or being marked so now.
final class _HermesReadState {
  int _newest = 0;
  final _marking = <String>[];

  /// Those marked since the newest answer was asked for.
  final _marked = <String>{};

  int ask() {
    _marked.clear();
    return ++_newest;
  }

  bool stillCounts(int asked, String thread) =>
      asked == _newest &&
      !_marking.contains(thread) &&
      !_marked.contains(thread);

  Future<void> marking(String thread, Future<void> Function() save) async {
    _marking.add(thread);
    try {
      await save();
    } finally {
      // One that failed may have reached Hermes too.
      _marking.remove(thread);
      _marked.add(thread);
    }
  }
}

final _hermesReadStateProvider = Provider((ref) => _HermesReadState());

/// Runs [save], which marks Hermes session [sessionId] of [service]'s
/// connection unread: an answer from before it is stored takes none of the
/// session's alerts away ([hermesRepliesReadElsewhereProvider]).
Future<void> markingHermesSessionUnread(
  Ref ref,
  HermesBackendService service,
  String sessionId,
  Future<void> Function() save,
) {
  final connectionId = service.config.connectionId;
  if (connectionId == null) return save();
  return ref
      .read(_hermesReadStateProvider)
      .marking(
        notificationThreadOfHermesSession(connectionId, sessionId),
        save,
      );
}

/// Removes the pushes for replies in Hermes sessions that were read after the
/// push was built, on whatever device, as [repliesReadElsewhereClearer] does
/// for chats. The sessions are asked for as the app starts or comes back, and
/// only while such a push is shown. The plain API server says no read time,
/// and is not asked.
final hermesRepliesReadElsewhereProvider = Provider<void>((ref) {
  Future<void> clear(bool Function() mayAsk) async {
    final service = ref.read(hermesApiServiceProvider);
    final connectionId = service?.config.connectionId;
    if (service == null ||
        connectionId == null ||
        service.config.mode != HermesBackendMode.desktopGateway) {
      return;
    }
    String threadOf(String id) =>
        notificationThreadOfHermesSession(connectionId, id);
    final shown = await _timedReplies(_port(ref));
    if (!shown.any((push) => push.thread.startsWith(threadOf('')))) return;
    // Nor a client closed meanwhile: its request could open a web view that
    // nothing closes.
    if (!mayAsk() || !identical(ref.read(hermesApiServiceProvider), service)) {
      return;
    }
    final reads = ref.read(_hermesReadStateProvider);
    final asked = reads.ask();
    bool stillCounts(String thread) =>
        ref.mounted &&
        reads.stillCounts(asked, thread) &&
        identical(ref.read(hermesApiServiceProvider), service) &&
        ref
                .read(hermesConfigProvider.notifier)
                .captureSessionActionAdmission() !=
            null;
    // An older gateway lists scheduled runs all the same.
    await _clearReadBefore(ref, {
      for (final session in await service.listSessions(
        excludeScheduledRuns: true,
      ))
        if (session case {'id': final String id, 'last_read_at': final num at}
            when !isHermesScheduledSessionSource(session['source'] as String?))
          threadOf(id): at.floor(),
    }, stillCounts);
  }

  _atStartAndReturn(ref, hermesApiServiceProvider, clear);
});

/// The Open WebUI account signed in and in use, with its session. Null while a
/// switch has changed only one of account and service.
final _openWebUiInUse =
    Provider<({String accountId, ApiService api, Object session})?>((ref) {
      final accountId = ref.watch(settledActiveAccountIdProvider);
      final api = ref.watch(apiServiceProvider);
      final session = ref.watch(openWebUiAuthSessionEpochProvider);
      return accountId == null ||
              api == null ||
              api.serverConfig.id != accountId ||
              !ref.watch(isAuthenticatedProvider2)
          ? null
          : (accountId: accountId, api: api, session: session);
    });

/// The same for messages in Open WebUI channels. The channel list says no read
/// time, so each channel with such a push is asked for by itself. The push of
/// a thread reply has no time here and stays: Open WebUI reads the whole
/// channel once it is on screen, its closed threads too.
final channelMessagesReadElsewhereProvider = Provider<void>((ref) {
  Future<void> clear(bool Function() mayAsk) async {
    final inUse = ref.read(_openWebUiInUse);
    if (inUse == null) return;
    String threadOf(String id) =>
        notificationThreadOfChannel(inUse.accountId, id);
    final prefix = threadOf('');
    final channels = {
      for (final push in await _timedReplies(_port(ref)))
        if (push.thread.startsWith(prefix))
          push.thread.substring(prefix.length),
    };
    bool stillInUse() => ref.mounted && ref.read(_openWebUiInUse) == inUse;
    for (final id in channels) {
      if (!mayAsk() || !stillInUse()) return;
      // One that can't be read, as one left meanwhile, keeps no other waiting.
      _logged(() async {
        final channel = await inUse.api.getChannel(id);
        // In nanoseconds, from Open WebUI 0.6.41 on.
        if (channel['last_read_at'] case final int at) {
          await _clearReadBefore(ref, {
            threadOf(id): at ~/ 1000000000,
          }, (_) => stillInUse());
        }
      }());
    }
  }

  _atStartAndReturn(ref, _openWebUiInUse, clear);
});

/// Runs [clear] now, whenever [source] changes and at each return to the app.
/// It is told whether it may ask a server: not while the app is hidden, as it
/// runs again when that comes back, nor once it runs again.
void _atStartAndReturn<T>(
  Ref ref,
  ProviderListenable<T> source,
  Future<void> Function(bool Function() mayAsk) clear,
) {
  var looks = 0;
  void look() {
    final mine = ++looks;
    _logged(
      clear(
        () =>
            mine == looks &&
            ref.mounted &&
            !(ref.read(appLifecycleProvider).current?.isBackground ?? false),
      ),
    );
  }

  ref.listen(source, (_, _) => look(), fireImmediately: true);
  final lifecycle = ref.read(appLifecycleProvider).changes.listen((phase) {
    if (phase == AppLifecyclePhase.resumed) look();
  });
  ref.onDispose(lifecycle.cancel);
}

/// Removes the delivered notifications of what is read here: a chat, a
/// Hermes session or a channel as it comes to show ([ShownChats],
/// `hermesSessionsOnScreen`, `shownChannelsProvider`: on screen, the
/// app in front, nothing over it). A selected channel that comes to show
/// again is read too, as its page's load reads it. The user's own Mark as Read and Mark All
/// as Read clear once they are stored ([clearReadChatThreads],
/// [clearHermesSessionThread]). A read made on another device clears what
/// [repliesReadElsewhereClearer], [hermesRepliesReadElsewhereProvider] and
/// [channelMessagesReadElsewhereProvider] can tell it covered. The host keeps
/// it alive from startup.
final notificationThreadClearerProvider = Provider<void>((ref) {
  ref
    ..listen(hermesRepliesReadElsewhereProvider, (_, _) {})
    ..listen(channelMessagesReadElsewhereProvider, (_, _) {});

  /// The ids [next] shows that [previous] did not.
  Set<String> cameToShow(
    Map<String, String>? previous,
    Map<String, String> next,
  ) => next.values.toSet().difference(previous?.values.toSet() ?? const {});

  ref.listen<Map<String, String>>(shownChatsProvider, (previous, next) {
    clearReadChatThreads(
      ref,
      cameToShow(previous, next),
      ref.read(settledActiveAccountIdProvider),
      libreChatAccountId: ref.read(activeLibreChatAccountProvider)?.id,
    );
  }, fireImmediately: true);

  listenToHermesSessionsOnScreen(ref, (came) {
    final connectionId = ref.read(hermesActiveConnectionIdProvider);
    if (connectionId == null) return;
    _clear(ref, {
      for (final session in came)
        notificationThreadOfHermesSession(connectionId, session),
    });
  }, fireImmediately: true);

  ref.listen<Map<String, String>>(shownChannelsProvider, (previous, next) {
    final shown = cameToShow(previous, next);
    for (final channel in shown) {
      _readChannelShownAgain(ref, channel);
    }
    final accountId = ref.read(settledActiveAccountIdProvider);
    if (accountId == null) return;
    _clear(ref, {
      for (final channel in shown)
        notificationThreadOfChannel(accountId, channel),
    });
  }, fireImmediately: true);
});

/// Reads [channelId] as its page's load does, here and on the server, when
/// its page comes to show again with messages counted unread while it was
/// covered or the app was away. The page is not loaded again then. A channel
/// not yet selected is still loading, and its load reads it.
void _readChannelShownAgain(Ref ref, String channelId) {
  if (ref.read(activeChannelProvider)?.id != channelId) return;
  final listed = ref.read(channelsListProvider).value ?? const [];
  if (!listed.any((c) => c.id == channelId && c.unreadCount > 0)) return;
  ref.read(channelSocketHandlerProvider.notifier).emitLastReadAt(channelId);
  ref.read(channelsListProvider.notifier).markRead(channelId);
}
