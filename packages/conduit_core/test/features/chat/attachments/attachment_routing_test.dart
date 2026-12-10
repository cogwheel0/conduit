import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelSource;
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_attachment_upload.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/testing.dart';
import 'package:test/test.dart';

Map<String, dynamic> _vectors() => jsonDecode(
  File('test/fixtures/transcript/attachment_route.json').readAsStringSync(),
) as Map<String, dynamic>;

void main() {
  test('a chat\'s files go where the shared cases say', () {
    final file = _vectors();
    final cases = (file['routes'] as List).cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(10);
    for (final c in cases) {
      final facts = _facts({
        ...file['base'] as Map<String, dynamic>,
        ...c['facts'] as Map<String, dynamic>,
      });
      final route = attachmentRouteFor(
        facts,
        chatId: c['chatId'] as String?,
        directLocalChat: c['directLocalChat'] as bool? ?? false,
        reservedModelUnbound: c['reservedModelUnbound'] as bool? ?? false,
        channel: c['channel'] as bool? ?? false,
        hermesTakesFiles: c['hermesTakesFiles'] as bool?,
      );
      check(
        because: c['name'] as String,
        route.toJson(),
      ).deepEquals(c['expected'] as Map<String, dynamic>);
    }
  });

  // send_route.json's facts, each in a new chat and an open one, kept on
  // the device or not, with a Direct identity unbound or not: wherever the
  // send would refuse the message, its files go to no server.
  test('a message the send will refuse never sends its files anywhere', () {
    final sends = jsonDecode(
      File('test/fixtures/transcript/send_route.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    const destinations = {
      AttachmentDestination.openWebUi,
      AttachmentDestination.hermes,
      AttachmentDestination.device,
      AttachmentDestination.libreChat,
    };
    var refused = 0;
    for (final c in (sends['cases'] as List).cast<Map<String, dynamic>>()) {
      final facts = _facts({
        ...sends['base'] as Map<String, dynamic>,
        ...c['facts'] as Map<String, dynamic>,
      });
      for (final chatId in <String?>[null, 'c1']) {
        for (final directLocalChat in [false, true]) {
          for (final reservedModelUnbound in [false, true]) {
            if (reservedModelUnbound &&
                (!facts.modelSelected ||
                    facts.hermesModel ||
                    facts.libreChatModel ||
                    facts.directBinding != null)) {
              continue;
            }
            final refusal = chatSendRefusal(
              facts,
              newChat: chatId == null,
              directLocalChat: directLocalChat,
              reservedModelUnbound: reservedModelUnbound,
            );
            final route = attachmentRouteFor(
              facts,
              chatId: chatId,
              directLocalChat: directLocalChat,
              reservedModelUnbound: reservedModelUnbound,
              hermesTakesFiles: true,
            );
            final because =
                '${c['name']} (chat $chatId, on the device $directLocalChat, '
                'unbound $reservedModelUnbound)';
            if (refusal == null) {
              check(because: because, route.sendRefusal).isNull();
              continue;
            }
            refused++;
            check(because: because, route.sendRefusal).equals(refusal);
            check(
              because: because,
              destinations.contains(route.destination),
            ).isFalse();
          }
        }
      }
    }
    check(refused).isGreaterThan(10);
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

    test(
      'cancelled while the server\'s limit is asked, it ends unsent',
      () async {
        final asked = Completer<void>();
        final answer = Completer<FakeLibreChatResponse>();
        fake.on('GET', '/api/files/config', (request, match) {
          asked.complete();
          return answer.future;
        });
        final cancel = CancelToken();
        final upload = uploadLibreChatAttachment(
          api: api,
          target: target,
          bytes: Uint8List.fromList(utf8.encode('Heron count at dawn.')),
          name: 'notes.txt',
          cancelToken: cancel,
        );
        await asked.future;
        cancel.cancel('removed');
        await check(upload).throws<LibreChatApiException>();
        answer.complete(
          FakeLibreChatResponse.json(<String, dynamic>{
            'serverFileSizeLimit': 1,
          }),
        );
        check(uploads).isEmpty();
      },
    );

    test('a server that cannot say keeps LibreChat\'s 512 MB', () async {
      serverLimitMegabytes(null);
      check(await libreChatServerFileSizeLimit(api))
          .equals(kLibreChatDefaultServerFileSizeLimit);
    });
  });
}

ChatSendRouteFacts _facts(Map<String, dynamic> f) {
  final binding = f['directBinding'] as String?;
  return (
    temporaryChat: f['temporaryChat'] as bool,
    temporaryChatEnabled: f['temporaryChatEnabled'] as bool,
    hasDatabase: f['hasDatabase'] as bool,
    reviewerMode: f['reviewerMode'] as bool,
    modelSelected: f['modelSelected'] as bool,
    hermesModel: f['hermesModel'] as bool,
    libreChatModel: f['libreChatModel'] as bool,
    libreChatChat: f['libreChatChat'] as bool,
    directBinding: binding == null
        ? null
        : DirectModelSource.values.byName(binding),
  );
}
