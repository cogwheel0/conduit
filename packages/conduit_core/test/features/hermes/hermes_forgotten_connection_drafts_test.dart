import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/draft_items.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/models/hermes_project.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_project_places_store.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authTokenProvider3, currentUserProvider2, isAuthenticatedProvider2;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/providers/host_ports.dart' show cookieJarProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _alpha = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _beta = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

String _address(String id) => 'https://${id[0]}.example';
String _principal(String id) =>
    '${id.substring(0, 8)}-0000-4000-8000-000000000000';

/// Where New Chat keeps what is unsent for the connection [id].
String _newChat(String id) {
  final identity = HermesLocalDocumentTrustStore.connectionIdentity(
    endpointIdentity: HermesConfig.connectionEndpoint(_address(id))!,
    principalId: _principal(id),
  );
  return 'new:hermes:$identity:';
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDown(PreferencesStore.debugReset);

  for (final (how, forget) in [
    ('deleted', (HermesConfigController c) => c.deleteConnection(_alpha)),
    ('signed out of', (HermesConfigController c) => c.signOutDesktop()),
    (
      'given another address',
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: 'https://two.example',
      ),
    ),
  ]) {
    test('what New Chat holds for a connection that is $how goes from the open '
        'account too, and the names of its projects', () async {
      final (:container, :account, device: _) = await start();
      final drafts = ComposerDraftStore(account);
      for (final id in [_alpha, _beta]) {
        await drafts.save(_newChat(id), '', 'Half a thought');
      }
      String places(String id) => jsonEncode([id, _address(id), 'default']);
      for (final id in [_alpha, _beta]) {
        await HermesProjectPlacesStore.keep(places(id), {
          'tides': const HermesProject(id: 'p1', name: 'Harbour'),
        });
        await HermesProjectPlacesStore.keepClosed(places(id), {'/srv/pier'});
      }
      await forget(container.read(hermesConfigProvider.notifier));
      check(await drafts.read(_newChat(_alpha), '')).isNull();
      check(HermesProjectPlacesStore.of(places(_alpha))).isNull();
      check(HermesProjectPlacesStore.of(places(_beta))).isNotNull();
      check(HermesProjectPlacesStore.closed(places(_alpha))).isEmpty();
      check(HermesProjectPlacesStore.closed(places(_beta))).isNotEmpty();
      check(await drafts.read(_newChat(_beta), '')).equals('Half a thought');
    });
  }

  test('a new name leaves a connection the names of its projects', () async {
    final (:container, account: _, device: _) = await start();
    final places = jsonEncode([_alpha, _address(_alpha), 'default']);
    await HermesProjectPlacesStore.keep(places, {
      'tides': const HermesProject(id: 'p1', name: 'Harbour'),
    });
    await container
        .read(hermesConfigProvider.notifier)
        .saveConnection(
          connectionId: _alpha,
          baseUrl: _address(_alpha),
          name: 'Boathouse',
        );
    check(HermesProjectPlacesStore.of(places)).isNotNull();
  });

  test('an account opened after a connection was deleted keeps nothing of it, '
      'and takes nothing of it into New Chat', () async {
    final (:container, :account, device: _) = await start(open: false);
    // Kept while the account was open last. A folder's id can have a colon.
    const gone = 'new:hermes:0f0f:';
    const folder = 'local:atlas';
    for (final scope in [gone, '$gone$folder', _newChat(_beta)]) {
      await _keep(account, scope, 'Kept for $scope');
    }
    await _keep(account, '${_newChat(_beta)}$folder', 'Kept in the folder');
    container.read(_accountIsOpen.notifier).set(true);

    // Before the host's start clears it, too.
    check(await _newChatOfAnyModel(container))
        .equals('Kept for ${_newChat(_beta)}');
    check(await _scopes(account)).deepEquals({
      'new:',
      gone,
      '$gone$folder',
      '${_newChat(_beta)}$folder',
    });
    await _clearGone(container);
    check(
      await _scopes(account),
    ).deepEquals({'new:', '${_newChat(_beta)}$folder'});
  });

  test('an account opened while a connection is being deleted keeps what is '
      'unsent for it when that is taken back', () async {
    final cookies = _GatedCookieJar();
    final (:container, :account, :device) = await start(
      open: false,
      cookies: cookies,
    );
    final scope = _newChat(_alpha);
    final chats = 'hermes:${scope.split(':')[2]}';
    await _keep(account, scope, 'Half a thought');
    await _keep(device, chats, 'The other half');
    final config = container.read(hermesConfigProvider.notifier);
    final deleting = check(config.deleteConnection(_alpha)).throws<StateError>();
    await cookies.called.future;
    check(HermesConnectionStore.readDocument()!.connections).length.equals(1);

    container.read(_accountIsOpen.notifier).set(true);
    final cleared = _clearGone(container);
    await pumpEventQueue();
    // Its dashboard's cookies can't be cleared, so the connection stays.
    cookies.release.complete(false);
    await deleting;
    await cleared;
    check(HermesConnectionStore.readDocument()!.connections).length.equals(2);
    check(await _scopes(account)).deepEquals({scope});
    check(await _scopes(device)).deepEquals({chats});
  });

  for (final (how, spoil) in [
    ('a connection can\'t be read', (List rows) => (rows.last as Map).remove('id')),
    (
      'a connection has no address for the moment',
      (List rows) => (rows.last as Map)['base_url'] = '',
    ),
  ]) {
    test('while $how, nothing is taken for gone, nor into New Chat', () async {
      final (:container, :account, device: _) = await start();
      final stored =
          PreferencesStore.getString(PreferenceKeys.hermesConnections)!;
      final saved = jsonDecode(stored) as Map;
      spoil(saved['connections'] as List);
      await PreferencesStore.putChecked(
        PreferenceKeys.hermesConnections,
        jsonEncode(saved),
      );
      const gone = 'new:hermes:0f0f:';
      await _keep(account, gone, 'Left behind');
      await _keep(account, _newChat(_beta), 'Half a thought');
      await _clearGone(container);
      check(await _newChatOfAnyModel(container)).isNull();
      check(await _scopes(account)).deepEquals({gone, _newChat(_beta)});

      await PreferencesStore.putChecked(
        PreferenceKeys.hermesConnections,
        stored,
      );
      check(await _newChatOfAnyModel(container)).equals('Half a thought');
      check(await _scopes(account)).deepEquals({'new:', gone});
    });
  }

  test('one storage that fails keeps nothing of a deleted connection in the '
      'other, which takes nothing more of it', () async {
    final (:container, :account, :device) = await start();
    final scope = _newChat(_alpha);
    await _keep(account, scope, 'Half a thought');
    await device.customStatement(
      'DROP TABLE ${device.composerItems.actualTableName}',
    );
    await container.read(hermesConfigProvider.notifier).deleteConnection(_alpha);
    check(await _scopes(account)).isEmpty();
    // Deleting can fail here too: its words are not New Chat's all the same.
    await account.customStatement(
      "INSERT INTO composer_drafts (scope, chat_id, content, updated_at) "
      "VALUES ('$scope', '', 'Left behind', 1)",
    );
    check(await _newChatOfAnyModel(container)).isNull();
  });

  test('what is unsent for a Hermes connection stays over a renewed token and '
      'over another sign-in, and goes as the user signs out', () async {
    final (:container, :account, :device) = await start();
    final config = container.read(hermesConfigProvider.notifier);
    await _asGateway(config);
    container.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
    String newChat() => container.read(composerDraftContextProvider).scope;
    String chats() => newChat().substring('new:'.length).split(':').take(2)
        .join(':');
    const chat = 'local:hermes_s1';
    Future<void> write(String words) async {
      await _keep(account, newChat(), words);
      await _keep(account, '${newChat()}local:atlas', words);
      await ComposerDraftStore(device).save(chats(), chat, words);
      await device.composerRecordingsDao.create(
        id: words,
        scope: chats(),
        chatId: chat,
        createdAt: 1,
      );
    }

    Future<List<Object?>> unsent() async => [
      await ComposerDraftStore(account).read(newChat(), ''),
      await ComposerDraftStore(account).readItems(newChat(), ''),
      await ComposerDraftStore(account).read('${newChat()}local:atlas', ''),
      await ComposerDraftStore(device).read(chats(), chat),
      await device.composerRecordingsDao.savedIds(chats(), chat),
    ];
    List<Object?> all(String words) => [
      words,
      ['{}'],
      words,
      words,
      [words],
    ];
    const nothing = [null, <String>[], null, null, <String>[]];

    await _signIn(config, 'one');
    await write('Half a thought');
    await _keep(account, _newChat(_beta), 'The other one');
    await config.credentialsWriterFor(container.read(hermesConfigProvider))(
      HermesDesktopCredentials(nativeTokens: _tokens('two')),
    );
    check(await unsent()).deepEquals(all('Half a thought'));
    // The server refuses the session, and the user signs in again.
    await config.credentialsWriterFor(container.read(hermesConfigProvider))(
      HermesDesktopCredentials(),
    );
    await _signIn(config, 'three');
    check(await unsent()).deepEquals(all('Half a thought'));
    for (final kind in [
      HermesDesktopAuthKind.dashboardCookie,
      HermesDesktopAuthKind.nativePkce,
    ]) {
      await config.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        desktopAuthKind: kind,
      );
      check(await unsent()).deepEquals(all('Half a thought'));
    }

    final (before, beforeChats) = (newChat(), chats());
    final identity = container
        .read(hermesConfigProvider.notifier)
        .connections
        .map(HermesConfigController.connectionIdentityFor)
        .toList();
    await config.signOutDesktop();
    check(newChat()).not((it) => it.equals(before));
    check(await _scopes(account)).deepEquals({_newChat(_beta)});
    check(await _scopes(device)).isEmpty();
    // It is the same connection: its chats and their copies stay its own.
    check(
      config.connections
          .map(HermesConfigController.connectionIdentityFor)
          .toList(),
    ).deepEquals(identity);
    // A box that still has the words can't store them any more.
    for (final (storage, scope, id) in [
      (account, before, ''),
      (device, beforeChats, chat),
    ]) {
      await check(
        ComposerDraftStore(storage).save(scope, id, 'Half a thought'),
      ).throws<StateError>();
    }
    check(await _scopes(account)).deepEquals({_newChat(_beta)});

    await _signIn(config, 'another person');
    check(await unsent()).deepEquals(nothing);
    await write('Of the next one');
    // Its sign-outs are remembered through other changes, and a restart.
    await config.saveConnection(
      connectionId: _alpha,
      baseUrl: _address(_alpha),
      name: 'Harbour',
    );
    check(await unsent()).deepEquals(all('Of the next one'));
    await _clearGone(container);
    check(await unsent()).deepEquals(all('Of the next one'));
    // One of its chats is deleted, and is back with a later answer.
    final own = HermesConfigController.connectionIdentityFor(
      config.connections.first,
    )!;
    final chatDrafts = ComposerDraftStore(device);
    await device.composerDraftsDao.forgetHermesChat(
      config.draftOwnerOf(own),
      chat,
    );
    check(await chatDrafts.read(chats(), chat)).isNull();
    await check(chatDrafts.save(chats(), chat, 'Too late')).throws<StateError>();
    final deletes = hermesSessionDeletes(container, own, 's1');
    check(deletes).equals(1);
    check(hermesSessionOpened(container, own, 's1', deletes: deletes)).isTrue();
    await chatDrafts.save(chats(), chat, 'Once more');
  });

  test('files in a message box go as the user signs out of their Hermes '
      'connection, and no other box\'s', () async {
    final (:container, :account, :device) = await start();
    final config = container.read(hermesConfigProvider.notifier);
    await _asGateway(config);
    await _signIn(config, 'one');
    final items = container.read(draftItemsProvider);
    final box = container.read(contextAttachmentsProvider.notifier);
    List<String> held() => [
      for (final item in container.read(contextAttachmentsProvider))
        item.displayName,
    ];
    void add(String name) => box.addNote(
      noteId: name,
      displayName: name,
    );
    final select = container.read(selectedModelProvider.notifier).set;
    final open = container.read(activeConversationProvider.notifier);
    add('For the account');
    select(hermesSyntheticModel());
    await items.settled;
    add('For Hermes');
    await items.settled;
    container.read(draftBoxesProvider).opening(_session('s1'));
    open.set(_session('s1'));
    await items.settled;
    add('In the chat');
    await items.settled;
    check(held()).deepEquals(['In the chat']);
    check(await _scopes(device)).length.equals(1);

    await config.signOutDesktop();
    check(held()).isEmpty();
    await items.settled;
    check(await _scopes(device)).isEmpty();
    open.clear();
    await items.settled;
    check(held()).isEmpty();
    add('Of the next one');
    await items.settled;
    check(held()).deepEquals(['Of the next one']);
    select(const Model(id: 'wren', name: 'Wren'));
    await items.settled;
    check(held()).contains('For the account');
  });

  for (final (how, change, stays) in [
    (
      'another key',
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        apiKeyChanged: true,
        apiKey: 'key-2',
      ),
      true,
    ),
    ('a sign-out', (HermesConfigController c) => c.signOutDesktop(), false),
  ]) {
    test('when the app stops right after $how was saved, what is unsent '
        '${stays ? 'is there' : 'is cleared'} at the next start', () async {
      final (:container, :account, :device) = await start();
      final scope = _newChat(_alpha);
      await _keep(account, scope, 'Half a thought');
      await change(container.read(hermesConfigProvider.notifier));
      final saved =
          PreferencesStore.getString(PreferenceKeys.hermesConnections)!;

      // Nothing more was done than to save it: the drafts are as they were.
      final next = await start(saved: saved);
      await _keep(next.account, scope, 'Half a thought');
      await _keep(next.account, _newChat(_beta), 'The other one');
      await _keep(next.device, 'hermes:${scope.split(':')[2]}', 'And here');
      await _clearGone(next.container);
      check(await _scopes(next.account)).deepEquals({
        _newChat(_beta),
        if (stays) 'new:hermes:${_ownerOf(next.container, _alpha)}:',
      });
      check(await _scopes(next.device)).length.equals(stays ? 1 : 0);
    });
  }

  test('while it can\'t be told whose drafts one connection has, signing out '
      'of another clears what is unsent for that one alone', () async {
    final whole = await start();
    final stored =
        PreferencesStore.getString(PreferenceKeys.hermesConnections)!;
    check(whole.container.read(hermesConnectionsProvider)).length.equals(2);
    // As an earlier version left it that stopped while its key changed.
    final document = jsonDecode(stored) as Map;
    ((document['connections'] as List).last as Map)['base_url'] = '';
    final (:container, :account, device: _) = await start(
      saved: jsonEncode(document),
    );
    await _keep(account, _newChat(_alpha), 'Half a thought');
    await _keep(account, _newChat(_beta), 'The other one');
    check(HermesConnectionStore.savedDraftOwners()).isNull();
    await container.read(hermesConfigProvider.notifier).signOutDesktop();
    check(await _scopes(account)).deepEquals({_newChat(_beta)});
  });

  test('nor does an account opened later in that run keep it', () async {
    await start();
    final document =
        jsonDecode(
              PreferencesStore.getString(PreferenceKeys.hermesConnections)!,
            )
            as Map;
    ((document['connections'] as List).last as Map)['base_url'] = '';
    final (:container, :account, device: _) = await start(
      open: false,
      saved: jsonEncode(document),
    );
    await _keep(account, _newChat(_alpha), 'Half a thought');
    await _keep(account, _newChat(_beta), 'The other one');
    await container.read(hermesConfigProvider.notifier).signOutDesktop();
    container.read(_accountIsOpen.notifier).set(true);
    await _clearGone(container);
    check(HermesConnectionStore.savedDraftOwners()).isNull();
    check(await _scopes(account)).deepEquals({_newChat(_beta)});
  });

  test('files in New Chat go with another session key also while it can\'t be '
      'told whose drafts every connection has', () async {
    await start();
    final document =
        jsonDecode(
              PreferencesStore.getString(PreferenceKeys.hermesConnections)!,
            )
            as Map;
    ((document['connections'] as List).last as Map)['base_url'] = '';
    final (:container, account: _, device: _) = await start(
      saved: jsonEncode(document),
    );
    container.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
    final items = container.read(draftItemsProvider);
    await items.settled;
    container
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'n1', displayName: 'Tides');
    await items.settled;
    // As the message box does, which takes its files along at once.
    container.listen(
      hermesConfigProvider,
      (_, _) => container.read(contextAttachmentsProvider),
    );
    await container.read(hermesConfigProvider.notifier).saveConnection(
      connectionId: _alpha,
      baseUrl: _address(_alpha),
      sessionKeyChanged: true,
      sessionKey: 'mine',
    );
    await items.settled;
    check(HermesConnectionStore.savedDraftOwners()).isNull();
    check(container.read(contextAttachmentsProvider)).isEmpty();
  });

  test('files of a Hermes chat left aside go at a sign-out, also after another '
      'key; those of another connection stay', () async {
    final (:container, account: _, :device) = await start();
    final config = container.read(hermesConfigProvider.notifier);
    final items = container.read(draftItemsProvider);
    final box = container.read(contextAttachmentsProvider.notifier);
    final open = container.read(activeConversationProvider.notifier);
    List<String> held() => [
      for (final item in container.read(contextAttachmentsProvider))
        item.displayName,
    ];
    Future<void> show(Conversation chat) async {
      container.read(draftBoxesProvider).opening(chat);
      open.set(chat);
      await items.settled;
    }

    Future<void> add(String name) async {
      box.addNote(noteId: name, displayName: name);
      await items.settled;
    }

    // Two connections can have a chat of the same id.
    await show(_session('s1'));
    await add('Of Alpha');
    await config.setActiveConnection(_beta);
    await show(_session('s1'));
    check(held()).isEmpty();
    await add('Of Beta');
    await config.setActiveConnection(_alpha);
    await show(_session('s1'));
    check(held()).deepEquals(['Of Alpha']);
    // Deleted on one of them, it is still there on the other.
    container
        .read(draftBoxesProvider)
        .forget('local:hermes_s1', owner: _ownerOf(container, _alpha));
    await items.settled;
    check(held()).isEmpty();
    check(
      await _scopes(device),
    ).deepEquals({'hermes:${_ownerOf(container, _beta)}'});
    await add('Of Alpha');

    await show(_session('s2'));
    await config.saveConnection(
      connectionId: _alpha,
      baseUrl: _address(_alpha),
      apiKeyChanged: true,
      apiKey: 'key-2',
    );
    await items.settled;
    final alpha = _ownerOf(container, _alpha);
    check(await _scopes(device)).deepEquals({
      'hermes:$alpha',
      'hermes:${_ownerOf(container, _beta)}',
    });
    await config.signOutDesktop();
    await items.settled;
    check(
      await _scopes(device),
    ).deepEquals({'hermes:${_ownerOf(container, _beta)}'});
    await show(_session('s1'));
    check(held()).isEmpty();
    await config.setActiveConnection(_beta);
    await show(_session('s1'));
    check(held()).deepEquals(['Of Beta']);
  });

  test('the kept copy of a file in a Hermes chat is deleted at the sign-out', () async {
    final storage = Directory.systemTemp.createTempSync('conduit_support_');
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = _Storage(storage);
    addTearDown(() {
      ShareStagingPort.hostDefault = before;
      storage.deleteSync(recursive: true);
    });
    final (:container, account: _, :device) = await start();
    final picked = File('${storage.path}/tides.txt')..writeAsStringSync('Low');
    final kept = (await keepCopyOf(picked.path))!;
    final scope = 'hermes:${_ownerOf(container, _alpha)}';
    await ComposerDraftStore(device).saveItems(scope, 'local:hermes_s1', [
      StoredComposerFile(
        id: 'f1',
        name: 'tides.txt',
        size: 3,
        kept: kept,
        destination: AttachmentDestination.hermes,
      ).encode(),
    ]);
    // Shown once, and left aside.
    final items = container.read(draftItemsProvider);
    container.read(draftBoxesProvider).opening(_session('s1'));
    container.read(activeConversationProvider.notifier).set(_session('s1'));
    await items.settled;
    container.read(activeConversationProvider.notifier).clear();
    await items.settled;
    check((await keptFile(kept))!.existsSync()).isTrue();
    await container.read(hermesConfigProvider.notifier).signOutDesktop();
    await items.settled;
    check((await keptFile(kept))?.existsSync() ?? false).isFalse();
  });

  test('a sign-out that fails keeps what is unsent', () async {
    final cookies = _GatedCookieJar()..release.complete(false);
    final (:container, :account, device: _) = await start(cookies: cookies);
    final config = container.read(hermesConfigProvider.notifier);
    await _asGateway(config);
    container.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
    final scope = container.read(composerDraftContextProvider).scope;
    await _keep(account, scope, 'Half a thought');
    await check(config.signOutDesktop()).throws<StateError>();
    check(container.read(composerDraftContextProvider).scope).equals(scope);
    check(await _scopes(account)).deepEquals({scope});
  });

  test('a message on its way when the app stopped stays over another key, and '
      'goes at a sign-out', () async {
    final (:container, :account, :device) = await start();
    final config = container.read(hermesConfigProvider.notifier);
    final owner = _ownerOf(container, _alpha);
    const chat = 'local:hermes_s1';
    final sent = [
      (account, 'new:hermes:$owner:local:atlas', '', '1'),
      (device, 'hermes:$owner', chat, '2'),
    ];
    for (final (storage, scope, chatId, digit) in sent) {
      await storage.putSentWords(
        '${digit * 8}-0000-4000-8000-000000000000',
        scope,
        chatId,
        const SentWords('Half a thought'),
        withItems: false,
        takes: false,
      );
    }
    await config.saveConnection(
      connectionId: _alpha,
      baseUrl: _address(_alpha),
      apiKeyChanged: true,
      apiKey: 'key-2',
    );
    await _clearGone(container);
    check(await _scopes(account)).length.equals(1);
    check(await _scopes(device)).length.equals(1);
    await config.signOutDesktop();
    check(await _scopes(account)).isEmpty();
    check(await _scopes(device)).isEmpty();
    // One that is noted down late is not kept either.
    await device.putSentWords(
      '33333333-0000-4000-8000-000000000000',
      'hermes:$owner',
      chat,
      const SentWords('Too late'),
      withItems: false,
      takes: false,
    );
    check(await _scopes(device)).isEmpty();
  });

  test('what is attached while a sign-out is under way is there when that '
      'fails', () async {
    final secrets = _GatedSecrets({'hermes_api_key_v1:$_alpha': 'key'});
    final (:container, account: _, :device) = await start(secrets: secrets);
    final config = container.read(hermesConfigProvider.notifier);
    await _asGateway(config);
    // Late writes are refused for what a sign-out before has cleared.
    await _signIn(config, 'one');
    await config.signOutDesktop();
    await _signIn(config, 'two');
    final drafts = ComposerDraftStore(device);
    final scope = 'hermes:${_ownerOf(container, _alpha)}';
    await drafts.save(scope, 'local:hermes_s1', 'Half a thought');

    secrets.held = Completer<void>();
    final signingOut = check(config.signOutDesktop()).throws<StateError>();
    await secrets.asked.future;
    await drafts.saveItems(scope, 'local:hermes_s1', ['{}']);
    await drafts.save(scope, 'local:hermes_s1', 'Half a thought more');
    secrets.held!.complete();
    await signingOut;
    check('hermes:${_ownerOf(container, _alpha)}').equals(scope);
    check(
      await drafts.readItems(scope, 'local:hermes_s1'),
    ).deepEquals(['{}']);
    check(
      await drafts.read(scope, 'local:hermes_s1'),
    ).equals('Half a thought more');
  });

  test('files in the message box shown go at a sign-out from everywhere', () async {
    final (:container, account: _, device: _) = await start();
    final config = container.read(hermesConfigProvider.notifier);
    await _asGateway(config);
    await _signIn(config, 'one');
    container.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
    container
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'n1', displayName: 'Tides');
    // Shown, it is to be worked out again as soon as the connection changes.
    container.listen(contextAttachmentsProvider, (_, _) {});
    await config.signOutDesktop();
    final boxes = container.read(draftBoxesProvider);
    check(boxes.held<ChatContextAttachment>()).isEmpty();
    check(container.read(contextAttachmentsProvider)).isEmpty();
  });

  test('an account opened after the user signed out of a Hermes connection '
      'keeps nothing unsent of it', () async {
    final (:container, :account, device: _) = await start(open: false);
    final config = container.read(hermesConfigProvider.notifier);
    // Kept while the account was open last.
    await _keep(account, _newChat(_alpha), 'Half a thought');
    await _keep(account, _newChat(_beta), 'The other one');
    await config.signOutDesktop();
    container.read(_accountIsOpen.notifier).set(true);
    await _clearGone(container);
    check(await _scopes(account)).deepEquals({_newChat(_beta)});
  });

  for (final (what, before, after, stays) in [
    ('another API key', null, (apiKey: 'key-2', session: null, desktop: null), true),
    ('another session key', null, (apiKey: null, session: 'mine', desktop: null), false),
    (
      'another API key and session key',
      null,
      (apiKey: 'key-2', session: 'mine', desktop: null),
      false,
    ),
    (
      'another gateway token',
      HermesDesktopCredentials(legacyToken: 'token-1'),
      (
        apiKey: null,
        session: null,
        desktop: HermesDesktopCredentials(legacyToken: 'token-2'),
      ),
      true,
    ),
    (
      'other access headers',
      HermesDesktopCredentials(legacyToken: 'token-1'),
      (
        apiKey: null,
        session: null,
        desktop: HermesDesktopCredentials(
          legacyToken: 'token-1',
          accessHeaders: const {'X-Door': 'open'},
        ),
      ),
      true,
    ),
  ]) {
    test('a connection with $what ${stays ? 'keeps' : 'drops'} what is unsent '
        'in its chats, and leaves the other connection\'s', () async {
      final (:container, :account, :device) = await start();
      final config = container.read(hermesConfigProvider.notifier);
      if (before != null) {
        await config.saveConnection(
          connectionId: _alpha,
          baseUrl: _address(_alpha),
          mode: HermesBackendMode.desktopGateway,
          desktopCredentialsChanged: true,
          desktopCredentials: before,
        );
      }
      String owner() => _ownerOf(container, _alpha);
      final was = owner();
      const folder = 'local:atlas';
      for (final scope in ['new:hermes:$was:', 'new:hermes:$was:$folder']) {
        await _keep(account, scope, 'Half a thought');
      }
      await _keep(account, _newChat(_beta), 'The other one');
      const chat = 'local:hermes_s1';
      final chats = ComposerDraftStore(device);
      await chats.save('hermes:$was', chat, 'The other half');
      await device.composerRecordingsDao.create(
        id: 'r1',
        scope: 'hermes:$was',
        chatId: chat,
        createdAt: 1,
      );

      // What a message box finds as it hears of the change.
      Future<String?>? shown;
      container.listen(hermesConfigProvider, (_, _) {
        shown ??= ComposerDraftStore(
          account,
        ).read('new:hermes:${owner()}:', '');
      });
      await config.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        apiKeyChanged: after.apiKey != null,
        apiKey: after.apiKey,
        sessionKeyChanged: after.session != null,
        sessionKey: after.session,
        desktopCredentialsChanged: after.desktop != null,
        desktopCredentials: after.desktop,
      );
      final now = owner();
      check(now == was).equals(stays);
      check(await shown!).equals(stays ? 'Half a thought' : null);
      check(await _scopes(account)).deepEquals({
        _newChat(_beta),
        if (stays) ...{'new:hermes:$now:', 'new:hermes:$now:$folder'},
      });
      check(
        await chats.read('hermes:$now', chat),
      ).equals(stays ? 'The other half' : null);
      check(
        await device.composerRecordingsDao.savedIds('hermes:$now', chat),
      ).deepEquals([if (stays) 'r1']);
      check(await _scopes(device)).deepEquals({if (stays) 'hermes:$now'});
      check(
        await device.composerRecordingsDao.savedIds('hermes:$was', chat),
      ).deepEquals([if (stays) 'r1']);
    });
  }

  for (final (how, away, back) in [
    (
      'address',
      (HermesConfigController c) =>
          c.saveConnection(connectionId: _alpha, baseUrl: 'https://two.example'),
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
      ),
    ),
    (
      'profile',
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        desktopProfile: 'work',
      ),
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        desktopProfile: 'default',
      ),
    ),
    (
      'mode',
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        mode: HermesBackendMode.desktopGateway,
      ),
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        mode: HermesBackendMode.responsesApi,
      ),
    ),
  ]) {
    test('a connection whose $how was changed and changed back keeps what is '
        'unsent', () async {
      final (:container, :account, :device) = await start();
      final config = container.read(hermesConfigProvider.notifier);
      String owner() => _ownerOf(container, _alpha);
      final before = owner();
      await away(config);
      await back(config);
      // Another one each time: what was kept under the first is out of reach.
      check(owner()).not((it) => it.equals(before));

      for (final (database, scope, chat) in [
        (account, 'new:hermes:${owner()}:', ''),
        (device, 'hermes:${owner()}', 'local:hermes_s1'),
      ]) {
        final drafts = ComposerDraftStore(database);
        await drafts.save(scope, chat, 'Half a thought');
        await drafts.saveItems(scope, chat, ['{}']);
        await database.composerRecordingsDao.create(
          id: scope,
          scope: scope,
          chatId: chat,
          createdAt: 1,
        );
        check(await drafts.read(scope, chat)).equals('Half a thought');
        check(await drafts.readItems(scope, chat)).deepEquals(['{}']);
        check(
          await database.composerRecordingsDao.savedIds(scope, chat),
        ).deepEquals([scope]);
      }
    });
  }
}

