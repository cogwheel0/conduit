@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart'
    show AppDatabase, ChatsCompanion;
import 'package:conduit_core/database/daos/sent_words.dart' show SentWords;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/models/user.dart' show User;
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show
        activeLibreChatAccountProvider,
        libreChatDatabaseManagerProvider,
        libreChatDatabaseProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show AuthNavigationState;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show libreChatAuthNavigationStateProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show keptFilesDirectoryName;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' show TableUpdateQuery, Value;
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

/// The storage of a LibreChat account that is signed in, too.
final class _Parked {
  AppDatabase? database;

  /// Whether that account has the chats.
  bool inCharge = false;

  void reset() {
    database = null;
    inCharge = false;
  }
}

const _parkedAccount = LibreChatAccount(
  id: 'librechat-1',
  server: LibreChatServer(baseUrl: 'https://quay.example.com'),
  userId: 'wren',
);

final _parked = _Parked();

final class _KeptIn extends NoNativeShareStaging {
  const _KeptIn(this.root);

  final Directory root;

  @override
  Future<Directory?> keptRoot() async => root;
}

/// Stores items once the test says so, or refuses them. With [holdsRead] it
/// waits before it reads what is there.
final class _HeldStore extends ComposerDraftStore {
  _HeldStore(super.database, {this.holdsRead = false});

  final bool holdsRead;
  final asked = Completer<void>();
  final stores = Completer<bool>();

  @override
  Future<List<String>> readItems(String scope, String chatId) async {
    if (holdsRead) {
      asked.complete();
      await stores.future;
    }
    return super.readItems(scope, chatId);
  }

