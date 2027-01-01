import 'dart:convert';
import 'dart:async';

import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider;
import 'package:conduit_core/providers/answering_chats.dart'
    show answeringChatIdsProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:flutter_test/flutter_test.dart';

import 'sidebar_page_test_support.dart';

/// Open WebUI's Clone of any chat, as `copy-1`; records what it was asked.
final class _CloningApi extends SidebarTestSidebarApiService {
  final cloned = <String>[];
  Object? cloneFails;
  Completer<void>? held;

  @override
  Future<Map<String, dynamic>> cloneChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    cloned.add(id);
    await held?.future;
    if (cloneFails case final error?) throw error;
    return <String, dynamic>{
      'id': 'copy-1',
      'user_id': 'user-1',
      'title': 'Clone of Chat $id',
      'chat': <String, dynamic>{
        'history': <String, dynamic>{
          'currentId': null,
          'messages': <String, dynamic>{},
        },
      },
      'created_at': 50,
      'updated_at': 50,
      'archived': false,
      'pinned': false,
      'folder_id': null,
      'meta': <String, dynamic>{},
    };
  }
}

/// Records each chat opened, and opens it.
final class _Selection extends ConversationSelection {
  final opened = <Conversation>[];

  @override
  Future<ConversationSelectionResult> select(
    Conversation summary, {
    ChatOpenAttempt? page,
  }) async {
    opened.add(summary);
    return const ConversationSelectionResult.committed();
  }
}

/// May import chats, which Open WebUI's Clone needs.
const _admin = User(
  id: 'user-1',
  username: 'quinn',
  email: 'quinn@example.test',
  role: 'admin',
);

