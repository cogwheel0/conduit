import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:drift/native.dart';
import 'package:mocktail/mocktail.dart' show Fake;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Api extends Fake implements ApiService {}

/// Answers the reads [chatMenuAvailability] makes, and nothing else.
final class _Reads {
  _Reads(this.values);

  final Map<Object, Object?> values;

  Object? read(Object provider) {
    if (!values.containsKey(provider)) {
      throw StateError('not read in this test: $provider');
    }
    return values[provider];
  }
}

const _quinn = User(
  id: 'user-1',
  username: 'quinn',
  email: 'quinn@example.test',
  name: 'Quinn',
  role: 'user',
);

Conversation _chat(String id, ChatStorageKind storage) =>
    withChatStorageProvenance(
      Conversation(
        id: id,
        title: 'Tide tables $id',
        createdAt: DateTime.utc(2026, 4, 2),
        updatedAt: DateTime.utc(2026, 4, 2),
        userId: _quinn.id,
      ),
      storage,
    );

final class _Session extends LibreChatSessionController {
  _Session(this.opened);

  final Future<LibreChatSessionState> opened;

  @override
  Future<LibreChatSessionState> build() => opened;

  void becomes(LibreChatSessionState next) => state = AsyncData(next);
}

LibreChatAccount _libreChatAccount(String id) => LibreChatAccount(
  id: id,
  server: LibreChatServer(baseUrl: 'https://chat.example.com'),
  userId: id,
);

LibreChatSessionState _signedIn(String account) => LibreChatSignedInState(
  _libreChatAccount(account),
  LibreChatSessionHandle(
    session: LibreChatSession(
      accessToken: 'synthetic',
      user: LibreChatUser(id: account, name: account),
    ),
    store: InMemoryLibreChatSessionStore(),
    renew: (session) async => session,
  ),
);

