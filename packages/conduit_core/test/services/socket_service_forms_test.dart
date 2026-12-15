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
      );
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

  test('a request buffered for a send before its stream attaches does not '
      'outlive the connection it came over', () async {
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
    final acked = <Object?>[];
    void arrives(String type, Map<String, dynamic> data, {bool asks = true}) =>
        service.debugHandleChatEvent(<String, dynamic>{
          'chat_id': 'chat-1',
          'message_id': 'answer-1',
          'data': <String, dynamic>{'type': type, 'data': data},
        }, asks ? acked.add : null);

    // The send buffers what comes before its stream attaches: a form, two
    // questions and a confirmation the server asks this connection, large
    // enough together to nearly fill the buffer (2 MiB a send), and the
    // answer's text.
    // About 480 KB each, as the buffer counts two bytes a character.
    final long = 'b' * 240000;
    service.startBuffering('chat-1', messageId: 'answer-1');
    arrives('request:elicitation', <String, dynamic>{
      'mode': 'form',
      'message': long,
      'interaction_id': 'i-1',
    });
    arrives('request:user_input', <String, dynamic>{
      'interaction_id': 'i-2',
      'note': long,
    });
    arrives('request:user_input', <String, dynamic>{
      'interaction_id': 'i-3',
      'note': long,
    });
    arrives('confirmation', <String, dynamic>{'title': 'Go?', 'message': long});
    arrives('chat:completion', <String, dynamic>{
      'content': 'Checking the berths.',
    }, asks: false);

    sockets.single
      ..connected = false
      ..emitReserved('disconnect', 'transport close');
    // More of the answer's text: it fits only once the dropped requests'
    // room is given back.
    arrives('chat:completion', <String, dynamic>{'content': long}, asks: false);

    final replayed = <String>[];
    service.addChatEventHandler(
      conversationId: 'chat-1',
      messageId: 'answer-1',
      requireFocus: false,
      handler: (event, _) =>
          replayed.add((event['data'] as Map)['type'] as String),
    );

    check(replayed).deepEquals(['chat:completion', 'chat:completion']);
    check(acked).isEmpty();
  });

  test('a shared copy of the signed-in person\'s own answer event reaches a '
      'stream once; another person\'s, and a shared chat:messages, still '
      'pass', () async {
    final sockets = <io.Socket>[];
    final service = SocketService(
      serverConfig: const ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'https://owui.example',
      ),
      authToken: 'token-ada',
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
    // Left unconnected, the fake socket keeps what is sent in its buffer and
    // still registers each acknowledgement.
    final socket = sockets.single
      ..id = 'session-1'
      ..emitReserved('connect');
    // Open WebUI answers `user-join` with who signed in.
    socket.onack(<String, dynamic>{
      'id': socket.acks.keys.first,
      'data': <Object>[
        <String, dynamic>{'id': 'user-ada', 'name': 'Ada'},
      ],
    });

    final seen = <String>[];
    service.addChatEventHandler(
      conversationId: 'chat-1',
      requireFocus: false,
      handler: (event, _) => seen.add(
        '${(event['data'] as Map)['type']}'
        '${event['shared'] == true ? ' shared by ${event['user_id']}' : ''}',
      ),
    );
    void arrives(String type, {String? sharedBy}) =>
        service.debugHandleChatEvent(<String, dynamic>{
          'chat_id': 'chat-1',
          'message_id': 'answer-1',
          'user_id': ?sharedBy,
          if (sharedBy != null) 'shared': true,
          'data': <String, dynamic>{
            'type': type,
            'data': <String, dynamic>{'content': 'Checking the berths.'},
          },
        });
    arrives('chat:completion');
    arrives('chat:completion', sharedBy: 'user-ada');
    arrives('chat:completion', sharedBy: 'user-bo');
    arrives('chat:messages', sharedBy: 'user-ada');

    check(seen).deepEquals([
      'chat:completion',
      'chat:completion shared by user-bo',
      'chat:messages shared by user-ada',
    ]);
  });
}
