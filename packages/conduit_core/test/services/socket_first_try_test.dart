import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:test/test.dart';

void main() {
  for (final (what, end) in <(String, void Function(SocketService, io.Socket))>[
    (
      'it failed',
      (_, socket) => socket.emitReserved(
        'connect_error',
        const SocketException('Connection refused'),
      ),
    ),
    ('there is no network', (it, _) => it.updateNetworkAvailability(false)),
  ]) {
    test('a connection whose first try is on its way is not known to be lost '
        'until $what', () async {
      final lifecycle = FakeAppLifecycle();
      addTearDown(lifecycle.dispose);
      late io.Socket socket;
      final service = SocketService(
        lifecycle: lifecycle,
        serverConfig: const ServerConfig(
          id: 'marsh',
          name: 'Marsh',
          url: 'https://marsh.example',
        ),
        websocketOnly: true,
        socketFactory: (_, _, _) =>
            socket = io.io('http://localhost:19000', <String, dynamic>{
              'autoConnect': false,
              'forceNew': true,
              'reconnection': false,
            }),
      );
      addTearDown(service.dispose);
      final told = <bool>[];
      service.healthStream.listen((health) => told.add(health.tried));
      await service.connect();
      check(service.currentHealth.tried).isFalse();
      end(service, socket);
      await pumpEventQueue();
      check(service.currentHealth.tried).isTrue();
      check(told).contains(true);
    });
  }
}
