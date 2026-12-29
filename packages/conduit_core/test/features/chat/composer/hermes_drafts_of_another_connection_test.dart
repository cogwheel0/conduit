/// What is unsent in a chat of one Hermes connection, whichever is in use as it is
/// written and as it is read.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _harbour = HermesConnectionProfile(
  id: 'harbour',
  name: 'Harbour',
  baseUrl: 'https://harbour.example',
  documentTrustPrincipalId: 'harbour-principal',
);

/// The chat's own.
const _orchard = HermesConnectionProfile(
  id: 'orchard',
  name: 'Orchard',
  baseUrl: 'https://orchard.example',
  documentTrustPrincipalId: 'orchard-principal',
);

/// Not saved any more.
const _quarry = HermesConnectionProfile(
  id: 'quarry',
  name: 'Quarry',
  baseUrl: 'https://quarry.example',
  documentTrustPrincipalId: 'quarry-principal',
);

const _chat = 'local:hermes_tides';

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(enabled: true);

  @override
  List<HermesConnectionProfile> get connections => const [_harbour, _orchard];
}

final class _Sessions extends HermesSessionsController {
  _Sessions(this.twin);

  final bool twin;

  @override
  Future<List<HermesSessionSummary>> build() async => [
    if (twin) HermesSessionSummary(id: 'tides', title: 'Of its own'),
  ];
}

final class _InUse extends Notifier<String> {
  @override
  String build() => _harbour.id;

  void use(HermesConnectionProfile profile) => state = profile.id;
}

final _inUse = NotifierProvider<_InUse, String>(_InUse.new);

String _scope(HermesConnectionProfile profile) =>
    'hermes:${HermesConnectionStore.draftOwner(profile)}';