HermesDesktopTokenSet _tokens(String who) => HermesDesktopTokenSet(
  accessToken: 'access-$who',
  refreshToken: 'refresh-$who',
  expiresAt: DateTime.utc(2030),
);

/// As the sign-in in the browser ends: with the writer it was given as it began.
Future<void> _signIn(HermesConfigController config, String who) =>
    config.nativeCredentialsWriter()(
      HermesDesktopCredentials(nativeTokens: _tokens(who)),
    );

Future<void> _asGateway(HermesConfigController config) => config.saveConnection(
  connectionId: _alpha,
  baseUrl: _address(_alpha),
  mode: HermesBackendMode.desktopGateway,
  desktopAuthKind: HermesDesktopAuthKind.nativePkce,
);

Conversation _session(String id) => markNativeHermesConversation(
  Conversation(
    id: 'local:hermes_$id',
    title: 'Harbour',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    metadata: {'backend': 'hermes', 'hermesSessionId': id},
  ),
);

/// Whose the drafts of the connection [id] are.
String _ownerOf(ProviderContainer container, String id) =>
    HermesConnectionStore.draftOwner(
      container
          .read(hermesConnectionsProvider)
          .singleWhere((profile) => profile.id == id),
    )!;

/// Holds what the host's start holds, until it has gone through the storages
/// that are open.
Future<void> _clearGone(ProviderContainer container) async {
  container.listen<void>(hermesGoneDraftsProvider, (_, _) {});
  // It looks into each first, and then takes its turn.
  for (final storage in [
    container.read(appDatabaseProvider),
    container.read(directLocalDatabaseProvider),
  ]) {
    await storage?.composerDraftsDao.hermesOwners();
  }
  await pumpEventQueue();
  await container
      .read(hermesConfigProvider.notifier)
      .inTurn(() async {});
}

