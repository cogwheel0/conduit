import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  final server = TerminalServerInfo(
    kind: TerminalServerKind.direct,
    selectionId: 'http://127.0.0.1:8000',
    baseUrl: Uri.parse('http://127.0.0.1:8000'),
    apiKey: 'key-1',
  );
  TerminalSessionInfo info(String id) => TerminalSessionInfo(
    serverSelectionId: server.selectionId,
    sessionId: id,
    sessionScopeId: 'scope',
  );

  late _MockTerminalService service;
  late Map<String, _FakeChannel> channels;
  late Set<String> unreachable;
  late List<String> opened;
  late bool current;

  setUp(() {
    service = _MockTerminalService();
    channels = {};
    unreachable = {};
    opened = [];
    current = true;
    var made = 0;
    when(() => service.newestLiveShell(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => info('live'));
    when(() => service.createSession(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => info('new-${++made}'));
    when(() => service.buildWebSocketUri(server, any())).thenAnswer(
      (call) => Uri.parse('ws://box/${call.positionalArguments[1]}'),
    );
  });

  Future<TerminalShell> open({bool mayJoin = true}) => TerminalShell.open(
    service: service,
    server: server,
    sessionScopeId: 'scope',
    mayJoin: mayJoin,
    openChannel: (uri) {
      final id = uri.pathSegments.last;
      opened.add(id);
      return channels[id] = _FakeChannel(reachable: !unreachable.contains(id));
    },
    token: () => 'key-1',
    requireCurrent: () {
      if (!current) throw StateError('another account');
    },
  );

  String piece(int start, int end) => jsonEncode(<String, Object>{
    'type': 'output',
    'start': start,
    'end': end,
    'truncated': false,
  });
  List<int> bytes(String text) => utf8.encode(text);

  test('joins the live shell: what it said before is a replay, up to the '
      'last piece, and what it says then is not', () async {
    final shell = await open();
    final heard = <(String, bool)>[];
    shell.output.listen(
      (o) => heard.add((
        switch (o.data) {
          final String text => text,
          final List<int> data => utf8.decode(data),
          _ => '?',
        },
        o.replay,
      )),
    );
    check(opened).deepEquals(['live']);
    check(shell.session.sessionId).equals('live');
    check(channels['live']!.sent).deepEquals([
      jsonEncode({
        'type': 'auth',
        'token': 'key-1',
        'chat_id': 'scope',
        'resume': true,
      }),
    ]);

    channels['live']!.incoming
      ..add(piece(0, 64 * 1024))
      ..add(bytes('first'))
      ..add(piece(64 * 1024, 64 * 1024 + 6))
      ..add(bytes('second'))
      ..add(piece(64 * 1024 + 6, 64 * 1024 + 9))
      ..add(bytes('now'));
    await pumpEventQueue();

    check(heard).deepEquals([
      (TerminalShell.resetScreen, true),
      ('first', true),
      ('second', true),
      ('now', false),
    ]);
    verifyNever(() => service.createSession(server, sessionScopeId: 'scope'));
  });

  test('a server that keeps no list of its own shells is not asked', () async {
    final shell = await open(mayJoin: false);
    final heard = <bool>[];
    shell.output.listen((o) => heard.add(o.replay));

    verifyNever(() => service.newestLiveShell(server, sessionScopeId: 'scope'));
    check(opened).deepEquals(['new-1']);
    check(channels['new-1']!.sent.single as String)
        .not((it) => it.contains('resume'));
    channels['new-1']!.incoming.add(bytes('hello'));
    await pumpEventQueue();
    check(heard).deepEquals([false]);
  });

  test('without a live shell it makes one', () async {
    when(() => service.newestLiveShell(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => null);
    await open();
    check(opened).deepEquals(['new-1']);
  });

  test(
    'a shell that cannot be reached any more gives way to a new one',
    () async {
      unreachable.add('live');
      final shell = await open();
      check(opened).deepEquals(['live', 'new-1']);
      check(shell.session.sessionId).equals('new-1');
    },
  );

  test('a shell that refuses without a word gives way to a new one, once, '
      'at the size the page has', () async {
    final shell = await open();
    var ended = false;
    shell.output.listen((_) {}, onDone: () => ended = true);
    final size = jsonEncode({'type': 'resize', 'cols': 90, 'rows': 30});
    shell
      ..send(size)
      ..send(bytes('typed into the other'));

    await channels['live']!.incoming.close();
    await pumpEventQueue();
    check(ended).isFalse();
    check(opened).deepEquals(['live', 'new-1']);
    check(channels['new-1']!.sent.skip(1)).deepEquals([size]);

    await channels['new-1']!.incoming.close();
    await pumpEventQueue();
    check(ended).isTrue();
    check(opened).deepEquals(['live', 'new-1']);
  });

  test('a joined shell that does not say what is old gives way to a new one',
      () async {
    final shell = await open();
    final heard = <(Object, bool)>[];
    shell.output.listen((o) => heard.add((o.data, o.replay)));

    channels['live']!.incoming
      ..add('{"type":"pong"}')
      ..add(bytes('old \x1b[6n'))
      ..add(bytes('more'));
    await pumpEventQueue();
    check(heard).isEmpty();
    check(opened).deepEquals(['live', 'new-1']);
    check(shell.session.sessionId).equals('new-1');

    final now = bytes('now');
    channels['new-1']!.incoming.add(now);
    await pumpEventQueue();
    check(heard).deepEquals([(now, false)]);
  });

  test('a joined shell that ends later is not replaced', () async {
    final shell = await open();
    var ended = false;
    shell.output.listen((_) {}, onDone: () => ended = true);
    channels['live']!.incoming
      ..add(piece(0, 1))
      ..add(bytes('x'));
    await channels['live']!.incoming.close();
    await pumpEventQueue();
    check(ended).isTrue();
    check(opened).deepEquals(['live']);
  });

  test('nothing more is asked once the account session is over', () async {
    when(() => service.newestLiveShell(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async {
          current = false;
          return info('live');
        });
    await check(open()).throws<StateError>();
    check(opened).isEmpty();
    verifyNever(() => service.createSession(server, sessionScopeId: 'scope'));

    // Nor when a joined shell refuses after it.
    current = true;
    when(() => service.newestLiveShell(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => info('live'));
    final shell = await open();
    var ended = false;
    shell.output.listen((_) {}, onDone: () => ended = true);
    current = false;
    await channels['live']!.incoming.close();
    await pumpEventQueue();
    check(ended).isTrue();
    check(opened).deepEquals(['live']);
    verifyNever(() => service.createSession(server, sessionScopeId: 'scope'));
  });
}

final class _MockTerminalService extends Mock implements TerminalService {}

final class _FakeChannel implements WebSocketChannel {
  _FakeChannel({required this.reachable});

  final bool reachable;
  final StreamController<dynamic> incoming = StreamController<dynamic>();
  final List<Object?> sent = <Object?>[];
  late final _FakeSink _sink = _FakeSink(sent);

  @override
  Stream<dynamic> get stream => incoming.stream;

  @override
  WebSocketSink get sink => _sink;

  @override
  Future<void> get ready => reachable
      ? Future<void>.value()
      : Future<void>.error(WebSocketChannelException('refused'));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FakeSink implements WebSocketSink {
  _FakeSink(this.sent);

  final List<Object?> sent;

  @override
  void add(Object? data) => sent.add(data);

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
