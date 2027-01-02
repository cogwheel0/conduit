import 'package:checks/checks.dart';
import 'package:test/test.dart';

import 'support/streaming_fakes.dart';

/// What the tools of an Open WebUI answer make stands in the order the server
/// stores it in, so that nothing changes places once the chat is read again.
void main() {
  Future<dynamic> told(String type, List<Map<String, dynamic>> events) async {
    final socket = FakeStreamSocket();
    final (:log, stream: _) = attachTaskSocketStream(
      api: fakeApi(FakeChatServer([])),
      socket: socket,
    );
    await pumpEventQueue();
    for (final event in events) {
      socket.emitChatEvent(type, event, messageId: 'msg-1');
      await pumpEventQueue();
    }
    return log.messages.last;
  }

  Map<String, dynamic> picture(String name) => {
    'files': [
      {'type': 'image', 'url': '/files/$name.png'},
    ],
  };

  test('a later tool\'s pictures come before the earlier ones', () async {
    final answer = await told('files', [
      picture('one'),
      picture('two'),
      picture('one'),
    ]);
    check([for (final file in answer.files as List) (file as Map)['url']])
        .deepEquals(['/files/two.png', '/files/one.png']);
  });

  test('a later tool\'s embeds come before the earlier ones, unless they '
      'replace them', () async {
    Map<String, dynamic> embed(String name, {bool? replace}) => {
      'embeds': ['<p>$name</p>'],
      'replace': ?replace,
    };
    List<Object?> sources(dynamic answer) => [
      for (final embed in answer.embeds as List) (embed as Map)['src'],
    ];
    check(sources(await told('embeds', [embed('one'), embed('two')])))
        .deepEquals(['<p>two</p>', '<p>one</p>']);
    check(
      sources(
        await told('embeds', [embed('one'), embed('two', replace: true)]),
      ),
    ).deepEquals(['<p>two</p>']);
  });
}
