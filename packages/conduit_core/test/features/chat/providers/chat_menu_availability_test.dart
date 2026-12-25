import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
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

_Reads _account({
  bool sharedLinks = false,
  AsyncValue<bool> export = const AsyncData<bool>(true),
  AsyncValue<bool> import = const AsyncData<bool>(true),
  bool online = true,
}) => _Reads(<Object, Object?>{
  currentUserProvider2: _quinn,
  apiServiceProvider: Object(),
  libreChatCapabilitiesProvider: AsyncData<LibreChatCapabilities>(
    LibreChatCapabilities(sharedLinks: sharedLinks),
  ),
  chatMarkUnreadSupportedProvider: true,
  openWebUiChatActionAllowedProvider('export'): export,
  openWebUiChatImportAllowedProvider: import,
  isOnlineProvider: online,
  foldersAvailableProvider: true,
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
      AsyncValue<bool> permission(String key) =>
          row.containsKey(key) && row[key] == null
          ? const AsyncLoading<bool>()
          : AsyncData(row[key] != false);
      final account = _account(
        sharedLinks: row['sharedLinks'] == true,
        online: row['online'] != false,
        import: permission('import'),
        export: permission('export'),
      );
      account.values[foldersAvailableProvider] = row['folders'] != false;
      account.values[chatMarkUnreadSupportedProvider] =
          row['markUnread'] != false;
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
      }).deepEquals((row['enabled'] as List).cast<String>().toSet());
    });
  }

  test(
    'the open chat\'s actions wait only on permissions that count',
    () async {
      final capabilities = Completer<LibreChatCapabilities>();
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
            (ref) => capabilities.future,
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
      check(opened).isNotNull().has((a) => a.share, 'share').isFalse();
      capabilities.complete(const LibreChatCapabilities(sharedLinks: true));
      await opening;
      await container.read(libreChatCapabilitiesProvider.future);
      check((await chatActionAvailability(container, libreChat)).share)
          .isTrue();
    },
  );
}
