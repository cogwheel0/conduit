import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell.dart';
import 'package:fake_async/fake_async.dart';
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

  const live = [TerminalLiveShell(id: 'live'), TerminalLiveShell(id: 'older')];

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
    when(() => service.liveShells(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => live);
    when(() => service.createSession(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => info('new-${++made}'));
    when(() => service.buildWebSocketUri(server, any())).thenAnswer(
      (call) => Uri.parse('ws://box/${call.positionalArguments[1]}'),
    );
  });

  Future<TerminalShell> open({
    bool mayJoin = true,
    String? chosen,
    String? last,
  }) => TerminalShell.open(
    service: service,
    server: server,
    sessionScopeId: 'scope',
    mayJoin: mayJoin,
    chosen: chosen,
    last: last,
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

  const full = 64 * 1024;
  // What is announced, with how long it is quiet before it.
  for (final (what, pieces, old) in [
    (
      'all of it in one long piece, as Open Terminal 0.16.2 sends it',
      [(0, 3 * full + 5, 0), (3 * full + 5, 3 * full + 6, 0)],
      [true, false],
    ),
    (
      'full pieces only, and then nothing for a while',
      [(0, full, 0), (full, 2 * full, 9), (2 * full, 2 * full + 1, 11)],
      [true, true, false],
    ),
    (
      'full pieces only, as much as a server keeps',
      [
        for (var i = 3; i < 19; i++) (i * full, (i + 1) * full, 0),
        (19 * full, 20 * full, 0),
      ],
      [for (var i = 0; i < 16; i++) true, false],
    ),
    (
      'nothing, for a shell that had said nothing',
      [(0, 1, 11), (1, 2, 0)],
      [false, false],
    ),
  ]) {
    test('the replay ends with $what', () {
      fakeAsync((time) {
        late TerminalShell shell;
        unawaited(open().then((opened) => shell = opened));
        time.flushMicrotasks();
        final heard = <(Object, bool)>[];
        shell.output.listen((o) => heard.add((o.data, o.replay)));
        for (final (start, end, quiet) in pieces) {
          time.elapse(Duration(seconds: quiet));
          channels['live']!.incoming
            ..add(piece(start, end))
            ..add(bytes('$start'));
          time.flushMicrotasks();
        }
        check(utf8.decode(heard.first.$1 as List<int>))
            .equals(TerminalShell.resetScreen);
        check([for (final (_, replay) in heard.skip(1)) replay])
            .deepEquals(old);
        unawaited(shell.close());
        time.flushMicrotasks();
        check(time.pendingTimers).isEmpty();
      });
    });
  }

  test('an announced piece of the replay may take its time', () {
    fakeAsync((time) {
      late TerminalShell shell;
      unawaited(open().then((opened) => shell = opened));
      time.flushMicrotasks();
      final heard = <bool>[];
      shell.output.listen((o) => heard.add(o.replay));
      channels['live']!.incoming.add(piece(0, 1024 * 1024));
      time.elapse(const Duration(seconds: 30));
      channels['live']!.incoming.add(bytes('old'));
      time.flushMicrotasks();
      check(heard).deepEquals([true, true]);
      unawaited(shell.close());
    });
  });

  test('the shell somebody chose is shown, or none', () async {
    Future<String?> scopeOf(Invocation call) async =>
        call.positionalArguments[1] == 'older' ? 'scope' : null;
    when(() => service.scopeOfShell(server, any(), sessionScopeId: 'scope'))
        .thenAnswer(scopeOf);
    await open(chosen: 'older');
    check(opened).deepEquals(['older']);
    opened.clear();

    // Gone, on a server that keeps no list, or one that can't be asked.
    await check(open(chosen: 'ended')).throws<TerminalShellGone>();
    await check(open(chosen: 'older', mayJoin: false))
        .throws<TerminalShellGone>();
    unreachable.add('older');
    await check(open(chosen: 'older')).throws<Object>();
    unreachable.clear();
    when(() => service.scopeOfShell(server, any(), sessionScopeId: 'scope'))
        .thenThrow(StateError('no answer'));
    await check(open(chosen: 'older')).throws<StateError>();
    check(opened).deepEquals(['older']);
    opened.clear();

    // It refuses without a word: another window has it.
    when(() => service.scopeOfShell(server, any(), sessionScopeId: 'scope'))
        .thenAnswer(scopeOf);
    final shell = await open(chosen: 'older');
    final heard = <Object>[];
    final ended = Completer<void>();
    shell.output.listen(
      heard.add,
      onError: heard.add,
      onDone: ended.complete,
    );
    await channels['older']!.incoming.close();
    await ended.future;
    check(heard).single.isA<TerminalShellGone>();
    check(opened).deepEquals(['older']);
    verifyNever(() => service.createSession(server, sessionScopeId: 'scope'));
  });

  test('a server that keeps no list of its own shells is not asked', () async {
    final shell = await open(mayJoin: false);
    final heard = <bool>[];
    shell.output.listen((o) => heard.add(o.replay));

    verifyNever(() => service.liveShells(server, sessionScopeId: 'scope'));
    check(opened).deepEquals(['new-1']);
    check(channels['new-1']!.sent.single as String)
        .not((it) => it.contains('resume'));
    channels['new-1']!.incoming.add(bytes('hello'));
    await pumpEventQueue();
    check(heard).deepEquals([false]);
  });

  test('joins the shell asked for while the server lists it', () async {
    await open(last: 'older');
    await open(last: "somebody else's");
    check(opened).deepEquals(['older', 'live']);
  });

  test('a server that keeps its shells says so with their first words', () async {
    when(() => service.liveShells(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => const []);
    for (final keeps in [true, false]) {
      final shell = await open();
      final heard = <Object>[];
      shell.output.listen((o) => heard.add(o.data));
      final channel = channels[opened.last]!;
      if (keeps) channel.incoming.add(piece(0, 5));
      channel.incoming.add(bytes('hello'));
      await pumpEventQueue();
      check(shell.goesOn).equals(keeps);
      check(heard).deepEquals([bytes('hello')]);
    }
  });

  test('without a live shell it makes one', () async {
    when(() => service.liveShells(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => const []);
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

  test(
    'a joined shell that does not say what is old gives way to a new one',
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
    },
  );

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
    when(() => service.liveShells(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async {
          current = false;
          return live;
        });
    await check(open()).throws<StateError>();
    check(opened).isEmpty();
    verifyNever(() => service.createSession(server, sessionScopeId: 'scope'));

    // Nor when a joined shell refuses after it.
    current = true;
    when(() => service.liveShells(server, sessionScopeId: 'scope'))
        .thenAnswer((_) async => live);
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
