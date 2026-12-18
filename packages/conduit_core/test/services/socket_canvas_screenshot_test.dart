// Open WebUI 0.14.1's canvas tool asks the chat's own connection for a
// picture of a canvas (`canvas:screenshot`) and waits with no limit; any
// answer but a picture has it draw the canvas itself.
import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:test/test.dart';

void main() {
  test('a canvas screenshot asked of this connection is answered with no '
      'picture, without a chat listener', () async {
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
    );
    addTearDown(service.dispose);
    await service.connect();
    sockets.single.id = 'local-session';
    final replies = <Object?>[];

    service.debugHandleChatEvent(<String, dynamic>{
      'chat_id': 'chat-1',
      'message_id': 'answer-1',
      'data': <String, dynamic>{
        'type': 'canvas:screenshot',
        'data': <String, dynamic>{
          'id': 'canvas-1',
          'ids': null,
          'session_id': 'local-session',
        },
      },
    }, replies.add);

    check(replies).deepEquals([<String, dynamic>{}]);
  });
}
