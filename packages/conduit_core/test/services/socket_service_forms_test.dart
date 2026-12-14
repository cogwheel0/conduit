import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:test/test.dart';

void main() {
  // An MCP form held after its chat was left waits on the server's call to
  // this connection: once the connection goes, so has the call.
  for (final (label, end)
      in <(String, void Function(SocketService, io.Socket))>[
        (
          'it drops',
          (_, socket) => socket
            ..connected = false
            ..emitReserved('disconnect', 'transport close'),
        ),
        ('its service is replaced', (service, _) => service.dispose()),
      ]) {
    test('a request waiting on the connection ends when $label', () async {
      final sockets = <io.Socket>[];
      final service = SocketService(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Harbour',
          url: 'https://owui.example',
        ),
        socketFactory: (base, builder, serverConfig) {
          final socket = io.io('http://localhost:19000', <String, dynamic>{
            'autoConnect': false,
            'forceNew': true,
            'reconnection': false,
          });
          sockets.add(socket);
          return socket;
        },
      )..answersElicitation = true;
      addTearDown(service.dispose);
      await service.connect();
      final ended = <String>[];
      service.onInteractionDone('i-1', () => ended.add('i-1'));
      final stop = service.onInteractionDone('i-2', () => ended.add('i-2'));
      stop();

      end(service, sockets.single);

      check(ended).deepEquals(['i-1']);
    });
  }
}
