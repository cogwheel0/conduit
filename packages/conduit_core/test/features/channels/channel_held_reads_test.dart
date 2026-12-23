// A channel read while the socket is down. Open WebUI stamps `last_read_at`
// with the time the event arrives (socket/main.py, channel_events), so a read
// told late must not cover messages that came after it was made.
import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/models/socket_health.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _socket = NotifierProvider<_Held<SocketService?>, SocketService?>(
  () => _Held(null),
);
final _session = NotifierProvider<_Held<Object>, Object>(() => _Held('ash'));

void main() {
  late _Api api;
  late _Socket socket;
  late ProviderContainer container;

  Future<void> settle() => pumpEventQueue(times: 50);

  setUp(() async {
    api = _Api();
    socket = _Socket();
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWith((ref) => ref.watch(_socket)),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
        apiServiceProvider.overrideWithValue(api),
      ],
    );
    addTearDown(container.dispose);
    container.read(_socket.notifier).set(socket);
    container.listen(channelSocketHandlerProvider, (_, _) {});
    await container.read(channelsListProvider.future);
    await container.read(channelMessagesProvider('c1').future);
  });

  /// Reads the channel as its page does.
  void read() {
    container.read(channelSocketHandlerProvider.notifier).emitLastReadAt('c1');
    container.read(channelsListProvider.notifier).markRead('c1');
  }

  int unread() =>
      container.read(channelsListProvider).value!.single.unreadCount;

  test('a read made while connected is told at once', () async {
    socket.comeBack();
    read();
    check(socket.reads).deepEquals(['c1']);
    await settle();
    check(socket.reads).deepEquals(['c1']);
  });

  test('a read made while the connection is down is told once it is back, '
      'and the channel stays read here', () async {
    read();
    await settle();
    check(socket.reads).isEmpty();

    socket.comeBack();
    // Both hosts read the list again on a reconnect, before the server
    // knows of the read.
    unawaited(container.read(channelsListProvider.notifier).refresh());
    await settle();
    check(socket.reads).deepEquals(['c1']);
    check(unread()).equals(0);

    // Told once.
    socket.comeBack();
    await settle();
    check(socket.reads).deepEquals(['c1']);
  });

  test(
    'it is told over the socket that replaces the one it was made on',
    () async {
      read();
      final next = _Socket()..isConnected = true;
      container.read(_socket.notifier).set(next);
      await settle();
      check(socket.reads).isEmpty();
      check(next.reads).deepEquals(['c1']);
    },
  );

  test('it is not told when someone posted after it was made', () async {
    read();
    await settle();
    api.newest = 2000;
    socket.comeBack();
    await settle();
    check(socket.reads).isEmpty();
  });

  test(
    'a look that finds no server is made again; one it refuses is not',
    () async {
      read();
      api.failure = DioException.connectionError(
        requestOptions: RequestOptions(),
        reason: 'unreachable',
      );
      socket.comeBack();
      await settle();
      check(socket.reads).isEmpty();
      api.failure = null;
      socket.comeBack();
      await settle();
      check(socket.reads).deepEquals(['c1']);

      socket.isConnected = false;
      read();
      final request = RequestOptions();
      api.failure = DioException.badResponse(
        statusCode: 403,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 403),
      );
      socket.comeBack();
      await settle();
      api.failure = null;
      socket.comeBack();
      await settle();
      check(socket.reads).deepEquals(['c1']);
    },
  );

  test('it is never told for another session', () async {
    read();
    container.read(_session.notifier).set('birch');
    await settle();
    socket.comeBack();
    await settle();
    check(socket.reads).isEmpty();
  });
}

class _Held<T> extends Notifier<T> {
  _Held(this.initial);

  final T initial;

  @override
  T build() => initial;

  void set(T value) => state = value;
}

/// A channel with one message by someone else, which the server counts as
/// unread throughout.
class _Api implements ApiService {
  int newest = 1000;
  Object? failure;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async => (
    [
      <String, dynamic>{'id': 'c1', 'name': 'harbour', 'unread_count': 1},
    ],
    true,
  );

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async {
    if (failure case final failure?) throw failure;
    return [
      {'id': 'm$newest', 'user_id': 'u2', 'created_at': newest},
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Socket implements SocketService {
  final _health = StreamController<SocketHealth>.broadcast();
  final reads = <String>[];

  @override
  bool isConnected = false;

  @override
  Stream<SocketHealth> get healthStream => _health.stream;

  void comeBack() {
    isConnected = true;
    _health.add(
      const SocketHealth(
        latencyMs: -1,
        isConnected: true,
        transport: 'websocket',
        reconnectCount: 0,
      ),
    );
  }

  @override
  void emit(String event, dynamic data) {
    // socket_io_client keeps what is sent while it is down in a buffer that
    // goes with the socket.
    if (!isConnected || event != 'events:channel') return;
    reads.add('${(data as Map)['channel_id']}');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