/// What this account's New Chat holds, as the Mac's reads it for any model.
Future<String?> _newChatOfAnyModel(ProviderContainer container) async {
  await container.read(activeServerProvider.future);
  final draft = newChatDraftOfAnyModel(container.read, folderId: null);
  await bringHermesNewChatDrafts(draft, atWrite: () {});
  return draft.store!.read(draft.scope, '');
}

final _accountIsOpen = NotifierProvider<_AccountIsOpen, bool>(
  () => _AccountIsOpen(true),
);

final class _AccountIsOpen extends Notifier<bool> {
  _AccountIsOpen(this._first);

  final bool _first;

  @override
  bool build() => _first;

  void set(bool open) => state = open;
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => null;
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

final class _Storage extends NoNativeShareStaging {
  _Storage(this.kept);

  final Directory kept;

  @override
  Future<Directory?> keptRoot() async => kept;
}

/// Its deletions wait for [held] while that is set, and fail then.
final class _GatedSecrets extends InMemorySecureKeyValueStore {
  _GatedSecrets(super.initial);

  final asked = Completer<void>();
  Completer<void>? held;

  @override
  Future<void> delete({required String key}) async {
    if (held case final held?) {
      if (!asked.isCompleted) asked.complete();
      await held.future;
      throw StateError('The keychain is locked');
    }
    await super.delete(key: key);
  }
}

final class _GatedCookieJar extends NullCookieJarPort {
  final called = Completer<void>();

