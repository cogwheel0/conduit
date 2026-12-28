@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart' show ChatsCompanion;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show keptFilesDirectoryName;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/window_client.dart';

final class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void next() => state = Object();
}

final _sessionProvider = NotifierProvider<_Session, Object>(_Session.new);

final class _KeptIn extends NoNativeShareStaging {
  const _KeptIn(this.root);

  final Directory root;

  @override
  Future<Directory?> keptRoot() async => root;
}

/// What an unsent message holds beside its words, as a window stores it and
/// gets it back.
void main() {
  late Directory root;
  late Directory folder;
  late CoreRuntime runtime;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('conduit_draft_items');
    addTearDown(() => root.deleteSync(recursive: true));
    folder = Directory('${root.path}/$keptFilesDirectoryName')..createSync();
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = _KeptIn(root);
    addTearDown(() => ShareStagingPort.hostDefault = before);
    runtime = await startTestCore(
      root,
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_sessionProvider),
        ),
        hermesActiveConnectionIdProvider.overrideWithValue('shed'),
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: 'shed',
            name: 'Shed',
            documentTrustPrincipalId: 'wren',
            baseUrl: 'https://hermes.example.com',
          ),
        ]),
      ],
    );
    addTearDown(runtime.dispose);
  });

  /// A run of the host, over what the last one stored.
  (ProtocolServices, ProtocolByteRoutes) run({bool shared = false}) {
    final services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(
        window: runtime.window,
        sharesAppContainer: shared,
      ),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    final media = MediaService(ownServer: () async => null);
    addTearDown(media.close);
    services.attach(runtime.container);
    return (
      services,
      ProtocolByteRoutes(services: () => services, media: media),
    );
  }

  Future<ByteResponse> ask(
    ProtocolByteRoutes routes,
    String method,
    String path, {
    String? chat,
    Stream<List<int>> Function()? body,
  }) => routes.handle(
    ByteRequest(
      method: method,
      url: Uri.parse(path.substring(1)),
      headers: {
        if (method == 'POST') 'x-conduit-filename': 'tide%20table.txt',
        'x-conduit-chat': ?chat,
      },
      // As a request over HTTP hands them over: a file's sink refuses these.
      read: body ?? () => Stream<Uint8List>.value(utf8.encode('High at noon')),
    ),
  )!;

  Future<String> keep(ProtocolByteRoutes routes, {String? chat}) async {
    final answer = await ask(
      routes,
      'POST',
      ConduitHttpRoutes.draftFiles,
      chat: chat,
    );
    expect(answer.status, 200, reason: '${answer.body}');
    return KeptDraftFile.fromJson(
      jsonDecode(answer.body! as String) as Map<String, dynamic>,
    ).name;
  }

  Future<ByteResponse> read(
    ProtocolByteRoutes routes,
    String name, {
    String? chat,
  }) => ask(routes, 'GET', '${ConduitHttpRoutes.draftFiles}/$name', chat: chat);

  DraftItemDto file(String? kept, {String? fileId}) => DraftItemDto(
    file: DraftFileDto(
      name: 'tide table.txt',
      size: 12,
      kept: kept,
      fileId: fileId,
      destination: 'openWebUi',
      failed: fileId == null,
      error: fileId == null ? 'No answer' : null,
    ),
  );

  List<String> copies() => [
    for (final file in folder.listSync()) file.uri.pathSegments.last,
  ];

  const note = DraftItemDto(
    context: ContextAttachmentDto(
      id: 'note-1',
      kind: ContextAttachmentKind.note,
      name: 'Harbour',
      content: 'The pier closes at dusk.',
    ),
  );

  test('is there again in the next run, until it is taken out', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    await services.drafts.save(
      DraftSave(text: 'When is high tide?', items: [file(kept), note]),
    );

    final (next, nextRoutes) = run();
    await next.draftItems!.sweep();
    final draft = await next.drafts.get(const DraftRef());
    expect(draft.text, 'When is high tide?');
    expect(draft.items, [file(kept), note]);
    expect(
      utf8.decode((await read(nextRoutes, kept)).body! as List<int>),
      'High at noon',
    );

    await next.drafts.save(const DraftSave(text: 'And low tide?'));
    expect((await next.drafts.get(const DraftRef())).items, hasLength(2));
    await next.drafts.save(const DraftSave(items: [note]));
    final left = await next.drafts.get(const DraftRef());
    expect(left.text, 'And low tide?');
    expect(left.items, [note]);
    expect(copies(), isEmpty, reason: 'its copy went with the file');
    expect((await read(nextRoutes, kept)).status, 404);
  });

  test('what a later version of the app stored stays', () async {
    const later = '{"kind":"later","of":"tides"}';
    final (services, _) = run();
    final draft = await services.drafts.contextFor(null, null);
    await draft.store!.saveItems(draft.scope, draft.chatId, [later]);
    for (final items in [
      [note],
      <DraftItemDto>[],
    ]) {
      await services.drafts.save(DraftSave(items: items));
      final stored = await draft.store!.readItems(draft.scope, draft.chatId);
      expect(stored, hasLength(items.length + 1));
      expect(stored.last, later);
    }
  });

  test('gives out only the copies that the draft asked for names', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    expect((await read(routes, kept)).status, 404, reason: 'not named yet');
    await services.drafts.save(DraftSave(items: [file(kept)]));
    final outside = File('${root.path}/secret.txt')..writeAsStringSync('No');
    for (final name in ['..%2Fsecret.txt', 'x']) {
      expect((await read(routes, name)).status, 404, reason: name);
    }
    expect(outside.existsSync(), isTrue);
    final elsewhere = await ask(
      routes,
      'GET',
      '${ConduitHttpRoutes.draftFiles}/$kept',
      chat: 'direct-local:another',
    );
    expect(elsewhere.status, 404);
  });

  test('a temporary chat keeps none, and its file is not read', () async {
    final (_, routes) = run();
    var reads = 0;
    final answer = await ask(
      routes,
      'POST',
      ConduitHttpRoutes.draftFiles,
      chat: 'local:temp-1',
      body: () {
        reads++;
        return const Stream.empty();
      },
    );
    expect((answer.status, reads), (409, 0));
    expect(copies(), isEmpty);
  });

  test('what an upload cut short leaves, or a file taken out before its copy '
      'was named, is deleted', () async {
    final (services, routes) = run();
    Stream<List<int>> cut() async* {
      yield utf8.encode('High at');
      throw const HttpException('closed');
    }

    final answer = await ask(
      routes,
      'POST',
      ConduitHttpRoutes.draftFiles,
      body: cut,
    );
    expect(answer.status, 502);
    expect(copies(), isEmpty);

    final named = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(named)]));
    final unnamed = await keep(routes);
    await services.draftItems!.letGo([unnamed, named, 'direct-held-1']);
    expect(copies(), [named]);
  });

  test(
    'a start deletes what an earlier run left that no draft names',
    () async {
      final (services, routes) = run();
      final named = await keep(routes);
      await services.drafts.save(DraftSave(items: [file(named)]));
      final left = await keep(routes);
      expect(copies(), unorderedEquals([named, left]));
      // The clock of the file system may be coarser than Dart's.
      await Process.run('touch', [
        '-t',
        '202601010000',
        '${folder.path}/$left',
      ]);

      final (next, _) = run();
      await next.draftItems!.sweep();
      expect(copies(), [named]);
    },
  );

  test('a copy goes with its chat, however that is deleted, and with the '
      'storage that names it', () async {
    final (services, routes) = run();
    final container = runtime.container;
    final database = container.read(directLocalDatabaseProvider);
    final window = await windowClientOver(EventBus(), () => services.core);
    final ofNewChat = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(ofNewChat)]));
    const chatId = 'direct-local:pier';
    for (final (method, request) in [
      (ConduitMethods.chatsDelete, const ChatRef(id: chatId).toJson()),
      (
        ConduitMethods.chatsBulk,
        const BulkChats(
          chatIds: [chatId],
          action: BulkChatAction.delete,
        ).toJson(),
      ),
    ]) {
      await database
          .into(database.chats)
          .insert(
            ChatsCompanion.insert(
              id: chatId,
              title: 'Pier',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
      final ofChat = await keep(routes);
      await services.drafts.save(
        DraftSave(chatId: chatId, items: [file(ofChat)]),
      );
      expect(copies(), unorderedEquals([ofChat, ofNewChat]));
      final deleted = folder.watch(events: FileSystemEvent.delete).first;
      await window.sendRequest(method, request);
      await deleted;
      expect(copies(), [ofNewChat], reason: method);
    }

    await container.read(directLocalDatabasePurgeProvider)();
    await services.draftItems!.sweep();
    expect(copies(), isEmpty);
  });

  test("a Hermes chat's is there in the next run, too", () async {
    const chatId = 'local:hermes_s1';
    final (services, routes) = run();
    final kept = await keep(routes, chat: chatId);
    await services.drafts.save(
      DraftSave(chatId: chatId, items: [file(kept), note]),
    );
    final (next, nextRoutes) = run();
    await next.draftItems!.sweep();
    final draft = await next.drafts.get(const DraftRef(chatId: chatId));
    expect(draft.items, [file(kept), note]);
    expect((await read(nextRoutes, kept, chat: chatId)).status, 200);
  });

  test('a copy made under another account is not named, nor is its draft '
      'stored for this one', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    runtime.container.read(_sessionProvider.notifier).next();
    await services.drafts.save(
      DraftSave(
        items: [
          file(kept),
          file(kept, fileId: 'file-1'),
        ],
      ),
    );
    final draft = await services.drafts.get(const DraftRef());
    expect(draft.items, [file(null, fileId: 'file-1')]);
    expect((await read(routes, kept)).status, 404);

    // Another account's server is in use, or none.
    await runtime.container.read(activeServerProvider.future);
    await expectLater(
      services.drafts.save(
        const DraftSave(text: 'Mine', items: [note], account: 'marsh'),
      ),
      throwsA(
        isA<RpcError>().having(
          (error) => error.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
  });

  test('is not kept by a host whose app has its own composer', () async {
    final (services, routes) = run(shared: true);
    final answer = await ask(routes, 'POST', ConduitHttpRoutes.draftFiles);
    expect(answer.status, 501);
    const chatId = 'direct-local:pier';
    await services.drafts.save(const DraftSave(chatId: chatId, items: [note]));
    final draft = await services.drafts.get(const DraftRef(chatId: chatId));
    expect((draft.stored, draft.items), (true, null));
    final database = runtime.container.read(directLocalDatabaseProvider);
    expect(await database.composerItemsDao.everyPayload(), isEmpty);
  });
}
