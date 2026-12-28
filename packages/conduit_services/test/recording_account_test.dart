@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';

/// What was recorded for one LibreChat account, as another one, whose server
/// offers a model of the same name, comes into use.
void main() {
  late CoreRuntime runtime;
  late ProtocolServices services;
  late ProtocolByteRoutes routes;
  late Map<String, FakeLibreChatChat> servers;
  late Map<String, String> accounts;

  /// Runs as a server is asked how it speaks, or to write something down.
  late Future<void> Function(String user, String what) onAsked;

  /// Whose servers were given a recording.
  List<String> heard() => [
    for (final MapEntry(:key, :value) in servers.entries)
      for (final request in value.fake.requests)
        if (request.path == '/api/files/speech/stt') key,
  ];

  Future<void> switchTo(String user) async {
    final now = (await services.accounts.list()).activeLibreChatAccountId;
    await services.accounts.switchTo(
      AccountRef(accountId: accounts[user]!, force: true, askedOver: now),
    );
  }

  Future<void> modelsRead() =>
      readSettled(runtime.container, libreChatModelCatalogProvider.future);

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('recording_account');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final media = MediaService(ownServer: () async => null);
    addTearDown(media.close);
    services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(window: runtime.window),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    addTearDown(runtime.beginShutdown);
    services.attach(runtime.container);
    routes = ProtocolByteRoutes(services: () => services, media: media);

    onAsked = (_, _) async {};
    servers = {};
    accounts = {};
    for (final user in ['ada', 'bo']) {
      final server = servers[user] = await FakeLibreChatChat.start();
      addTearDown(server.close);
      server.fake
        ..addUser(email: '$user@example.com', password: 'pw-$user')
        ..on('GET', '/api/files/speech/config/get', (_, _) async {
          await onAsked(user, 'config');
          return FakeLibreChatResponse.json({
            'sttExternal': true,
            'ttsExternal': true,
          });
        })
        ..on('POST', '/api/files/speech/stt', (_, _) async {
          await onAsked(user, 'stt');
          return FakeLibreChatResponse.json({'text': 'High tide at noon.'});
        });
      final signedIn = await services.libreChat.signIn(
        LibreChatSignIn(
          url: server.url,
          email: '$user@example.com',
          password: 'pw-$user',
        ),
      );
      check(signedIn.outcome).equals(LibreChatSignInOutcome.signedIn);
      accounts[user] =
          (await services.accounts.list()).activeLibreChatAccountId!;
    }
    await switchTo('ada');
    await modelsRead();
  });

  Future<ByteResponse> transcribe({
    String? account,
    Future<void> Function()? arriving,
  }) => routes.handle(
    ByteRequest(
      method: 'POST',
      url: Uri.parse(ConduitHttpRoutes.transcribe.substring(1)).replace(
        queryParameters: {'engine': 'server', 'model': FakeLibreChatChat.model},
      ),
      headers: {
        'content-type': 'audio/wav',
        if (account != null) 'x-conduit-account': Uri.encodeComponent(account),
      },
      read: () async* {
        await arriving?.call();
        yield Uint8List(3200);
      },
    ),
  )!;

  Object? code(ByteResponse answer) =>
      (jsonDecode(answer.body! as String) as Map)['code'];

  test('goes to its own server alone while nothing changes', () async {
    final answer = await transcribe(account: accounts['ada']);
    check(because: '${answer.body}', answer.status).equals(200);
    check(heard()).deepEquals(['ada']);
  });

  test('goes nowhere when the other comes into use as it arrives', () async {
    final answer = await transcribe(
      arriving: () async {
        await switchTo('bo');
        await modelsRead();
      },
    );
    check(code(answer)).equals(ConduitErrorCodes.sessionExpired);
    check(heard()).isEmpty();
  });

  test('goes nowhere when its window has not heard of the other yet', () async {
    await switchTo('bo');
    await modelsRead();
    final answer = await transcribe(account: accounts['ada']);
    check(code(answer)).equals(ConduitErrorCodes.sessionExpired);
    check(heard()).isEmpty();
  });

  test('what its own server heard is not given to the other', () async {
    onAsked = (user, what) async {
      if (what == 'stt') await switchTo('bo');
    };
    final answer = await transcribe();
    check(code(answer)).equals(ConduitErrorCodes.sessionExpired);
    check('${answer.body}').not((body) => body.contains('High tide'));
    check(heard()).deepEquals(['ada']);
  });

  test('saved, it stays with its account, and goes there once asked '
      'again', () async {
    const draft = RecordingTarget();
    final begun = await services.recordings.begin(draft, sessionId: 'window');
    final id = begun.id!;
    await services.recordings.append(
      RecordingChunk(id: id, pcm: base64Encode(Uint8List(3200))),
    );
    await services.recordings.close(RecordingRef(id: id));
    final asked = RecordingTranscribe(
      id: id,
      engine: 'server',
      modelId: FakeLibreChatChat.model,
    );
    var switched = false;
    onAsked = (user, what) async {
      if (switched || what != 'config') return;
      switched = true;
      await switchTo('bo');
    };
    await switchTo('bo');
    await switchTo('ada');
    await modelsRead();
    await check(services.recordings.transcribe(asked)).throws<RpcError>();
    check(heard()).isEmpty();
    check((await services.recordings.list(draft)).recordings).isEmpty();

    await switchTo('ada');
    await modelsRead();
    check((await services.recordings.list(draft)).recordings.single.id)
        .equals(id);
    check((await services.recordings.transcribe(asked)).text)
        .equals('High tide at noon.');
    check(heard()).deepEquals(['ada']);
  });
}
