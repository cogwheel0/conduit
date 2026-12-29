/// What is unsent in a chat of one Hermes connection, whichever is in use as it is
/// written and as it is read.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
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

final class _InUse extends Notifier<String> {
  @override
  String build() => _harbour.id;

  void use(HermesConnectionProfile profile) => state = profile.id;
}

final _inUse = NotifierProvider<_InUse, String>(_InUse.new);

String _scope(HermesConnectionProfile profile) =>
    'hermes:${HermesConnectionStore.draftOwner(profile)}';

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  late AppDatabase device;
  late ProviderContainer app;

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
      ],
    );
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
  for (final (host, form) in [
    ('a window', (String text) => text),
    ('the phones', written),
  ]) {
    test('words of $host kept with the connection in use move to the chat\'s own '
        'as they are seen, below what is there', () async {
      final store = ComposerDraftStore(device);
      await store.save(_scope(_harbour), _chat, form('Pack the kite.'));
      await store.saveItems(_scope(_harbour), _chat, ['a file']);

      // Not seen today either.
      start(_orchard);
      check((await shown()).$1).isNull();
      check(await lies(_harbour)).isNotNull();
      app.dispose();
      await store.save(_scope(_orchard), _chat, form('Low at six?'));

      start(_harbour);
      final (words, items) = await shown();
      check(words).isNotNull()
        ..contains('Low at six?')
        ..contains('Pack the kite.')
        ..has((text) => text.indexOf('Pack') - text.indexOf('Low'), 'below')
            .isGreaterThan(0);
      check(items).deepEquals(['a file']);
      check(await lies(_harbour)).isNull();
      check((await shown()).$1, because: 'once only').equals(words);
      app.dispose();
      start(_orchard);
      check((await shown()).$1).equals(words);
    });
  }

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

  test('nothing more moves once the chat\'s own connection is in use', () async {
    start(_harbour);
    await shown();
    app.read(_inUse.notifier).use(_orchard);
    await ComposerDraftStore(
      device,
    ).save(_scope(_harbour), _chat, 'Of its twin there');
    check((await shown()).$1).isNull();
    check(await lies(_harbour)).equals('Of its twin there');
  });

  test('a chat whose connection is not saved any more goes by the one in '
      'use', () async {
    start(_harbour, of: _quarry);
    check(app.read(composerDraftContextProvider).scope).equals(_scope(_harbour));
  });
}