void main() {
  final silent = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = silent,
  );

  late AppDatabase device;
  late ProviderContainer app;

  /// Whether the connection in use lists a session of the chat's id.
  late bool twin;

  /// Whether that list is still being read as the chat opens.
  late bool listing;

  void start(HermesConnectionProfile inUse, {HermesConnectionProfile? of}) {
    app = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWithBuild(
          (_, _) => OpenWebUiDatabaseAccessPhase.open,
        ),
        appDatabaseProvider.overrideWithValue(null),
        directLocalDatabaseProvider.overrideWithValue(device),
        apiServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_Config.new),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(_inUse),
        ),
        hermesConnectionsProvider.overrideWithValue(const [_harbour, _orchard]),
        hermesSessionsProvider.overrideWith(() => _Sessions(twin)),
      ],
    );
    if (twin) app.listen(hermesSessionsProvider, (_, _) {});
    app.read(_inUse.notifier).use(inUse);
    app
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: _chat,
              title: 'Tides',
              createdAt: DateTime.utc(2026, 7, 14),
              updatedAt: DateTime.utc(2026, 7, 14),
              metadata: {
                'hermesSessionId': 'tides',
                kHermesConnectionIdentityMetadataKey:
                    HermesConfigController.connectionIdentityFor(
                      of ?? _orchard,
                    ),
              },
            ),
          ),
        );
  }

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = AppDatabase(NativeDatabase.memory());
    twin = listing = false;
  });
  tearDown(() async {
    app.dispose();
    await device.close();
    PreferencesStore.debugReset();
  });

  /// What the message box of the chat shows, as it is read now.
  Future<(String?, List<String>)> shown() async {
    final box = app.read(composerDraftContextProvider);
    final draft = await box.store!.readAll(box.scope, box.chatId);
    return (draft.text.isEmpty ? null : draft.text, draft.items);
  }

  Future<String?> lies(HermesConnectionProfile at) =>
      ComposerDraftStore(device).read(_scope(at), _chat);

  test('words written while another connection is in use are there with the '
      'chat\'s own', () async {
    start(_harbour);
    final box = app.read(composerDraftContextProvider);
    await box.store!.save(box.scope, box.chatId, 'Pack the kite.');
    app.read(_inUse.notifier).use(_orchard);
    check(app.read(composerDraftContextProvider)).equals(box);
    app.dispose();
    start(_orchard);
    check((await shown()).$1).equals('Pack the kite.');
  });

  String written(String text) => '{"v":1,"text":"$text","mentions":[]}';
  Future<List<Object>> stored() async => [
    ...await device.select(device.composerDrafts).get(),
    ...await device.select(device.composerItems).get(),
    ...await device.select(device.composerRecordings).get(),
  ];
  Future<void> record(HermesConnectionProfile at) async {
    final writer = await ComposerDraftStore(device).recordings.begin(
      id: 'a recording',
      scope: _scope(at),
      chatId: _chat,
      onFailure: () {},
    );
    writer.add(Uint8List(3200));
    await writer.close();
  }

  for (final (host, form) in [
    ('a window', (String text) => text),
    ('the phones', written),
  ]) {
    test('words, files and recordings of $host kept with the connection in use '
        'move to the chat\'s own as it is opened', () async {
      final store = ComposerDraftStore(device);
      await store.save(_scope(_harbour), _chat, form('Pack the kite.'));
      await store.saveItems(_scope(_harbour), _chat, ['a file']);
      await record(_harbour);

      // Not seen today either.
      start(_orchard);
      check((await shown()).$1).isNull();
      app.dispose();

      start(_harbour);
      // The recordings are asked for first.
      final box = app.read(composerDraftContextProvider);
      check(
        await box.store!.recordings.watchListed(box.scope, box.chatId).first,
      ).length.equals(1);
      final (words, items) = await shown();
      check(words).equals(form('Pack the kite.'));
      check(items).deepEquals(['a file']);
      check(await lies(_harbour)).isNull();
      app.dispose();
      start(_orchard);
      check((await shown()).$1).equals(form('Pack the kite.'));
    });
  }

  for (final (what, put)
      in <(String, Future<void> Function(ComposerDraftStore))>[
        (
          'the chat has words of its own',
          (store) =>
              store.save(_scope(_orchard), _chat, written('Low at six?')),
        ),
        (
          'an edit waits there',
          (store) => store.sending(
            '0' * 36,
            _scope(_harbour),
            _chat,
            const SentWords(
              'Pack the red kite.',
              edit: EditPlace.into('tides'),
            ),
          ),
        ),
        (
          'a draft is covered there',
          (store) => store.save(
            _scope(_harbour),
            _chat,
            coverDraft(written('From outside'), (
              draft: written('Pack the kite.'),
              since: DateTime.utc(2026, 7, 14),
            )),
          ),
        ),
        (
          'the one in use has a session of that id itself',
          (_) async => twin = true,
        ),
        (
          'the one in use turns out to have one before it would move',
          (_) async => twin = listing = true,
        ),
      ]) {
    test('all stays as it is where $what', () async {
      final store = ComposerDraftStore(device);
      await store.save(_scope(_harbour), _chat, written('Pack the kite.'));
      await store.saveItems(_scope(_harbour), _chat, ['a file']);
      await record(_harbour);
      await put(store);
      final before = await stored();
      start(_harbour);
      if (twin && !listing) await app.read(hermesSessionsProvider.future);
      if (twin) {
        check(app.read(hermesSessionsProvider).isLoading).equals(listing);
      }
      check((await shown()).$2).isEmpty();
      check(await stored()).deepEquals(before);
    });
  }

  test('a move that failed is tried again as the chat is opened again', () async {
    await ComposerDraftStore(
      device,
    ).save(_scope(_harbour), _chat, written('Pack the kite.'));
    for (final change in ['INSERT', 'UPDATE']) {
      await device.customStatement(
        'CREATE TRIGGER full_$change BEFORE $change ON composer_drafts '
        "BEGIN SELECT RAISE(ABORT, 'full'); END",
      );
    }
    start(_harbour);
    check((await shown()).$1).isNull();
    check(await lies(_harbour)).equals(written('Pack the kite.'));
    for (final change in ['INSERT', 'UPDATE']) {
      await device.customStatement('DROP TRIGGER full_$change');
    }
    app.invalidate(composerDraftContextProvider);
    check((await shown()).$1).equals(written('Pack the kite.'));
    check(await lies(_harbour)).isNull();
  });

  test('files stay in the box while the connection in use changes', () async {
    start(_harbour);
    final box = app.read(attachedFilesProvider.notifier)
      ..addRemoteFile(
        FileInfo(
          id: 'f1',
          filename: 'tides.txt',
          originalFilename: 'tides.txt',
          size: 4,
          mimeType: 'text/plain',
          createdAt: DateTime.utc(2026, 7, 14),
          updatedAt: DateTime.utc(2026, 7, 14),
        ),
      );
    app.read(_inUse.notifier).use(_orchard);
    check(app.read(attachedFilesProvider)).length.equals(1);
    app.read(_inUse.notifier).use(_harbour);
    check(app.read(attachedFilesProvider)).length.equals(1);
    box.clearAll();
  });

  test('a chat whose connection is not saved any more goes by the one in '
      'use', () async {
    start(_harbour, of: _quarry);
    check(app.read(composerDraftContextProvider).scope)
        .equals(_scope(_harbour));
  });
}
