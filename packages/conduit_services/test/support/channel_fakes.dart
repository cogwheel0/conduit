library;

import 'dart:async';

import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';

/// Two channels and a direct one.
class ListedChannels extends ChannelsList {
  int refreshes = 0;

  void publish(AsyncValue<List<Channel>> next) => state = next;

  @override
  Future<void> refresh({bool quiet = false}) async => refreshes += 1;

  @override
  Future<List<Channel>> build() async => const <Channel>[
    Channel(id: 'c1', name: 'garden-club', type: 'group', userId: 'me'),
    Channel(
      id: 'c2',
      name: 'allotment',
      type: 'group',
      userId: 'u2',
      isChannelMuted: true,
    ),
    Channel(
      id: 'dm1',
      name: '',
      type: 'dm',
      users: <Map<String, dynamic>>[
        <String, dynamic>{'id': 'me', 'name': 'Robin'},
        <String, dynamic>{'id': 'u2', 'name': 'Juniper'},
      ],
    ),
  ];
}

/// A connection in its channels' rooms, whose events a test sends.
class FakeChannelSocket implements SocketService {
  final List<(String?, SocketChannelEventHandler)> _channel =
      <(String?, SocketChannelEventHandler)>[];
  final List<SocketAppEventHandler> _app = <SocketAppEventHandler>[];
  final StreamController<void> _reconnects = StreamController<void>.broadcast();
  final List<String> emitted = <String>[];

  @override
  void Function()? roomsJoinedHandler;

  @override
  bool get isConnected => true;

  @override
  String? signedInUserId = 'me';

  void channel(Map<String, dynamic> event) {
    for (final (channelId, handler) in List.of(_channel)) {
      if (channelId != null && channelId != event['channel_id']) continue;
      handler(event, null);
    }
  }

  void app(Map<String, dynamic> event) {
    for (final handler in List.of(_app)) {
      handler(event);
    }
  }

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) {
    final entry = (conversationId, handler);
    _channel.add(entry);
    return SocketEventSubscription(() => _channel.remove(entry));
  }

  @override
  SocketEventSubscription addAppEventHandler(SocketAppEventHandler handler) {
    _app.add(handler);
    return SocketEventSubscription(() => _app.remove(handler));
  }

  @override
  Stream<void> get onReconnect => _reconnects.stream;

  @override
  void emit(String event, dynamic data) => emitted.add(event);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The account the socket belongs to, settled: notifications carry its
/// scope.
class SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'account-robin';

  void settle(String? id) => state = id;
}

/// Makes channels, and keeps the names asked for.
class NewChannels extends ApiService {
  NewChannels()
    : super(
        serverConfig: const ServerConfig(
          id: 'garden',
          name: 'Garden',
          url: 'https://garden.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final created = <String>[];

  @override
  Future<Map<String, dynamic>> createChannel({
    required String name,
    String? type,
    String? description,
    bool? isPrivate,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    List<Map<String, dynamic>>? accessGrants,
    List<String>? groupIds,
    List<String>? userIds,
  }) async {
    created.add(name);
    return <String, dynamic>{'id': 'made', 'name': name, 'type': type};
  }
}