  @override
  Future<bool> saveItems(
    String scope,
    String chatId,
    List<String> items, {
    Set<String>? seen,
  }) async {
    if (!asked.isCompleted) asked.complete();
    return await stores.future &&
        await super.saveItems(scope, chatId, items, seen: seen);
  }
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
    _parked.reset();
    runtime = await startTestCore(
      root,
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_sessionProvider),
        ),
        libreChatDatabaseProvider.overrideWith((ref) => _parked.database),
        libreChatAuthNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        activeLibreChatAccountProvider.overrideWithValue(_parkedAccount),
        primaryAccountKindProvider.overrideWith(
          (ref) => _parked.inCharge
              ? PrimaryAccountKind.libreChat
              : PrimaryAccountKind.openWebUi,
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
  (ProtocolServices, ProtocolByteRoutes) run({
    bool shared = false,
    ProviderContainer? container,
  }) {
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
    services.attach(container ?? runtime.container);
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
    check(because: '${answer.body}', answer.status).equals(200);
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
    check(draft.text).equals('When is high tide?');
    check(draft.items).isNotNull().deepEquals([file(kept), note]);
    check(utf8.decode((await read(nextRoutes, kept)).body! as List<int>))
        .equals('High at noon');

    await next.drafts.save(const DraftSave(text: 'And low tide?'));
    check((await next.drafts.get(const DraftRef())).items)
        .isNotNull()
        .length
        .equals(2);
    await next.drafts.save(const DraftSave(items: [note]));
    final left = await next.drafts.get(const DraftRef());
    check(left.text).equals('And low tide?');
    check(left.items).isNotNull().deepEquals([note]);
    await next.draftItems!.sweep();
    check(because: 'its copy went with the file', copies()).isEmpty();
    check((await read(nextRoutes, kept)).status).equals(404);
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
      check(stored).isNotNull().length.equals(items.length + 1);
      check(stored.last).equals(later);
    }
  });

  test('what was picked in its words is there again in the next run, while its '
      'name is at its place', () async {
    const skill = ComposerMentionDto(
      start: 4,
      end: 10,
      id: 'tide-tables',
      label: 'Tides',
      kind: MentionKind.skill,
    );
    final (services, _) = run();
    await services.drafts.save(
      const DraftSave(text: r'Ask $Tides now', mentions: [skill]),
    );
    await services.drafts.save(const DraftSave(items: [note]));

    final (next, _) = run();
    final draft = await next.drafts.get(const DraftRef());
    check(draft.text).equals(r'Ask $Tides now');
    check(draft.mentions).isNotNull().deepEquals([skill]);
    check(draft.items).isNotNull().deepEquals([note]);

    // Its words were changed by something that doesn't know of it.
    final place = await next.drafts.contextFor(null, null);
    final store = place.store!;
    for (final words in [r'So ask $Tides now', r'Ask Tides $', '']) {
      await store.save(place.scope, place.chatId, words);
      final changed = await next.drafts.get(const DraftRef());
      check(changed.text).equals(words);
      check(because: words, changed.mentions).isNull();
    }

    await next.drafts.save(
      const DraftSave(text: r'Ask $Tides now', mentions: [skill]),
    );
    // A window that names none has the name as text.
    await next.drafts.save(const DraftSave(text: r'Ask $Tides now'));
    check((await next.drafts.get(const DraftRef())).mentions).isNull();
    check(await store.readItems(place.scope, place.chatId)).length.equals(1);

    // Nor where a new run saves the box of the last one, and never read it.
    await next.drafts.save(
      const DraftSave(text: r'Ask $Tides now', mentions: [skill]),
    );
    final (last, _) = run();
    await last.drafts.save(const DraftSave(text: r'Ask $Tides now'));
    final typed = await last.drafts.get(const DraftRef());
    check(typed.mentions).isNull();
    check(typed.items).isNotNull().deepEquals([note]);
  });

  for (final model in [null, '', 'tide-model']) {
    test('a save of words that waits as their storage is closed is stored '
        'first, ${model == null ? 'alone' : 'with the model "$model"'}', () async {
    const skill = ComposerMentionDto(
      start: 4,
      end: 10,
      id: 'tide-tables',
      label: 'Tides',
      kind: MentionKind.skill,
    );
    final (services, _) = run();
    final database = runtime.container.read(directLocalDatabaseProvider);
    final busy = Completer<void>();
    final other = database.transaction(() => busy.future);
    final saving = services.drafts.save(
      DraftSave(text: r'Ask $Tides now', mentions: [skill], model: model),
    );
    await pumpEventQueue();
    final closing = database.close();
    busy.complete();
    await other;
    check((await saving).stored).isTrue();
    await closing;
  });
  }

  test('a save leaves a message of the last run, which never went out, for '
      'the next read', () async {
    const skill = ComposerMentionDto(
      start: 4,
      end: 10,
      id: 'tide-tables',
      label: 'Tides',
      kind: MentionKind.skill,
    );
    final (services, _) = run();
    final place = await services.drafts.contextFor(null, null);
    final lastRun = ComposerDraftStore(
      runtime.container.read(directLocalDatabaseProvider),
    );
    for (final (at, mentions) in [
      [skill],
      <ComposerMentionDto>[],
    ].indexed) {
      await lastRun.sending(
        '00000000-0000-4000-8000-00000000000$at',
        place.scope,
        place.chatId,
        SentWords('Unsent $at', plain: true),
        withItems: false,
      );
      await services.drafts.save(
        DraftSave(text: r'Ask $Tides now', mentions: mentions),
      );
      final draft = await services.drafts.get(const DraftRef());
      check(draft.text).equals('Ask \$Tides now\n\nUnsent $at');
      check(draft.mentions ?? []).deepEquals(mentions);
      await services.drafts.save(DraftSave(returned: draft.returned));
    }
  });

  // The drafts' storage is still busy as the first is asked for.
  test('the model of a new chat is the one saved last, by itself or with its '
      'words', () async {
    final (services, _) = run();
    final drafts = services.drafts;
    for (final (first, last, text) in [
      (
        const DraftSave(model: 'kite'),
        const DraftSave(text: 'Any herons there?', model: 'owl'),
        'Any herons there?',
      ),
      (
        const DraftSave(text: 'Any terns?', model: 'kite'),
        const DraftSave(model: 'owl'),
        'Any terns?',
      ),
    ]) {
      await drafts.save(const DraftSave(text: 'Any herons?', model: ''));
      final free = Completer<void>();
      final busy = (await drafts.contextFor(null, null)).store!.inTurn(
        () => free.future,
      );
      final saves = [for (final save in [first, last]) drafts.save(save)];
      await pumpEventQueue();
      free.complete();
      await Future.wait([busy, ...saves]);
      final draft = await drafts.get(const DraftRef());
      check((draft.text, draft.model?.id)).equals((text, 'owl'));
    }
  });

  test('gives out only the copies that the draft asked for names', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    check(
      because: 'not named yet',
      (await read(routes, kept)).status,
    ).equals(404);
    await services.drafts.save(DraftSave(items: [file(kept)]));
    final outside = File('${root.path}/secret.txt')..writeAsStringSync('No');
    for (final name in ['..%2Fsecret.txt', 'x']) {
      check(because: name, (await read(routes, name)).status).equals(404);
    }
    check(outside.existsSync()).isTrue();
    final elsewhere = await ask(
      routes,
      'GET',
      '${ConduitHttpRoutes.draftFiles}/$kept',
      chat: 'direct-local:another',
    );
    check(elsewhere.status).equals(404);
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
    check((answer.status, reads)).equals((409, 0));
    check(copies()).isEmpty();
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
    check(answer.status).equals(502);
    check(copies()).isEmpty();

    final named = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(named)]));
    final unnamed = await keep(routes);
    await services.draftItems!.letGo([unnamed, named, 'direct-held-1']);
    check(copies()).deepEquals([named]);
  });

  test('a copy that another window takes out of the draft while this one stores '
      'it is still named', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(kept)]));
    final items = services.draftItems!;
    final draft = await services.drafts.contextFor(null, null);
    final store = _HeldStore(
      runtime.container.read(directLocalDatabaseProvider),
      holdsRead: true,
    );
    final saves = items.save(
      (
        owner: draft.owner,
        scope: draft.scope,
        chatId: draft.chatId,
        store: store,
        temporary: draft.temporary,
      ),
      [file(kept)],
      atWrite: () {},
    );
    await store.asked.future;
    await services.drafts.save(const DraftSave(items: []));
    await items.sweep();
    store.stores.complete(true);

    check(await saves).isNotNull();
    await items.sweep();
    check((await services.drafts.get(const DraftRef())).items)
        .isNotNull()
        .deepEquals([file(kept)]);
    check((await read(routes, kept)).status).equals(200);
  });

  test('a copy that one window takes out of the draft while another waits to '
      'store it is still named', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(kept)]));
    await Future.wait([
      services.drafts.save(const DraftSave(items: [])),
      services.drafts.save(DraftSave(items: [file(kept)])),
    ]);
    await services.draftItems!.sweep();

    check((await services.drafts.get(const DraftRef())).items)
        .isNotNull()
        .deepEquals([file(kept)]);
    check((await read(routes, kept)).status).equals(200);
  });

  for (final stored in [true, false]) {
    test('a copy let go while a draft that names it is being stored '
        '${stored ? 'stays' : 'goes once that is refused'}', () async {
      final (services, routes) = run();
      final kept = await keep(routes);
      final items = services.draftItems!;
      final draft = await services.drafts.contextFor(null, null);
      final store = _HeldStore(
        runtime.container.read(directLocalDatabaseProvider),
      );
      final saves = items.save(
        (
          owner: draft.owner,
          scope: draft.scope,
          chatId: draft.chatId,
          store: store,
          temporary: draft.temporary,
        ),
        [file(kept)],
        atWrite: () {},
      );
      await store.asked.future;

      // Another window's draft was the last to name it.
      await items.letGo([kept]);
      check(copies()).deepEquals([kept]);

      store.stores.complete(stored);
      check(await saves != null).equals(stored);
      await items.sweep();
      check(copies()).deepEquals([if (stored) kept]);
    });
  }

  test(
    'a start deletes what an earlier run left that no draft names',
    () async {
      final (services, routes) = run();
      final named = await keep(routes);
      await services.drafts.save(DraftSave(items: [file(named)]));
      final left = await keep(routes);
      check({...copies()}).deepEquals({named, left});
      // The clock of the file system may be coarser than Dart's.
      await Process.run('touch', [
        '-t',
        '202601010000',
        '${folder.path}/$left',
      ]);

      final (next, _) = run();
      await next.draftItems!.sweep();
      check(copies()).deepEquals([named]);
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
      check({...copies()}).deepEquals({ofChat, ofNewChat});
      final deleted = folder.watch(events: FileSystemEvent.delete).first;
      await window.sendRequest(method, request);
      await deleted;
      check(because: method, copies()).deepEquals([ofNewChat]);
    }

    await container.read(directLocalDatabasePurgeProvider)();
    await services.draftItems!.sweep();
    check(copies()).isEmpty();
  });

  test('a copy goes once its row does, whoever deleted that', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(kept)]));
    final draft = await services.drafts.contextFor(null, null);
    final deleted = folder.watch(events: FileSystemEvent.delete).first;
    await runtime.container
        .read(directLocalDatabaseProvider)
        .composerDraftsDao
        .deleteDraft(draft.scope, draft.chatId);
    await deleted;
    check(copies()).isEmpty();
  });

  test('a copy stays while an item of a later version names it', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(kept)]));
    final other = await services.drafts.contextFor(null, 'quay');
    await other.store!.saveItems(other.scope, other.chatId, [
      '{"kind":"later","kept":"$kept"}',
    ]);
    await services.drafts.save(const DraftSave(items: []));
    await services.draftItems!.sweep();
    check(copies()).deepEquals([kept]);
  });

  test('a copy that no draft named goes with its account', () async {
    final (_, routes) = run();
    final mine = await keep(routes);
    final deleted = folder.watch(events: FileSystemEvent.delete).first;
    runtime.container.read(_sessionProvider.notifier).next();
    await deleted;
    check(copies()).isEmpty();
    final next = await keep(routes);
    check(copies()).deepEquals([next]);
    check(next).not((it) => it.equals(mine));
  });

  test('a file of the account that is not in charge is not named', () async {
    final (services, routes) = run();
    final kept = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(kept)]));
    final parked = runtime.container
        .read(libreChatDatabaseManagerProvider)
        .openForServerId('librechat-1');
    // Its row moves to the account that is signed in beside this one.
    await parked.composerItemsDao.replace('new:', '', [
      StoredComposerFile(name: 'tide table.txt', size: 12, kept: kept).encode(),
    ]);
    _parked.database = parked;
    runtime.container.invalidate(libreChatDatabaseProvider);
    await services.drafts.save(const DraftSave(items: []));
    await services.draftItems!.sweep();
    check(because: 'its own account needs it', copies()).deepEquals([kept]);

    await services.drafts.save(DraftSave(items: [file(kept)]));
    // Told as gone, without the other account's copy.
    final item = (await services.drafts.get(const DraftRef())).items!.single;
    check((item.file!.kept, item.file!.failed)).equals((null, true));
    check((await read(routes, kept)).status).equals(404);
  });

  test('a file that an account takes out of its draft is not the next '
      "account's to name, though that is stored after the change", () async {
    final (services, routes) = run();
    final container = runtime.container;
    final database = container
        .read(libreChatDatabaseManagerProvider)
        .openForServerId('librechat-1');
    void inCharge(bool libreChat) {
      _parked
        ..database = database
        ..inCharge = libreChat;
      container
        ..invalidate(libreChatDatabaseProvider)
        ..invalidate(primaryAccountKindProvider);
    }

    Future<List<String>?> save(_HeldStore store, List<DraftItemDto> holding) async {
      final draft = await services.drafts.contextFor(null, null);
      return services.draftItems!.save(
        (
          owner: draft.owner,
          scope: draft.scope,
          chatId: draft.chatId,
          store: store,
          temporary: draft.temporary,
        ),
        holding,
        atWrite: () {},
      );
    }

    inCharge(true);
    final kept = await keep(routes);
    await services.drafts.save(DraftSave(items: [file(kept)]));
    final first = _HeldStore(database);
    final takesOut = save(first, const []);
    await first.asked.future;

    inCharge(false);
    final next = _HeldStore(
      container.read(directLocalDatabaseProvider),
      holdsRead: true,
    );
    final names = save(next, [file(kept)]);
    await next.asked.future;
    first.stores.complete(true);
    check(await takesOut).isNotNull();
    next.stores.complete(true);
    check(await names).isNotNull();

    final draft = await services.drafts.get(const DraftRef());
    check(draft.items).isNotNull().deepEquals([file(null)]);
    check((await read(routes, kept)).status).equals(404);
  });

  test('a copy stays that a draft is about to name, though a sweep listed it '
      'under another account', () async {
    final asked = Completer<void>();
    final names = Completer<Set<String>>();
    final container = ProviderContainer(
      parent: runtime.container,
      overrides: [
        storedFileNamesProvider.overrideWithValue(() {
          if (!asked.isCompleted) asked.complete();
          return names.future;
        }),
        // Only somebody known is the same one again after another account.
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'wren',
            username: 'wren',
            email: 'wren@example.com',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final (services, routes) = run(container: container);
    void inCharge(bool libreChat) {
      _parked.inCharge = libreChat;
      runtime.container.invalidate(primaryAccountKindProvider);
    }

    final kept = await keep(routes);
    inCharge(true);
    final swept = services.draftItems!.sweep();
    await asked.future;
    inCharge(false);
    final draft = await services.drafts.contextFor(null, null);
    final store = _HeldStore(container.read(directLocalDatabaseProvider));
    final saves = services.draftItems!.save(
      (
        owner: draft.owner,
        scope: draft.scope,
        chatId: draft.chatId,
        store: store,
        temporary: draft.temporary,
      ),
      [file(kept)],
      atWrite: () {},
    );
    await store.asked.future;
    names.complete(const {});
    await swept;
    check(copies()).deepEquals([kept]);
    store.stores.complete(true);
    check(await saves).isNotNull();
    check((await read(routes, kept)).status).equals(200);
  });

  test('a save ends with its account: what its draft holds stays as it '
      'is', () async {
    final (services, routes) = run();
    final container = runtime.container;
    final database = container
        .read(libreChatDatabaseManagerProvider)
        .openForServerId('librechat-1');
    void inCharge(bool libreChat) {
      _parked
        ..database = database
        ..inCharge = libreChat;
      container
        ..invalidate(libreChatDatabaseProvider)
        ..invalidate(primaryAccountKindProvider);
    }

    inCharge(true);
    final kept = await keep(routes);
    DraftSave holding(List<DraftItemDto> items, {String? text}) =>
        DraftSave(text: text, items: items, account: 'librechat-1');
    await services.drafts.save(holding([file(kept)]));

    // The words are stored, and then another account is chosen.
    final switched = database
        .tableUpdates(TableUpdateQuery.onTable(database.composerDrafts))
        .first
        .then((_) => inCharge(false));
    await check(
      services.drafts.save(holding([file(kept), note], text: 'High tide?')),
    ).throws<RpcError>(
      (it) => it
          .has((error) => error.code, 'code')
          .equals(ConduitErrorCodes.sessionExpired),
    );
    await switched;
    await services.draftItems!.sweep();
    check(copies()).deepEquals([kept]);
    inCharge(true);
    final draft = await services.drafts.get(const DraftRef());
    check(draft.text).equals('High tide?');
    check(draft.items).isNotNull().deepEquals([file(kept)]);
  });

  test('drafts that were deleted are not those stored since', () async {
    final container = runtime.container;
    final databases = container.read(libreChatDatabaseManagerProvider);
    Future<String?> keptIn() async {
      _parked
        ..database = databases.openForServerId('librechat-1')
        ..inCharge = true;
      container
        ..invalidate(libreChatDatabaseProvider)
        ..invalidate(primaryAccountKindProvider);
      final (services, _) = run();
      return (await services.drafts.get(const DraftRef())).keptIn;
    }

    final before = await keptIn();
    check(before).isNotNull();
    check(because: 'the next run', await keptIn()).equals(before);
    await databases.deleteFor('librechat-1');
    check(await keptIn()).isNotNull().not((it) => it.equals(before!));
  });

  test('a draft of another account is refused, also before it is known which '
      'one is in charge', () async {
    final (services, _) = run();
    runtime.container.invalidate(activeServerProvider);
    check(runtime.container.read(activeServerProvider).isLoading).isTrue();
    for (final request in [
      const DraftSave(items: [note], account: 'marsh'),
      const DraftSave(text: 'Mine', account: 'marsh'),
    ]) {
      await check(services.drafts.save(request)).throws<RpcError>(
        (it) => it
            .has((error) => error.code, 'code')
            .equals(ConduitErrorCodes.sessionExpired),
      );
    }
    final draft = await services.drafts.get(const DraftRef());
    check(draft.text).equals('');
    check(draft.items).isNotNull().isEmpty();
  });

  test('a chat deleted here stores nothing more, and says so', () async {
    const chatId = 'direct-local:pier';
    final (services, _) = run();
    final database = runtime.container.read(directLocalDatabaseProvider);
    await database
        .into(database.chats)
        .insert(
          ChatsCompanion.insert(
            id: chatId,
            title: 'Pier',
            createdAt: 1,
            updatedAt: 1,
            deleted: const Value(true),
          ),
        );
    final saved = await services.drafts.save(
      const DraftSave(chatId: chatId, items: [note]),
    );
    check(saved.stored).isFalse();
  });

  test('what was picked in a message of the last run is in its words, not in '
      'newer ones', () async {
    ComposerMentionDto skill(int start) => ComposerMentionDto(
      start: start,
      end: start + 6,
      id: 'tide-tables',
      label: 'Tides',
      kind: MentionKind.skill,
    );
    const words = r'Ask $Tides now';
    final (services, _) = run();
    // Picked so late that the stored draft doesn't have it.
    await services.drafts.save(const DraftSave(text: ' Ask'));
    final sent = await services.drafts.keepSent(
      SendTurn(text: words, mentions: [skill(4)], fromDraft: true),
    );
    const newer = '$words, please';
    await services.drafts.save(const DraftSave(text: newer));
    // As in the next run: nobody has it.
    sent!.notSent();
    final draft = await services.drafts.get(const DraftRef());
    check(draft.text).equals('$newer\n\n$words');
    check(draft.mentions).isNotNull().deepEquals([skill(newer.length + 6)]);
  });

  test('words of a chat that has no row here are not stored, and it is said, '
      'with something picked in them, too', () async {
    const chatId = 'direct-local:pier';
    const skill = ComposerMentionDto(
      start: 4,
      end: 10,
      id: 'tide-tables',
      label: 'Tides',
      kind: MentionKind.skill,
    );
    final (services, _) = run();
    final database = runtime.container.read(directLocalDatabaseProvider);
    for (final hasRow in [false, true]) {
      if (hasRow) {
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
      }
      for (final mentions in [null, [skill]]) {
        final saved = await services.drafts.save(
          DraftSave(chatId: chatId, text: r'Ask $Tides now', mentions: mentions),
        );
        check(saved.stored).equals(hasRow);
        final draft = await services.drafts.get(const DraftRef(chatId: chatId));
        check(draft.text).equals(hasRow ? r'Ask $Tides now' : '');
        check(draft.mentions ?? []).deepEquals(hasRow ? mentions ?? [] : []);
      }
    }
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
    check(draft.items).isNotNull().deepEquals([file(kept), note]);
    check((await read(nextRoutes, kept, chat: chatId)).status).equals(200);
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
    check(draft.items)
        .isNotNull()
        .deepEquals([file(null), file(null, fileId: 'file-1')]);
    check((await read(routes, kept)).status).equals(404);

    // Another account's server is in use, or none.
    await runtime.container.read(activeServerProvider.future);
    await check(
      services.drafts.save(
        const DraftSave(text: 'Mine', items: [note], account: 'marsh'),
      ),
    ).throws<RpcError>(
      (it) => it
          .has((error) => error.code, 'code')
          .equals(ConduitErrorCodes.sessionExpired),
    );
  });

  test('is not kept by a host whose app has its own composer', () async {
    final (services, routes) = run(shared: true);
    final answer = await ask(routes, 'POST', ConduitHttpRoutes.draftFiles);
    check(answer.status).equals(501);
    const chatId = 'direct-local:pier';
    await services.drafts.save(const DraftSave(chatId: chatId, items: [note]));
    final draft = await services.drafts.get(const DraftRef(chatId: chatId));
    check((draft.stored, draft.items)).equals((true, null));
    final database = runtime.container.read(directLocalDatabaseProvider);
    check(await database.composerItemsDao.everyPayload()).isEmpty();

    // Its words are one text there, with what was picked in them.
    const stored = 'direct-local:quay';
    await database
        .into(database.chats)
        .insert(
          ChatsCompanion.insert(
            id: stored,
            title: 'Quay',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    const words =
        r'{"v":1,"text":"Ask $Tides now","mentions":[{"start":4,"end":10,'
        '"idType":"M","id":"tide-tables","label":"Tides","kind":"skill"}]}';
    final place = await services.drafts.contextFor(stored, null);
    await place.store!.save(place.scope, place.chatId, words);
    final shown = await services.drafts.get(const DraftRef(chatId: stored));
    check((shown.text, shown.mentions)).equals((words, null));
    final saved = await services.drafts.save(
      DraftSave(chatId: stored, text: shown.text),
    );
    check(saved.toJson().containsKey('mentions')).isFalse();
    check(await place.store!.read(place.scope, place.chatId)).equals(words);
    check(await database.composerItemsDao.everyPayload()).isEmpty();
  });
}
