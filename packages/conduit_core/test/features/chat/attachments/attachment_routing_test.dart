import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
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
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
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
        directModelUnbound: c['directModelUnbound'] as bool? ?? false,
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
          for (final directModelUnbound in [false, true]) {
            if (directModelUnbound &&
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
              directModelUnbound: directModelUnbound,
            );
            final route = attachmentRouteFor(
              facts,
              chatId: chatId,
              directLocalChat: directLocalChat,
              directModelUnbound: directModelUnbound,
              hermesTakesFiles: true,
            );
            final because =
                '${c['name']} (chat $chatId, on the device $directLocalChat, '
                'unbound $directModelUnbound)';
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

  group('read from the app\'s state, as the send reads it', () {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'routing',
        name: 'Routing',
        url: 'https://owui.example.test',
      ),
      workerManager: WorkerManager(),
    );

    ProviderContainer stateWith(Model model, DirectModelRegistry registry) {
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(() => _NoChat()),
          apiServiceProvider.overrideWithValue(api),
          selectedModelProvider.overrideWithValue(model),
          directModelRegistryProvider.overrideWithValue(registry),
          reviewerModeProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    // A server's own model whose id merely looks like a Direct one: the send
    // gate lets it through to the server, so its files go there too.
    test('a server\'s model with a direct-looking id is the server\'s', () {
      const model = Model(id: 'direct:server:value', name: 'Direct-like id');
      final container = stateWith(model, DirectModelRegistry());
      check(
        isSendBlocked(
          reviewerMode: false,
          api: api,
          selectedModel: model,
          hasTrustedDirectBinding: false,
        ),
      ).isFalse();
      check(chatSendRefusalFor(container, chat: null)).isNull();
      check(attachmentRouteForChat(container, chat: null).toJson())
          .deepEquals({'destination': 'openWebUi'});
    });

    // A Direct model the app minted whose profile is then removed: the real
    // send refuses it before anything is written or sent, and its files are
    // refused for the same reason. Derived from the registry, not a flag.
    test('a Direct model whose profile was removed is refused by the send and '
        'its files go nowhere', () async {
      final registry = DirectModelRegistry();
      final model = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'gone-profile',
          name: 'Gone provider',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://localhost:11434',
        ),
        [DirectRemoteModel(id: 'local-model')],
      ).single;
      registry.retainProfiles(const <String>[]);
      final container = stateWith(model, registry);
      check(attachmentRouteForChat(container, chat: null).toJson()).deepEquals({
        'destination': 'refused',
        'sendRefusal': 'directModelUnavailable',
      });
      await check(
        sendMessageWithContainer(container, 'Heron count at dawn?', null),
      ).throws<ChatBackendNotReadyException>(
        (it) => it
            .has((error) => error.reason, 'reason')
            .equals(ChatBackendNotReady.modelUnavailable),
      );
      check(container.read(chatMessagesProvider)).isEmpty();
    });

    // A Direct (or Apple) model on the device reads no Open WebUI context:
    // refused before the turn shows, as the other backends' are, not as an
    // error answer under a message that was never sent.
    test('context goes nowhere a device Direct model would refuse it', () async {
      final registry = DirectModelRegistry();
      final profile = DirectConnectionProfile(
        id: 'tide-profile',
        name: 'Tide provider',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      );
      final model = registry.replaceProfileModels(profile, [
        DirectRemoteModel(id: 'tide-model'),
      ]).single;
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(() => _NoChat()),
          apiServiceProvider.overrideWithValue(api),
          selectedModelProvider.overrideWithValue(model),
          directModelRegistryProvider.overrideWithValue(registry),
          effectiveDirectConnectionProfilesFutureProvider.overrideWith(
            (ref) async => [profile],
          ),
          reviewerModeProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      const note = ChatContextAttachment(
        id: 'note-1',
        type: ChatContextAttachmentType.note,
        displayName: 'Pond survey',
      );
      container.read(contextAttachmentsProvider.notifier).add(note);
      await check(
        sendMessageWithContainer(container, 'Heron count at dawn?', null),
      ).throws<ChatContextNotTakenException>();
      check(container.read(chatMessagesProvider)).isEmpty();
      check(container.read(contextAttachmentsProvider)).deepEquals([note]);
    });

    // LibreChat cannot read Open WebUI's notes or knowledge: the send used
    // to go without them, saying nothing. A queued batch carries the context
    // its drafts captured, with the composer's own empty.
    for (final queued in [false, true]) {
      test('context goes nowhere a LibreChat model would leave it out'
          '${queued ? ', when a queued batch carries it' : ''}', () async {
        final model = libreChatCatalog(
          startupConfig: const <String, dynamic>{},
          endpoints: const <String, dynamic>{
            'Sample': <String, dynamic>{'order': 0},
          },
          models: const <String, List<String>>{
            'Sample': <String>['sample-model'],
          },
        ).single;
        final container = stateWith(model, DirectModelRegistry());
        const note = ChatContextAttachment(
          id: 'note-1',
          type: ChatContextAttachmentType.note,
          displayName: 'Pond survey',
        );
        if (!queued) {
          container.read(contextAttachmentsProvider.notifier).add(note);
        }
        await check(
          queued
              ? durableSend(
                  container,
                  'Heron count at dawn?',
                  null,
                  contextAttachments: const [note],
                  backendPrepared: true,
                )
              : sendMessageWithContainer(
                  container,
                  'Heron count at dawn?',
                  null,
                ),
        ).throws<ChatContextNotTakenException>();
        check(container.read(chatMessagesProvider)).isEmpty();
        check(container.read(contextAttachmentsProvider))
            .deepEquals(queued ? const [] : const [note]);
      });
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
    othersChat: f['othersChat'] as bool,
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

final class _NoChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}