  /// What [clearForOrigin] reports, once it is completed.
  final release = Completer<bool>();

  @override
  Future<bool> clearForOrigin(String origin) {
    if (!called.isCompleted) called.complete();
    return release.future;
  }
}

/// The app with two connections, the first in use, and an account's chats.
Future<({ProviderContainer container, AppDatabase account, AppDatabase device})>
start({
  bool open = true,
  String? saved,
  CookieJarPort cookies = const NullCookieJarPort(),
  SecureKeyValueStore? secrets,
}) async {
  PreferencesStore.debugOverride(
    InMemoryKeyValueStore(<String, Object?>{
      PreferenceKeys.hermesEnabled: true,
      PreferenceKeys.hermesConnections: saved ?? HermesConnectionsDocument(
        connections: [
          for (final id in [_alpha, _beta])
            HermesConnectionProfile(
              id: id,
              name: id[0],
              baseUrl: _address(id),
              documentTrustPrincipalId: _principal(id),
            ),
        ],
      ).encode(),
      PreferenceKeys.hermesActiveConnectionId: _alpha,
    }),
  );
  final [device, account] = [
    for (var i = 0; i < 2; i++) AppDatabase(NativeDatabase.memory()),
  ];
  addTearDown(device.close);
  addTearDown(account.close);
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(
        secrets ??
            InMemorySecureKeyValueStore({'hermes_api_key_v1:$_alpha': 'key'}),
      ),
      directLocalDatabaseProvider.overrideWithValue(device),
      _accountIsOpen.overrideWith(() => _AccountIsOpen(open)),
      appDatabaseProvider.overrideWith(
        (ref) => ref.watch(_accountIsOpen) ? account : null,
      ),
      cookieJarProvider.overrideWithValue(cookies),
      activeServerProvider.overrideWith((_) async => null),
      currentUserProvider2.overrideWithValue(null),
      isAuthenticatedProvider2.overrideWithValue(true),
      storedFileNamesProvider.overrideWithValue(() async => {}),
      authTokenProvider3.overrideWithValue(null),
      apiServiceProvider.overrideWithValue(null),
      attachmentUploadQueueProvider.overrideWithValue(null),
      appSettingsProvider.overrideWith(_Settings.new),
      selectedModelProvider.overrideWith(_Selected.new),
      temporaryChatEnforcedProvider.overrideWithValue(false),
      primaryAccountKindProvider.overrideWithValue(
        PrimaryAccountKind.openWebUi,
      ),
    ],
  );
  addTearDown(container.dispose);
  container.read(hermesConfigProvider);
  while (container.read(hermesSecretsLoadingProvider)) {
    await Future<void>.delayed(Duration.zero);
  }
  return (container: container, account: account, device: device);
}

Future<void> _keep(AppDatabase database, String scope, String words) async {
  await ComposerDraftStore(database).save(scope, '', words);
  await database.composerItemsDao.replace(scope, '', ['{}']);
}

/// The scopes with words or files in [database].
Future<Set<String>> _scopes(AppDatabase database) async => {
  for (final row in await database.select(database.composerDrafts).get())
    row.scope,
  for (final row in await database.select(database.composerItems).get())
    row.scope,
};
