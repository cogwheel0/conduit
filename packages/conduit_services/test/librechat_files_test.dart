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
import 'package:json_rpc_2/json_rpc_2.dart' show RpcException;
import 'package:checks/checks.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/scripted_openai.dart';
import 'support/window_client.dart';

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
        // As its server does: the app sends the name encoded.
        'filename': Uri.decodeComponent(
          RegExp('filename="([^"]+)"').firstMatch(form)?.group(1) ?? '',
        ),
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
      )
      ..on(
        'DELETE',
        '/api/files',
        (request, match) => FakeLibreChatResponse.json({
          'message': 'Files deleted successfully',
        }),
      );
    final signedIn = await services.libreChat.signIn(
      LibreChatSignIn(
        url: libreChat.url,
        email: 'avery@example.com',
        password: 'pw-avery',
      ),
    );
    check(signedIn.outcome).equals(LibreChatSignInOutcome.signedIn);
    await readSettled(runtime.container, libreChatModelCatalogProvider.future);
  });

  Future<ByteResponse> send(
    String name,
    List<int> bytes, {
    String model = FakeLibreChatChat.model,
    String? contentType,
    String? account,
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
        if (account != null) 'x-conduit-account': Uri.encodeComponent(account),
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
    check(because: '${answer.body}', answer.status).equals(200);
    final id = json(answer)['id'] as String;
    final sent = uploads().single;
    check(sent.path).equals('/api/files');
    check('${sent.data}').contains(marker);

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
    check(files.single['file_id']).equals(id);
    libreChat
      ..created('question-tide', 'What do the tide notes say?')
      ..text('answer-tide', 'Noon');
    await sending;
  });

  test('a copy the message did not send is deleted from that server, once, '
      'and an id with no record here deletes nothing', () async {
    final answer = await send(
      'tide-notes.txt',
      utf8.encode('Low tide at dusk.'),
      contentType: 'text/plain',
    );
    final id = json(answer)['id'] as String;
    List<Object?> deleted() => [
      for (final request in libreChat.fake.requests)
        if (request.method == 'DELETE' && request.path == '/api/files')
          for (final file in ((request.data as Map)['files'] as List))
            (file as Map)['file_id'],
    ];
    await services.libreChatFiles.release(<String>[id, 'not-a-record']);
    check(deleted()).deepEquals(<Object?>[id]);
    // Forgotten: let go again, it is not asked twice.
    await services.libreChatFiles.release(<String>[id]);
    check(deleted()).deepEquals(<Object?>[id]);
  });

  test('a copy the server did not delete is said to be still there, and '
      'letting go of it again deletes it', () async {
    final answer = await send(
      'tide-notes.txt',
      utf8.encode('Low tide at dusk.'),
      contentType: 'text/plain',
    );
    final id = json(answer)['id'] as String;
    final asked = <Object?>[];
    final answers = [
      FakeLibreChatResponse.json({'message': 'busy'}, statusCode: 500),
      // Taken, but its storage failed.
      FakeLibreChatResponse.json({
        'message': 'Some files could not be deleted',
        'failedFileIds': [id],
      }),
      FakeLibreChatResponse.json({'message': 'Files deleted successfully'}),
    ];
    libreChat.fake.on('DELETE', '/api/files', (request, match) {
      asked.add(((request.data as Map)['files'] as List).single['file_id']);
      return answers.removeAt(0);
    });
    final window = await windowClientOver(EventBus(), () => services.core);
    Future<Object?> letGo() => window.sendRequest(
      ConduitMethods.filesReleaseHeld,
      HeldFileIds(ids: <String>[id]).toJson(),
    );
    await check(letGo()).throws<RpcException>();
    await check(letGo()).throws<RpcException>();
    await letGo();
    check(asked).deepEquals(<Object?>[id, id, id]);
    // Deleted: there is nothing left to ask for.
    await letGo();
    check(asked).length.equals(3);
  });

  test('a picture goes as an image, with its size', () async {
    final png = img.encodePng(img.Image(width: 3, height: 2));
    final answer = await send('heron.png', png, contentType: 'image/png');
    check(because: '${answer.body}', answer.status).equals(200);
    final sent = uploads().single;
    check(sent.path).equals('/api/files/images');
    check('${sent.data}').contains('name="width"\r\n\r\n3');
    check('${sent.data}').contains('name="height"\r\n\r\n2');
  });

  test('a file whose message waits behind an answer keeps its '
      'name there', () async {
    final answer = await send(
      'tide notes.txt',
      utf8.encode('Low tide at dusk.'),
      contentType: 'text/plain',
    );
    final sending = services.turns.send(
      const SendTurn(model: FakeLibreChatChat.model, text: 'When is low tide?'),
    );
    await libreChat.streamOpened;
    libreChat
      ..created('question', 'When is low tide?')
      ..text('answer', 'At ');
    final chatId = (await sending).chatId;
    final waiting = services.turns.queueAdd(
      QueueAdd(
        chatId: chatId,
        text: 'And here?',
        fileIds: [json(answer)['id'] as String],
      ),
    );
    final file = waiting.drafts.single.files.single;
    check(file.name).equals('tide notes.txt');
  });

  test('a refusal for good is not tried again and says why, and any other is '
      'tried again', () async {
    const proxys = '<html>Not here</html>';
    for (final (status, body, retry, detail) in [
      (415, {'message': 'Unsupported file type: text/plain'}, false, true),
      (403, {'message': 'Forbidden: Insufficient permissions'}, false, true),
      (413, {'message': 'Larger than allowed'}, false, true),
      (413, proxys, false, false),
      (415, proxys, true, false),
      (429, {'message': 'Too many file upload requests'}, true, true),
      (500, {'message': 'Error processing file'}, true, true),
      (503, proxys, true, false),
    ]) {
      final why = '$status $body';
      libreChat.fake.on('POST', '/api/files', (request, match) {
        return body is String
            ? FakeLibreChatResponse.text(body, statusCode: status)
            : FakeLibreChatResponse.json(body, statusCode: status);
      });
      final answer = await send('tides.txt', utf8.encode('Low tide at dusk.'));
      final args = json(answer)['args'] as Map<String, dynamic>;
      check(
        because: why,
        args['retry'],
      ).equals(retry ? 'retryable' : 'exhausted');
      check(
        because: why,
        args['detail'],
      ).equals(detail ? (body as Map)['message'] : null);
    }
  });

  test('a file for another LibreChat account than the one in use is refused, '
      'unread', () async {
    var read = false;
    final refused = await send(
      'tide-notes.txt',
      utf8.encode('Low tide at dusk.'),
      account: 'librechat:another',
      onRead: () => read = true,
    );
    check(refused.status).equals(401);
    check(json(refused)['code']).equals(ConduitErrorCodes.sessionExpired);
    check(read).isFalse();
    check(uploads()).isEmpty();
    final taken = await send(
      'tide-notes.txt',
      utf8.encode('Low tide at dusk.'),
      account: services.libreChatFiles.accountNow(),
    );
    check(taken.status).equals(200);
  });

  test('a file whose LibreChat account is signed out before it goes up is '
      'refused, and the server hears nothing', () async {
    final body = StreamController<List<int>>();
    final reading = Completer<void>();
    final sending = routes.handle(
      ByteRequest(
        method: 'POST',
        url: Uri.parse(ConduitHttpRoutes.libreChatFiles.substring(1)),
        headers: const <String, String>{
          'x-conduit-filename': 'tide-notes.txt',
          'x-conduit-model': FakeLibreChatChat.model,
        },
        read: () {
          reading.complete();
          return body.stream;
        },
      ),
    )!;
    // The route reads the body: the account goes before it ends.
    await reading.future;
    await services.accounts.signOut(const AccountSignOut(force: true));
    body
      ..add(utf8.encode('Low tide at dusk.'))
      ..close();
    final answer = await sending;
    check(answer.status).equals(401);
    check(json(answer)['code']).equals(ConduitErrorCodes.sessionExpired);
    check(uploads()).isEmpty();
  });

  test('a file whose LibreChat account is signed out while it goes up is '
      'refused at once: its request is cancelled', () async {
    final answering = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    libreChat.fake.beforeAnswer = (request) async {
      if (request.method != 'POST' || request.path != '/api/files') return;
      answering.complete();
      await release.future;
    };
    final sending = send('tide-notes.txt', utf8.encode('Low tide at dusk.'));
    // The server has the whole request and holds its answer back.
    await answering.future;
    await services.accounts.signOut(const AccountSignOut(force: true));
    // Answered while the server still holds its answer: it never answers
    // before the test ends, so a request not cancelled never ends.
    final answer = await sending;
    check(answer.status).equals(401);
    check(json(answer)['code']).equals(ConduitErrorCodes.sessionExpired);
  });

  test('a file is judged once, against the limit the server gave', () async {
    var asked = 0;
    libreChat.fake.onRequest = (request) {
      if (request.path != '/api/files/config') return;
      // A second ask would hear a limit below the file's size.
      if (++asked > 1) serverLimitMb = 0.001;
    };
    final answer = await send('tide-notes.txt', Uint8List(4096));
    check(answer.status).equals(200);
    check(asked).equals(1);
  });

  test(
    'a file past the server\'s own limit is refused before it is read',
    () async {
      serverLimitMb = 1;
      var read = false;
      final answer = await send(
        'tide-notes.txt',
        Uint8List(1024 * 1024 + 1),
        onRead: () => read = true,
      );
      check(answer.status).equals(400);
      check(json(answer)['args'] as Map).deepEquals({
        'reason': 'fileRefused',
        'refusal': 'fileTooLarge',
        'name': 'tide-notes.txt',
        'limit': '1',
      });
      check(read).isFalse();
      check(uploads()).isEmpty();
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
    check(answer.status).equals(409);
    check((json(answer)['args'] as Map)['reason']).equals('notLibreChat');
    check(read).isFalse();
    check(uploads()).isEmpty();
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
    check(answer.status).equals(501);
    check(uploads()).isEmpty();
  });
}
