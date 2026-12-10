@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/scripted_openai.dart';

/// `/librechat-files`: a LibreChat model's file goes to the LibreChat
/// server of the account in use, and only there, and its turn names it.
void main() {
  late CoreRuntime runtime;
  late ProtocolServices services;
  late ProtocolByteRoutes routes;
  late FakeLibreChatChat libreChat;

  /// The uploads the LibreChat server took, by path.
  List<FakeLibreChatRequest> uploads() => [
    for (final request in libreChat.fake.requests)
      if (request.method == 'POST' && request.path.startsWith('/api/files'))
        request,
  ];

  /// The server's limit on one file, in megabytes, as its config says.
  num serverLimitMb = 512;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('librechat_files');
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

    serverLimitMb = 512;
    libreChat = await FakeLibreChatChat.start();
    addTearDown(libreChat.close);
    FakeLibreChatResponse record(FakeLibreChatRequest request, String kind) {
      final form = '${request.data}';
      final id = RegExp(r'name="file_id"\r\n\r\n([^\r]+)').firstMatch(form);
      return FakeLibreChatResponse.json({
        'file_id': id?.group(1) ?? 'server-file',
        'filepath': '/uploads/$kind/${id?.group(1)}',
        'filename': 'synthetic',
        'type': kind == 'images' ? 'image/png' : 'text/plain',
      });
    }

    libreChat.fake
      ..addUser(email: 'avery@example.com', password: 'pw-avery')
      ..on(
        'GET',
        '/api/files/config',
        (request, match) =>
            FakeLibreChatResponse.json({'serverFileSizeLimit': serverLimitMb}),
      )
      ..on('POST', '/api/files', (request, match) => record(request, 'files'))
      ..on(
        'POST',
        '/api/files/images',
        (request, match) => record(request, 'images'),
      );
    final signedIn = await services.libreChat.signIn(
      LibreChatSignIn(
        url: libreChat.url,
        email: 'avery@example.com',
        password: 'pw-avery',
      ),
    );
    expect(signedIn.outcome, LibreChatSignInOutcome.signedIn);
    await readSettled(runtime.container, libreChatModelCatalogProvider.future);
  });

  Future<ByteResponse> send(
    String name,
    List<int> bytes, {
    String model = FakeLibreChatChat.model,
    String? contentType,
    void Function()? onRead,
  }) => routes.handle(
    ByteRequest(
      method: 'POST',
      url: Uri.parse(ConduitHttpRoutes.libreChatFiles.substring(1)),
      headers: <String, String>{
        'x-conduit-filename': Uri.encodeComponent(name),
        'x-conduit-model': Uri.encodeComponent(model),
        'content-length': '${bytes.length}',
        'content-type': ?contentType,
      },
      read: () {
        onRead?.call();
        return Stream<List<int>>.value(bytes);
      },
    ),
  )!;

  Map<String, dynamic> json(ByteResponse answer) =>
      jsonDecode(answer.body! as String) as Map<String, dynamic>;

  test('a LibreChat model\'s file goes to that account\'s server, and the '
      'turn that names it carries its record', () async {
    const marker = 'ZQX-S4-LC-SERVICE';
    final answer = await send(
      'tide-notes.txt',
      utf8.encode('High tide at noon. $marker'),
      contentType: 'text/plain',
    );
    expect(answer.status, 200, reason: '${answer.body}');
    final id = json(answer)['id'] as String;
    final sent = uploads().single;
    expect(sent.path, '/api/files');
    expect('${sent.data}', contains(marker));

    // The turn runs in its chat's own scope and finds the record there.
    final sending = services.turns.send(
      SendTurn(
        model: FakeLibreChatChat.model,
        text: 'What do the tide notes say?',
        fileIds: <String>[id],
      ),
    );
    await Future.any([libreChat.streamOpened, sending]);
    final asked = libreChat.fake.requests.lastWhere(
      (r) => r.method == 'POST' && r.path.startsWith('/api/agents/chat/'),
    );
    final files = (asked.data as Map)['files'] as List;
    expect(files.single['file_id'], id);
    libreChat
      ..created('question-tide', 'What do the tide notes say?')
      ..text('answer-tide', 'Noon');
    await sending;
  });

  test('a picture goes as an image, with its size', () async {
    final png = img.encodePng(img.Image(width: 3, height: 2));
    final answer = await send('heron.png', png, contentType: 'image/png');
    expect(answer.status, 200, reason: '${answer.body}');
    final sent = uploads().single;
    expect(sent.path, '/api/files/images');
    expect('${sent.data}', contains('name="width"\r\n\r\n3'));
    expect('${sent.data}', contains('name="height"\r\n\r\n2'));
  });

  test('a file whose LibreChat account is signed out while it goes up is '
      'refused, and no turn can name it', () async {
    final answering = Completer<void>();
    final release = Completer<void>();
    libreChat.fake.beforeAnswer = (request) async {
      if (request.method != 'POST' || request.path != '/api/files') return;
      answering.complete();
      await release.future;
    };
    final sending = send('tide-notes.txt', utf8.encode('Low tide at dusk.'));
    await answering.future;
    await services.accounts.signOut(const AccountSignOut(force: true));
    release.complete();
    final answer = await sending;
    expect(answer.status, 401);
    expect(json(answer)['code'], ConduitErrorCodes.sessionExpired);
  });

  test(
    'a file past the server\'s own limit is refused before it is read',
    () async {
      serverLimitMb = 0.001;
      var read = false;
      final answer = await send(
        'tide-notes.txt',
        Uint8List(4096),
        onRead: () => read = true,
      );
      expect(answer.status, 400);
      expect(json(answer)['args'], containsPair('limit', '1048'));
      expect(read, isFalse);
      expect(uploads(), isEmpty);
    },
  );

  test('a model whose files do not go to LibreChat sends it nothing', () async {
    final provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(runtime.container);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    final model = DirectModelId.encode(
      saved.connections.single.id,
      'scripted-model',
    );
    var read = false;
    final answer = await send(
      'tide-notes.txt',
      utf8.encode('Not for LibreChat'),
      model: model,
      onRead: () => read = true,
    );
    expect(answer.status, 409);
    expect(json(answer)['args'], containsPair('reason', 'notLibreChat'));
    expect(read, isFalse);
    expect(uploads(), isEmpty);
  });

  test('the phone\'s own host does not take them', () async {
    final media = MediaService(ownServer: () async => null);
    addTearDown(media.close);
    final phone = ProtocolByteRoutes(
      services: () => services,
      media: media,
      holdsDirectFiles: false,
    );
    final answer = await phone.handle(
      ByteRequest(
        method: 'POST',
        url: Uri.parse(ConduitHttpRoutes.libreChatFiles.substring(1)),
        headers: const <String, String>{
          'x-conduit-filename': 'tide-notes.txt',
          'x-conduit-model': FakeLibreChatChat.model,
        },
        read: () => const Stream<List<int>>.empty(),
      ),
    )!;
    expect(answer.status, 501);
    expect(uploads(), isEmpty);
  });
}