void main() {
  final markAsUnread = AppLocalizationsEn().markAsUnread;
  final readAt = DateTime(2026, 1, 1, 12);

  Conversation chat(String id, {DateTime? lastReadAt}) => Conversation(
    id: id,
    title: 'Chat $id',
    createdAt: DateTime(2026, 1, 1),
    updatedAt: DateTime(2026, 1, 1, 10),
    lastReadAt: lastReadAt,
    messages: const [],
  );

  ConduitContextMenu menuOf(WidgetTester tester, Conversation conversation) {
    final tile = find.byKey(
      ValueKey<String>('drawer-chat-${conversationScopedId(conversation)}'),
    );
    return tester.widget<ConduitContextMenu>(
      find.ancestor(of: tile, matching: find.byType(ConduitContextMenu)).first,
    );
  }

  List<String> menuLabels(WidgetTester tester, Conversation conversation) => [
    for (final action in menuOf(tester, conversation).actions) action.label,
  ];

  testWidgets('only a read Open WebUI chat that is not open offers it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final read = chat('read', lastReadAt: readAt);
    final unread = chat('unread', lastReadAt: DateTime(2026, 1, 1, 9));
    final open = chat('open', lastReadAt: readAt);
    final onDevice = withChatStorageProvenance(
      chat('on-device', lastReadAt: readAt),
      ChatStorageKind.directLocal,
    );

    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        conversations: [read, unread, open, onDevice],
        activeConversation: open,
      ),
    );
    await tester.pumpAndSettle();

    expect(menuLabels(tester, read), contains(markAsUnread));
    expect(menuLabels(tester, unread), isNot(contains(markAsUnread)));
    expect(menuLabels(tester, open), isNot(contains(markAsUnread)));
    expect(menuLabels(tester, onDevice), isNot(contains(markAsUnread)));
  });

  testWidgets('a LibreChat chat offers neither it nor a server title', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final generateTitle = AppLocalizationsEn().generateTitle;
    final read = chat('read', lastReadAt: readAt);
    // Open WebUI is signed in, but this chat is not one it holds: either
    // action would send its id to Open WebUI.
    final libreChat = withChatStorageProvenance(
      chat('librechat', lastReadAt: readAt),
      ChatStorageKind.libreChat,
    );

    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        conversations: [read, libreChat],
      ),
    );
    await tester.pumpAndSettle();

    expect(menuLabels(tester, read), contains(markAsUnread));
    expect(menuLabels(tester, read), contains(generateTitle));
    expect(menuLabels(tester, libreChat), isNot(contains(markAsUnread)));
    expect(menuLabels(tester, libreChat), isNot(contains(generateTitle)));
  });

  for (final online in [true, false]) {
    testWidgets('an Open WebUI chat offers Duplicate '
        '${online ? 'online' : 'not offline'}; an on-device chat never', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final duplicate = AppLocalizationsEn().libreChatDuplicateChat;
      final server = withChatStorageProvenance(
        chat('server', lastReadAt: readAt),
        ChatStorageKind.openWebUi,
      );
      final onDevice = withChatStorageProvenance(
        chat('on-device', lastReadAt: readAt),
        ChatStorageKind.directLocal,
      );

      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          currentUser: _admin,
          conversations: [server, onDevice],
          extraOverrides: [isOnlineProvider.overrideWithValue(online)],
        ),
      );
      await tester.pumpAndSettle();

      expect(
        menuLabels(tester, server),
        online ? contains(duplicate) : isNot(contains(duplicate)),
      );
      expect(menuLabels(tester, onDevice), isNot(contains(duplicate)));
    });
  }

  testWidgets('Duplicate on an Open WebUI chat clones it on the server and '
      'opens the copy', (tester) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = withChatStorageProvenance(
      chat('server', lastReadAt: readAt),
      ChatStorageKind.openWebUi,
    );
    final api = _CloningApi()..held = Completer<void>();
    final selection = _Selection();

    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        currentUser: _admin,
        conversations: [server],
        apiService: api,
        extraOverrides: [
          conversationSelectionProvider.overrideWith(() => selection),
        ],
      ),
    );
    await tester.pumpAndSettle();

    final sidebar = ProviderScope.containerOf(
      tester.element(find.byType(ConduitContextMenu).first),
    );
    final l10n = AppLocalizationsEn();
    final duplicate = menuOf(tester, server).actions.singleWhere(
      (action) => action.label == l10n.libreChatDuplicateChat,
    );
    final duplicating = duplicate.onSelected();
    await duplicate.onSelected();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text(l10n.chatCopying), findsNothing);
    await tester.pump(const Duration(milliseconds: 1800));
    await tester.pumpAndSettle();
    expect(find.text(l10n.chatCopying), findsOne);
    await duplicate.onSelected();
    api.held!.complete();
    await tester.pumpAndSettle();
    await duplicating;

    expect(find.text(l10n.chatCopying), findsNothing);
    expect(api.cloned, ['server']);

    // There after 200 ms: nothing but the copy. After 450 ms: the sign, for as long
    // as it takes to come and go.
    for (final (taken, said) in [(200, findsNothing), (450, findsOne)]) {
      api.held = Completer<void>();
      final again = duplicate.onSelected();
      await tester.pump(Duration(milliseconds: taken));
      api.held!.complete();
      await again;
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(l10n.chatCopying), said, reason: '$taken ms');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text(l10n.chatCopying), findsNothing);
    }
    expect(selection.opened.map((chat) => chat.id), everyElement('copy-1'));
    final opened = selection.opened.first;
    expect(opened.id, 'copy-1');
    expect(chatStorageKindOf(opened), ChatStorageKind.openWebUi);
    // The menu is on a row of the sidebar, which would cover the copy.
    expect(sidebar.read(sidebarOverlayDismissRequestProvider), 3);
  });

  testWidgets('a Duplicate the server gave no answer to says that, one it '
      'refused that the copy failed', (tester) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = withChatStorageProvenance(
      chat('server', lastReadAt: readAt),
      ChatStorageKind.openWebUi,
    );
    final api = _CloningApi();
    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        currentUser: _admin,
        conversations: [server],
        apiService: api,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizationsEn();
    final duplicate = menuOf(tester, server).actions.singleWhere(
      (action) => action.label == l10n.libreChatDuplicateChat,
    );
    final refused = DioException(
      requestOptions: RequestOptions(),
      response: Response<List<int>>(
        requestOptions: RequestOptions(),
        statusCode: 400,
        data: utf8.encode('{"detail": "No copies here."}'),
      ),
    );
    keepServerSaid(refused, (raw) => serverSaidIn(raw, name: 'Harbour'));
    for (final (error, said) in [
      (
        DioException.connectionError(
          requestOptions: RequestOptions(),
          reason: 'away',
        ),
        l10n.unableToConnectServer,
      ),
      (StateError('refused'), l10n.hermesContinueInCopyFailed),
      (
        DioException(
          requestOptions: RequestOptions(),
          response: Response<void>(
            requestOptions: RequestOptions(),
            statusCode: 403,
          ),
        ),
        l10n.chatDuplicateForbidden,
      ),
      (
        refused,
        '${l10n.hermesContinueInCopyFailed}\n'
            '${l10n.answerErrorServerSays('Harbour', 'No copies here.')}',
      ),
    ]) {
      api.cloneFails = error;
      final duplicating = duplicate.onSelected();
      await tester.pumpAndSettle();
      expect(find.text(said), findsOne);
      expect(find.text(l10n.chatCopying), findsNothing);
      await tester.tap(find.text(l10n.ok));
      await tester.pumpAndSettle();
      await duplicating;
    }
  });

  for (final changed in [false, true]) {
    testWidgets('a Duplicate that failed is told to the account that asked, '
        'which is ${changed ? 'not there any more' : 'still there'}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final server = withChatStorageProvenance(
        chat('server', lastReadAt: readAt),
        ChatStorageKind.openWebUi,
      );
      final api = _CloningApi()
        ..held = Completer<void>()
        ..cloneFails = StateError('refused');
      final inCharge = ValueNotifier('harbour');
      addTearDown(inCharge.dispose);
      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          currentUser: _admin,
          conversations: [server],
          apiService: api,
          extraOverrides: [
            chatRefusalOwnerProvider.overrideWith((ref) {
              inCharge.addListener(ref.invalidateSelf);
              ref.onDispose(() => inCharge.removeListener(ref.invalidateSelf));
              return inCharge.value;
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final l10n = AppLocalizationsEn();
      final duplicating = menuOf(tester, server).actions
          .singleWhere((a) => a.label == l10n.libreChatDuplicateChat)
          .onSelected();
      await tester.pump(const Duration(milliseconds: 200));
      if (changed) inCharge.value = 'orchard';
      await tester.pump();
      expect(find.byType(ConduitContextMenu), findsWidgets);
      api.held!.complete();
      await tester.pumpAndSettle();
      expect(
        find.text(l10n.hermesContinueInCopyFailed),
        changed ? findsNothing : findsOne,
      );
      if (!changed) await tester.tap(find.text(l10n.ok));
      await tester.pumpAndSettle();
      await duplicating;
      expect(api.cloned, ['server']);
    });
  }

  testWidgets('Duplicate on the open chat while its answer is still arriving '
      'here says to wait, whatever the server has reported', (tester) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = withChatStorageProvenance(
      chat('server', lastReadAt: readAt),
      ChatStorageKind.openWebUi,
    );
    final api = _CloningApi();

    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        currentUser: _admin,
        conversations: [server],
        apiService: api,
        extraOverrides: [
          conversationSelectionProvider.overrideWith(_Selection.new),
          activeConversationProvider.overrideWith(
            () => _OpenChat(server),
          ),
          // Streaming over HTTP: no activity event has named the chat.
          isChatStreamingProvider.overrideWithValue(true),
          answeringChatIdsProvider.overrideWithValue(const <String>{}),
        ],
      ),
    );
    await tester.pumpAndSettle();

    unawaited(
      menuOf(tester, server).actions
          .singleWhere(
            (action) =>
                action.label == AppLocalizationsEn().libreChatDuplicateChat,
          )
          .onSelected(),
    );
    await tester.pumpAndSettle();

    expect(find.text(AppLocalizationsEn().chatBranchWaitForResponse), findsOne);
    expect(api.cloned, isEmpty);
  });
}

class _OpenChat extends ActiveConversationNotifier {
  _OpenChat(this._chat);

  final Conversation _chat;

  @override
  Conversation? build() => _chat;
}