_Reads _account({
  bool sharedLinks = false,
  bool export = true,
  bool import = true,
  bool online = true,
}) => _Reads(<Object, Object?>{
  currentUserProvider2: _quinn,
  apiServiceProvider: Object(),
  libreChatSharingOfferedProvider: sharedLinks,
  chatMarkUnreadSupportedProvider: true,
  openWebUiChatActionOfferedProvider('export'): export,
  openWebUiChatImportOfferedProvider: import,
  isOnlineProvider: online,
  foldersAvailableProvider: true,
  openWebUiChatPermissionsProvider: kEveryChatPermission,
});

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/chat_summaries.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  test('drawer context can suppress Mark as Unread', () {
    for (final row
        in (fixture['drawer'] as List).cast<Map<String, dynamic>>()) {
      final chat = _chat('c1', ChatStorageKind.openWebUi);
      final state = drawerReadState(
        row['read'] == true ? chat.copyWith(lastReadAt: chat.updatedAt) : chat,
        searching: row['searching'] == true,
        selected: row['selected'] == true,
        generating: row['generating'] == true,
      );
      check(state.unread).equals(row['unread'] as bool);
      check(state.canMarkUnread).equals(row['canMarkUnread'] as bool);
    }
  });

  for (final row in (fixture['menus'] as List).cast<Map<String, dynamic>>()) {
    test(row['case'] as String, () {
      final account = _account(
        sharedLinks: row['sharedLinks'] == true,
        online: row['online'] != false,
        import: row['import'] != false,
        export: row['export'] != false,
      );
      account.values[foldersAvailableProvider] = row['folders'] != false;
      account.values[chatMarkUnreadSupportedProvider] =
          row['markUnread'] != false;
      final off = (row['off'] as List?) ?? const [];
      account.values[openWebUiChatPermissionsProvider] = (
        delete: !off.contains('delete'),
        deleteMessage: true,
        edit: true,
        rate: true,
        readAloud: true,
        regenerate: true,
        share: !off.contains('share'),
      );
      final storage = row['storage'] as String?;
      final chat = Conversation(
        id: row['id'] as String? ?? 'c1',
        title: 'Garden',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        userId: row['otherOwner'] == true ? 'other' : _quinn.id,
        shareId: row['shared'] == true ? 'link' : null,
      );
      final menu = chatMenuAvailability(
        account,
        storage == 'hermes'
            ? markNativeHermesConversation(chat)
            : storage == null
            ? chat
            : withChatStorageProvenance(
                chat,
                ChatStorageKind.values.byName(storage),
              ),
      );
      check({
        if (menu.share) 'share',
        if (menu.duplicate) 'duplicate',
        if (menu.move) 'move',
        if (menu.markUnread) 'markUnread',
        if (menu.generateTitle) 'generateTitle',
        if (menu.export) 'export',
        if (menu.tags) 'tags',
        if (menu.delete) 'delete',
      }).deepEquals((row['enabled'] as List).cast<String>().toSet());
    });
  }

  test('Share of a LibreChat chat is offered until its server said that the role '
      'may not', () async {
    var role = Completer<LibreChatCapabilities>();
    var account = 'one';
    final session = Completer<LibreChatSessionState>();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(_quinn),
        apiServiceProvider.overrideWithValue(null),
        openWebUiChatPermissionsProvider.overrideWithValue(
          kEveryChatPermission,
        ),
        activeLibreChatAccountProvider.overrideWith(
          (_) => _libreChatAccount(account),
        ),
        libreChatSessionProvider.overrideWith(() => _Session(session.future)),
        // Without a session nothing is allowed, as the real one has it.
        libreChatCapabilitiesProvider.overrideWith(
          (ref) async =>
              ref.watch(libreChatSessionProvider).asData?.value
                  is LibreChatSignedInState
              ? role.future
              : LibreChatCapabilities.minimal,
        ),
      ],
    );
    addTearDown(container.dispose);
    final chat = _chat('c1', ChatStorageKind.libreChat);
    final seen = <bool>[];
    container.listen(libreChatSharingOfferedProvider, (_, offered) {
      seen.add(offered);
    });
    Future<void> offers(bool share) async {
      await pumpEventQueue();
      check(chatMenuAvailability(container, chat).share).equals(share);
      check(container.read(libreChatSharingOfferedProvider)).equals(share);
    }

    await offers(true);
    final sessions =
        container.read(libreChatSessionProvider.notifier) as _Session;
    // Signed out by its server, which says nothing of the role either.
    session.complete(LibreChatNeedsSignIn(_libreChatAccount('one')));
    await offers(true);
    sessions.becomes(_signedIn('one'));
    await offers(true);
    role.complete(const LibreChatCapabilities(sharedLinks: true));
    await offers(true);
    role = Completer();
    container.invalidate(libreChatCapabilitiesProvider);
    await offers(true);
    role.completeError(StateError('500'));
    await offers(true);
    check(seen).isEmpty();
    role = Completer()..complete(LibreChatCapabilities.minimal);
    container.invalidate(libreChatCapabilitiesProvider);
    await offers(false);
    // The answer goes on counting while the same is asked again, and after
    // that failed.
    role = Completer();
    container.invalidate(libreChatCapabilitiesProvider);
    await offers(false);
    role.completeError(StateError('500'));
    await offers(false);
    sessions.becomes(LibreChatNeedsSignIn(_libreChatAccount('one')));
    await offers(false);
    role = Completer();
    sessions.becomes(_signedIn('one'));
    await offers(false);
    check(seen).deepEquals([false]);
    // Of this account alone.
    account = 'two';
    container.invalidate(activeLibreChatAccountProvider);
    await offers(true);
    // A link there is can be copied all the same.
    check(
      chatMenuAvailability(container, chat.copyWith(shareId: 'web')).share,
    ).isTrue();
  });

  test('what the account may not do is left out of its own chats only', () async {
    const nothing = (
      delete: false,
      deleteMessage: false,
      edit: false,
      rate: false,
      readAloud: false,
      regenerate: false,
      share: false,
    );
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    Future<Set<String>> offered(
      Conversation chat,
      OpenWebUiChatPermissions permissions, {
      bool temporary = false,
    }) async {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(_Api()),
          currentUserProvider2.overrideWithValue(_quinn),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          appDatabaseProvider.overrideWith((ref) => database),
          libreChatSyncEngineProvider.overrideWithValue(null),
          libreChatCapabilitiesProvider.overrideWith(
            (ref) async => LibreChatCapabilities.minimal,
          ),
          openWebUiChatActionAllowedProvider.overrideWith(
            (ref, action) async => true,
          ),
          openWebUiChatPermissionsProvider.overrideWithValue(permissions),
        ],
      );
      addTearDown(container.dispose);
      final actions = await chatActionAvailability(
        container,
        chat,
        temporary: temporary,
      );
      return {
        if (actions.editMessages) 'edit',
        if (actions.regenerate) 'regenerate',
        if (actions.readAloud) 'readAloud',
        if (actions.rate) 'rate',
        if (actions.deleteMessages) 'deleteMessages',
      };
    }

    // The chat on show, as the phone's page asks.
    for (final (chat, permitted) in [
      (null, true),
      (_chat('c1', ChatStorageKind.openWebUi), false),
      (_chat('c2', ChatStorageKind.directLocal), true),
      (_chat('c3', ChatStorageKind.libreChat), true),
    ]) {
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWithBuild((_, _) => chat),
          openWebUiChatPermissionsProvider.overrideWithValue(nothing),
          reviewerModeProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      check(container.read(activeChatPermissionsProvider))
          .equals(permitted ? kEveryChatPermission : nothing);
    }

    final own = _chat('c1', ChatStorageKind.openWebUi);
    const every = {'edit', 'regenerate', 'readAloud', 'rate', 'deleteMessages'};
    check(await offered(own, kEveryChatPermission)).deepEquals(every);
    check(await offered(own, nothing)).isEmpty();
    // A chat of another account, still open while this one took over.
    check(
      await offered(own.copyWith(userId: 'user-2'), kEveryChatPermission),
    ).deepEquals({'edit', 'regenerate', 'readAloud'});

    const others = {'edit', 'regenerate', 'readAloud', 'deleteMessages'};
    check(
      await offered(_chat('c2', ChatStorageKind.directLocal), nothing),
    ).deepEquals(others);
    check(
      await offered(_chat('c3', ChatStorageKind.libreChat), nothing),
    ).deepEquals({...others}..remove('deleteMessages'));

    final temporary = Conversation(
      id: 'local:t',
      title: 'Tide tables',
      createdAt: DateTime.utc(2026, 4, 2),
      updatedAt: DateTime.utc(2026, 4, 2),
      messages: [
        ChatMessage(
          id: 'a',
          role: 'assistant',
          content: 'High at noon.',
          timestamp: DateTime.utc(2026, 4, 2),
        ),
      ],
    );
    check(await offered(temporary, nothing, temporary: true)).isEmpty();
    check(
      await offered(
        temporary.copyWith(
          messages: [
            temporary.messages.single.copyWith(
              metadata: {'transport': 'direct'},
            ),
          ],
        ),
        nothing,
        temporary: true,
      ),
    ).deepEquals(others);
  });

  test(
    'the open chat\'s actions wait only on permissions that count',
    () async {
      final capabilities = Completer<LibreChatCapabilities>();
      var away = false;
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(_Api()),
          currentUserProvider2.overrideWithValue(_quinn),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          appDatabaseProvider.overrideWith((ref) => null),
          libreChatSyncEngineProvider.overrideWithValue(null),
          chatMarkUnreadSupportedProvider.overrideWithValue(true),
          // The server has not answered yet.
          libreChatCapabilitiesProvider.overrideWith(
            (ref) =>
                away ? throw StateError('no answer') : capabilities.future,
          ),
          openWebUiChatActionAllowedProvider.overrideWith(
            (ref, action) => Completer<bool>().future,
          ),
        ],
      );
      addTearDown(container.dispose);

      Future<void> settles(Conversation chat, {bool temporary = false}) =>
          chatActionAvailability(container, chat, temporary: temporary);

      final libreChat = _chat('c5', ChatStorageKind.libreChat);
      // Shared already, temporary, or another user's: no link to ask about.
      final shared = await chatActionAvailability(
        container,
        libreChat.copyWith(shareId: 'share-1'),
      );
      check(shared.share).isTrue();
      await settles(libreChat, temporary: true);
      await settles(libreChat.copyWith(userId: 'someone-else'));
      // Not an Open WebUI chat: no Export to ask about.
      await settles(_chat('c6', ChatStorageKind.directLocal));

      ChatActionAvailability? opened;
      final opening = chatActionAvailability(
        container,
        libreChat,
      ).then((actions) => opened = actions);
      await pumpEventQueue();
      check(opened).isNotNull().has((a) => a.share, 'share').isTrue();
      capabilities.complete(const LibreChatCapabilities(sharedLinks: true));
      await opening;
      await container.read(libreChatCapabilitiesProvider.future);
      check((await chatActionAvailability(container, libreChat)).share)
          .isTrue();

      // Read again and not to be had: what the server said last holds.
      away = true;
      container.invalidate(libreChatCapabilitiesProvider);
      await check(
        container.read(libreChatCapabilitiesProvider.future),
      ).throws<StateError>();
      check((await chatActionAvailability(container, libreChat)).share)
          .isTrue();
    },
  );
}
