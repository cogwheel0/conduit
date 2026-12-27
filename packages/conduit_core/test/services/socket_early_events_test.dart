import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:test/test.dart';

/// What of an answer arrives before the server answers the send is kept until
/// its stream listens, whatever another chat on the same connection does.
void main() {
  late SocketService service;
  late DateTime now;

  setUp(() {
    now = DateTime(2026);
    service = SocketService(
      serverConfig: const ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'https://owui.example',
      ),
      now: () => now,
    );
    addTearDown(service.dispose);
  });

  void sends(String chat) => service.startBuffering(
    chat,
    sessionId: 'session',
    messageId: 'answer-$chat',
  );
  void answered(String chat) => service.stopBuffering(
    chat,
    sessionId: 'session',
    messageId: 'answer-$chat',
  );
  void ends(String chat) => service.debugHandleChatEvent({
    'chat_id': chat,
    'message_id': 'answer-$chat',
    'data': {
      'type': 'chat:completion',
      'data': {'done': true},
    },
  }, null);

  /// The answers [chat]'s stream hears of as it begins to listen, and whether it
  /// is told that some were missed.
  (List<Object?>, bool) listens(String chat) {
    final heard = <Object?>[];
    var gap = false;
    service.addChatEventHandler(
      conversationId: chat,
      sessionId: 'session',
      messageId: 'answer-$chat',
      requireFocus: false,
      onReplayGap: (_) => gap = true,
      handler: (event, _) => heard.add(event['message_id']),
    );
    return (heard, gap);
  }

  for (final (what, other) in <(String, void Function())>[
    ('is sent', () => sends('gulls')),
    ('was sent before, and its server answers now', () => answered('gulls')),
    (
      'is sent, and its stream listens',
      () {
        sends('gulls');
        ends('gulls');
        check(listens('gulls').$1).deepEquals(['answer-gulls']);
      },
    ),
    ('listens without having sent', () => check(listens('gulls').$1).isEmpty()),
  ]) {
    test('while another chat $what', () {
      if (what.startsWith('was sent')) sends('gulls');
      sends('herons');
      ends('herons');
      other();
      final (heard, gap) = listens('herons');
      check(heard).deepEquals(['answer-herons']);
      check(gap).isFalse();
    });
  }

  for (final both in [false, true]) {
    test('what was kept too long is told to its own stream'
        '${both ? ', for two chats' : ' alone'}', () {
      sends('herons');
      ends('herons');
      if (both) sends('gulls');
      now = now.add(SocketService.bufferedEventExpiry);
      if (!both) sends('gulls');
      check(listens('gulls').$2).equals(both);
      check(listens('herons').$2).isTrue();
    });
  }
}
