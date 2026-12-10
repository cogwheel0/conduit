import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_attachment_upload.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/testing.dart';
import 'package:test/test.dart';

Map<String, dynamic> _vectors() =>
    jsonDecode(File('test/fixtures/attachment_routing.json').readAsStringSync())
        as Map<String, dynamic>;

void main() {
  test('a chat\'s files go where the shared cases say', () {
    final cases = (_vectors()['routes'] as List).cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(10);
    for (final c in cases) {
      final backend = c['backend'] as String?;
      final route = attachmentRouteFor(
        backend: backend == null
            ? null
            : AttachmentBackend.values.byName(backend),
        chatId: c['chatId'] as String?,
        channel: c['channel'] as bool? ?? false,
        hermesTakesFiles: c['hermesTakesFiles'] as bool?,
      );
      check(because: c['name'] as String, route.toJson()).deepEquals({
        'destination': c['destination'],
        if (c['refusal'] != null) 'refusal': c['refusal'],
      });
    }
  });

  test('a Direct model\'s file is decided as the shared cases say', () {
    final cases = (_vectors()['directFiles'] as List)
        .cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(15);
    for (final c in cases) {
      final file = c['file'] as Map<String, dynamic>;
      final limits = c['limits'] as Map<String, dynamic>;
      final verdict = directFileVerdict(
        name: file['name'] as String,
        bytes: file['bytes'] as int,
        isImage: file['isImage'] as bool,
        limits: directAttachmentLimits(
          images: limits['images'] as bool,
          pdfInput: limits['pdf'] as bool,
          maxImages: limits['maxImages'] as int,
        ),
        others: [
          for (final o in (c['others'] as List).cast<Map<String, dynamic>>())
            DirectTrayFile(
              name: o['name'] as String,
              isImage: o['isImage'] as bool,
              bytes: o['bytes'] as int,
            ),
        ],
      );
      check(
        because: c['name'] as String,
        verdict.toJson(),
      ).deepEquals(c['verdict'] as Map<String, dynamic>);
    }
  });

  test('a model\'s backend is the one the core minted it for', () {
    final direct = DirectModelRegistry().replaceProfileModels(
      DirectConnectionProfile(
        id: 'routing-profile',
        name: 'Routing provider',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      ),
      [DirectRemoteModel(id: 'local-model')],
    ).single;
    final libreChat = libreChatCatalog(
      startupConfig: const <String, dynamic>{},
      endpoints: const <String, dynamic>{
        'openAI': <String, dynamic>{'order': 0},
      },
      models: const <String, List<String>>{
        'openAI': <String>['sample-model'],
      },
    ).single;
    check(attachmentBackendOf(direct)).equals(AttachmentBackend.direct);
    check(attachmentBackendOf(hermesSyntheticModel()))
        .equals(AttachmentBackend.hermes);
    check(attachmentBackendOf(libreChat)).equals(AttachmentBackend.libreChat);
    // A server's model named like another backend's is the server's.
    for (final id in [direct.id, libreChat.id, 'hermes:agent:default']) {
      check(
        because: id,
        attachmentBackendOf(Model(id: id, name: id)),
      ).equals(AttachmentBackend.openWebUi);
    }
  });

  group('a LibreChat attachment', () {
    const server = LibreChatServer(baseUrl: 'https://chat.example.com');
    const target = LibreChatTarget(
      kind: LibreChatTargetKind.endpoint,
      endpoint: 'openAI',
      model: 'sample-model',
    );
    late FakeLibreChatServer fake;
    late LibreChatApiService api;
    late List<FakeLibreChatRequest> uploads;

    setUp(() async {
      fake = FakeLibreChatServer()..addUser();
      uploads = [];
      final auth = LibreChatAuthService(server, adapter: fake);
      addTearDown(auth.close);
      final signedIn = await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn;
      final client = LibreChatHttpClient(
        server: server,
        adapter: fake,
        session: LibreChatSessionHandle(
          session: signedIn.session,
          store: InMemoryLibreChatSessionStore(),
          renew: auth.renew,
        ),
      );
      addTearDown(client.close);
      api = LibreChatApiService(client);
      for (final path in ['/api/files', '/api/files/images']) {
        fake.on('POST', path, (request, match) {
          uploads.add(request);
          return FakeLibreChatResponse.json(<String, dynamic>{
            'file_id': 'server-file-1',
            'filename': 'notes.txt',
          });
        });
      }
    });

    void serverLimitMegabytes(Object? limit) =>
        fake.on('GET', '/api/files/config', (request, match) {
          return limit == null
              ? FakeLibreChatResponse.json(<String, dynamic>{}, statusCode: 500)
              : FakeLibreChatResponse.json(<String, dynamic>{
                  'serverFileSizeLimit': limit,
                });
        });

    test('goes to the account\'s server and is named by its id', () async {
      serverLimitMegabytes(1);
      final record = await uploadLibreChatAttachment(
        api: api,
        target: target,
        bytes: Uint8List.fromList(utf8.encode('Heron count at dawn.')),
        name: 'notes.txt',
      );
      check(record['file_id']).equals('server-file-1');
      check(uploads.single.path).equals('/api/files');
    });

    test('an image goes to the image route with its size', () async {
      serverLimitMegabytes(1);
      await uploadLibreChatAttachment(
        api: api,
        target: target,
        bytes: Uint8List(148),
        name: 'tile.png',
        imageSize: (width: 1, height: 1),
      );
      check(uploads.single.path).equals('/api/files/images');
    });

    test('is refused unsent past the server\'s limit', () async {
      serverLimitMegabytes(1);
      await check(
        uploadLibreChatAttachment(
          api: api,
          target: target,
          bytes: Uint8List(1024 * 1024 + 1),
          name: 'big.txt',
        ),
      ).throws<LibreChatApiException>();
      check(uploads).isEmpty();
    });

    test('a server that cannot say keeps LibreChat\'s 512 MB', () async {
      serverLimitMegabytes(null);
      check(await libreChatServerFileSizeLimit(api))
          .equals(kLibreChatDefaultServerFileSizeLimit);
    });
  });
}
