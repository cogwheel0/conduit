@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/scripted_openai.dart';

/// The byte routes and tunnels with no HTTP server: what each answers, as
/// the daemon's shelf adapter passes it on. The token and origin gate is
/// the adapter's, and `daemon_server_test` covers it.
void main() {
  late CoreRuntime runtime;
  late ProtocolServices services;
  late MediaService media;
  late ProtocolByteRoutes routes;
  var built = false;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('conduitd_bytes');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'ios',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(window: runtime.window),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    addTearDown(runtime.beginShutdown);
    media = MediaService(ownServer: () async => null);
    addTearDown(media.close);
    built = false;
    routes = ProtocolByteRoutes(
      services: () => built ? services : null,
      media: media,
    );
  });

  void build() {
    services.attach(runtime.container);
    built = true;
  }

  Future<ByteResponse> ask(
    String method,
    String target, {
    Map<String, String> headers = const <String, String>{},
    List<int> body = const <int>[],
  }) {
    final url = Uri.parse(target.substring(1));
    final answer = routes.handle(
      ByteRequest(
        method: method,
        url: url,
        headers: headers,
        read: () => Stream<List<int>>.value(body),
      ),
    );
    expect(answer, isNotNull, reason: '$target is a byte route');
    return answer!;
  }

  void expectProblem(ByteResponse answer, int status, String code) {
    expect(answer.status, status);
    expect(answer.headers['content-type'], 'application/json');
    expect(
      answer.headers,
      containsPair('access-control-allow-origin', isNotEmpty),
    );
    final body = jsonDecode(answer.body! as String) as Map<String, dynamic>;
    expect(body['code'], code);
  }

  test('other paths are not byte routes', () {
    for (final path in <String>['health', 'rpc', 'nowhere']) {
      expect(
        routes.handle(
          ByteRequest(
            method: 'GET',
            url: Uri.parse(path),
            headers: const <String, String>{},
            read: () => const Stream<List<int>>.empty(),
          ),
        ),
        isNull,
      );
    }
    expect(routes.tunnel('/files/s1/f1'), isNull);
  });

  // The phone's tray holds a Direct model's files: its host is never a
  // second holder.
  test('a host that keeps its own files refuses /direct-files', () async {
    build();
    final phone = ProtocolByteRoutes(
      services: () => services,
      media: media,
      holdsDirectFiles: false,
    );
    final answer = await phone.handle(
      ByteRequest(
        method: 'POST',
        url: Uri.parse(ConduitHttpRoutes.directFiles.substring(1)),
        headers: const <String, String>{
          'x-conduit-filename': 'heron-notes.txt',
          'x-conduit-model': 'direct:p:m',
        },
        read: () => Stream<List<int>>.value(utf8.encode('Herons at dawn.')),
      ),
    )!;
    expectProblem(answer, 501, ConduitErrorCodes.unsupported);
  });

  test('before the services are built, the routes that need them say the '
      'core is starting', () async {
    for (final (method, path) in <(String, String)>[
      ('POST', ConduitHttpRoutes.upload),
      ('POST', ConduitHttpRoutes.hermesFiles),
      ('POST', ConduitHttpRoutes.directFiles),
      ('POST', ConduitHttpRoutes.terminalUpload),
      ('GET', ConduitHttpRoutes.file('s1', 'f1')),
      ('POST', ConduitHttpRoutes.transcribe),
      ('GET', ConduitHttpRoutes.recording('rec-1')),
      ('GET', ConduitHttpRoutes.tts('tts-1')),
    ]) {
      expectProblem(
        await ask(method, path),
        503,
        ConduitErrorCodes.daemonUnavailable,
      );
    }
    // Media needs no core.
    expectProblem(
      await ask('GET', '${ConduitHttpRoutes.media}/video?url=x'),
      404,
      ConduitErrorCodes.notFound,
    );
  });

  for (final path in [
    ConduitHttpRoutes.upload,
    '${ConduitHttpRoutes.transcribe}?note=true&engine=server',
  ]) {
    test('$path for another account than the one in use is refused, '
        'unread', () async {
      build();
      var read = false;
      final answer = await routes.handle(
        ByteRequest(
          method: 'POST',
          url: Uri.parse(path.substring(1)),
          headers: const <String, String>{
            'x-conduit-filename': 'tide-notes.txt',
            'x-conduit-account': 'account-b',
          },
          read: () {
            read = true;
            return Stream<List<int>>.value(utf8.encode('Low tide at dusk.'));
          },
        ),
      )!;
      expectProblem(answer, 401, ConduitErrorCodes.sessionExpired);
      expect(read, isFalse);
    });
  }

  test('a file for Hermes is refused, unread, where no gateway takes '
      'files, and past the Hermes limit by its length alone', () async {
    build();
    Future<ByteResponse> hold(Map<String, String> headers) {
      final answer = routes.handle(
        ByteRequest(
          method: 'POST',
          url: Uri.parse(ConduitHttpRoutes.hermesFiles.substring(1)),
          headers: headers,
          read: () => throw StateError('the body was read'),
        ),
      );
      return answer!;
    }

    expectProblem(
      await hold(const {'x-conduit-filename': 'tides.txt'}),
      400,
      ConduitErrorCodes.invalidParams,
    );
    final big = await hold(<String, String>{
      'x-conduit-filename': 'tides.txt',
      'content-length': '${HermesFilesService.largestFile + 1}',
    });
    expectProblem(big, 400, ConduitErrorCodes.invalidParams);
    expect(jsonDecode(big.body! as String)['args'], {
      'reason': 'fileRefused',
      'refusal': 'fileTooLarge',
      'name': 'tides.txt',
      'limit': '16',
    });
  });

  test('a file for Hermes with a malformed name is refused', () async {
    build();
    expectProblem(
      await ask(
        'POST',
        ConduitHttpRoutes.hermesFiles,
        headers: const {'x-conduit-filename': 'tides%'},
      ),
      400,
      ConduitErrorCodes.invalidParams,
    );
  });

  test('a file for Hermes sent with no length is read no further than the '
      'limit', () async {
    build();
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    await services.hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'token',
      ),
    );
    var pulled = 0;
    final chunk = Uint8List(1024 * 1024);
    Stream<List<int>> body() async* {
      for (var i = 0; i < 64; i++) {
        pulled++;
        yield chunk;
      }
    }

    final answer = await routes.handle(
      ByteRequest(
        method: 'POST',
        url: Uri.parse(ConduitHttpRoutes.hermesFiles.substring(1)),
        headers: const {'x-conduit-filename': 'chart.bin'},
        read: body,
      ),
    )!;
    expectProblem(answer, 400, ConduitErrorCodes.invalidParams);
    // Read through the first chunk past the limit, and no further.
    expect(pulled, HermesFilesService.largestFile ~/ chunk.length + 1);
  });

  /// A Direct model on a scripted endpoint, its files held on this computer.
  Future<String> directModel() async {
    final provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    return DirectModelId.encode(saved.connections.single.id, 'scripted-model');
  }

  test('an upload to /direct-files naming a file below nothing in the tray '
      'is refused, unread', () async {
    build();
    final model = await directModel();
    var reads = 0;
    final answer = await routes.handle(
      ByteRequest(
        method: 'POST',
        url: Uri.parse(ConduitHttpRoutes.directFiles.substring(1)),
        headers: <String, String>{
          'x-conduit-filename': 'heron.png',
          'x-conduit-model': model,
          'content-type': 'image/png',
          // A 19 MiB picture already attached, and one that takes it back.
          'x-conduit-tray': 'big.png:19922944:image,neg.png:-19922944:image',
        },
        read: () {
          reads++;
          return Stream<List<int>>.value(Uint8List(2 * 1024 * 1024));
        },
      ),
    )!;
    expectProblem(answer, 400, ConduitErrorCodes.invalidParams);
    expect(reads, 0, reason: 'the body was read');
  });

  test('an upload to /direct-files whose chat is deleted while its body is '
      'read is refused, however many chats are deleted after', () async {
    build();
    final model = await directModel();
    final started = await services.turns.send(
      SendTurn(model: model, text: 'Start a chat to delete'),
    );
    final chatId = started.chatId;
    Stream<List<int>> body() async* {
      yield utf8.encode('Herons at dawn. ');
      // Deleted between the chat's read and the body's end, then many more.
      await services.directFiles.releaseChat(chatId);
      for (var i = 0; i < 1100; i++) {
        await services.directFiles.releaseChat('gone-$i');
      }
      yield utf8.encode('Egrets at dusk.');
    }

    final answer = await routes.handle(
      ByteRequest(
        method: 'POST',
        url: Uri.parse(ConduitHttpRoutes.directFiles.substring(1)),
        headers: <String, String>{
          'x-conduit-filename': 'heron-notes.txt',
          'x-conduit-model': model,
          'x-conduit-chat': chatId,
        },
        read: body,
      ),
    )!;
    expect(answer.status, 409);
    expect(jsonDecode(answer.body! as String)['args'], {
      'reason': 'chatDeleted',
    });
  });

  test('an upload to /direct-files is held for the account in charge as it '
      'arrived: one that changes before the body ends holds nothing', () async {
    build();
    final model = await directModel();
    Stream<List<int>> body() async* {
      yield utf8.encode('Herons at dawn. ');
      // Another session takes charge between the headers and the body's end.
      runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
      runtime.container.read(openWebUiAuthSessionEpochProvider);
      yield utf8.encode('Egrets at dusk.');
    }

    final answer = await routes.handle(
      ByteRequest(
        method: 'POST',
        url: Uri.parse(ConduitHttpRoutes.directFiles.substring(1)),
        headers: <String, String>{
          'x-conduit-filename': 'heron-notes.txt',
          'x-conduit-model': model,
        },
        read: body,
      ),
    )!;
    expectProblem(answer, 401, ConduitErrorCodes.sessionExpired);
  });

  test('a file whose body runs past its stated length is read no further '
      'than that length, and nothing is kept', () async {
    build();
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    await services.hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'token',
      ),
    );
    final model = await directModel();
    for (final (route, headers) in <(String, Map<String, String>)>[
      (ConduitHttpRoutes.hermesFiles, const {}),
      (ConduitHttpRoutes.directFiles, {'x-conduit-model': model}),
    ]) {
      var pulled = 0;
      final chunk = Uint8List(64 * 1024);
      Stream<List<int>> body() async* {
        for (var i = 0; i < 64; i++) {
          pulled++;
          yield chunk;
        }
      }

      final answer = await routes.handle(
        ByteRequest(
          method: 'POST',
          url: Uri.parse(route.substring(1)),
          headers: <String, String>{
            'x-conduit-filename': 'tides.txt',
            'content-length': '1024',
            'transfer-encoding': 'chunked',
            ...headers,
          },
          read: body,
        ),
      )!;
      expectProblem(answer, 400, ConduitErrorCodes.invalidParams);
      expect(pulled, 1, reason: route);
    }
  });

  test('each route takes only its own method', () async {
    build();
    for (final (method, path, allowed) in <(String, String, String)>[
      ('GET', ConduitHttpRoutes.upload, 'POST only'),
      ('GET', ConduitHttpRoutes.hermesFiles, 'POST only'),
      ('GET', ConduitHttpRoutes.terminalUpload, 'POST only'),
      ('GET', ConduitHttpRoutes.transcribe, 'POST only'),
      ('POST', ConduitHttpRoutes.file('s1', 'f1'), 'GET only'),
      ('POST', '${ConduitHttpRoutes.media}/image?url=x', 'GET only'),
      ('POST', ConduitHttpRoutes.recording('rec-1'), 'GET only'),
      ('POST', ConduitHttpRoutes.tts('tts-1'), 'GET only'),
    ]) {
      final answer = await ask(method, path);
      expect(answer.status, 405, reason: path);
      expect(answer.body, allowed, reason: path);
    }
  });

  test(
    'an upload names its file, percent-encoded, and needs an account',
    () async {
      build();
      expectProblem(
        await ask('POST', ConduitHttpRoutes.upload),
        400,
        ConduitErrorCodes.invalidParams,
      );
      expectProblem(
        await ask(
          'POST',
          ConduitHttpRoutes.upload,
          headers: const <String, String>{'x-conduit-filename': '%FF'},
        ),
        400,
        ConduitErrorCodes.invalidParams,
      );
      final answer = await ask(
        'POST',
        ConduitHttpRoutes.upload,
        headers: const <String, String>{'x-conduit-filename': 'tide.txt'},
        body: utf8.encode('high water'),
      );
      expect(answer.status, isNot(200));
      expect(
        answer.headers,
        containsPair('access-control-allow-origin', isNotEmpty),
      );
      expectProblem(
        await ask('POST', ConduitHttpRoutes.terminalUpload),
        400,
        ConduitErrorCodes.invalidParams,
      );
    },
  );

  test(
    'a file, a recording or a speech job that is not there is refused',
    () async {
      build();
      expectProblem(
        await ask('GET', '/files/s1'),
        404,
        ConduitErrorCodes.notFound,
      );
      for (final path in <String>[
        ConduitHttpRoutes.file('s1', 'f1'),
        ConduitHttpRoutes.recording('rec-1'),
        ConduitHttpRoutes.tts('tts-1'),
      ]) {
        final answer = await ask('GET', path);
        expect(answer.status, isNot(200), reason: path);
        expect(answer.headers['content-type'], 'application/json');
      }
    },
  );

  test('media names its kind and its address', () async {
    expectProblem(
      await ask('GET', '${ConduitHttpRoutes.media}/image'),
      404,
      ConduitErrorCodes.notFound,
    );
    // With no account, a site on this computer is no one's own server.
    final url = Uri.encodeQueryComponent('http://127.0.0.1:1/tide.png');
    final refused = await ask(
      'GET',
      '${ConduitHttpRoutes.media}/image?url=$url',
    );
    expectProblem(refused, 403, 'media.refused');
  });

  test('a tunnel to a handle that is not there is refused before it '
      'opens', () async {
    build();
    for (final (path, reason) in <(String, String)>[
      ('/terminal/nope', 'no such terminal'),
      ('/calls/nope', 'no such call'),
    ]) {
      final tunnel = routes.tunnel(path);
      expect(tunnel, isNotNull, reason: path);
      expect(tunnel!.join, isNull);
      expect(tunnel.refusal!.status, 404);
      expect(tunnel.refusal!.body, reason);
    }
  });

  test(
    'a terminal tunnel closes a plain channel when the handle goes',
    () async {
      build();
      final channel = StreamChannelController<dynamic>(sync: true);
      final received = channel.local.stream.toList();
      await services.terminals!.tunnel('gone', channel.foreign);
      expect(await received, isEmpty);
    },
  );
}
