import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../../support/shared_link_bench.dart';

/// What reads the chat on screen as one of the account's own, with a shared
/// chat there instead.
void main() {
  late SharedLinkBench bench;
  setUp(() async => bench = await SharedLinkBench.start());

  // Each reads the open chat as the account's own. A share of the account's
  // own chat is the harder one: its owner is the reader.
  final own = <String, FutureOr<void> Function(Conversation chat)>{
    'message box: read-only': (_) =>
        check(bench.container.read(activeConversationReadOnlyProvider))
            .isTrue(),
    'sync: nothing stored, nothing asked': (_) async {
      check(await bench.stored()).equals(0);
      check(bench.askedOfChats)
          .deepEquals(['GET $sharedLinkHome/api/v1/chats/share/share-1']);
    },
    'opened again: from what was read': (chat) async {
      check(
        await bench.container.read(loadConversationProvider(chat.id).future),
      ).identicalTo(chat);
      check(bench.askedOfChats.length).equals(1);
    },
    'unread: no read mark': (chat) async {
      check(await markConversationRead(bench.container, chat.id)).isTrue();
      check(await bench.stored()).equals(0);
      check(bench.socket.sent).isEmpty();
    },
    'live updates: not followed': (_) => check(bench.socket.followed).isEmpty(),
    'notifications: not a chat on screen': (chat) {
      bench.container.read(shownChatsProvider.notifier).show('page', chat.id);
      check(bench.container.read(shownChatsProvider)).isEmpty();
      check(bench.container.read(activeViewProvider).chatId).isNull();
    },
    'drafts: none kept': (_) {
      final draft = bench.container.read(composerDraftContextProvider);
      check(draft.scope).equals('readonly');
      check(draft.store).isNull();
    },
    'menu: nothing offered': (chat) async {
      await bench.container.read(
        openWebUiChatActionAllowedProvider('export').future,
      );
      await bench.container.read(openWebUiChatImportAllowedProvider.future);
      final menu = chatMenuAvailability(bench.container, chat);
      check([
        menu.share, menu.duplicate, menu.move, menu.markUnread, //
        menu.generateTitle, menu.tags, menu.export,
      ]).deepEquals(List.filled(7, false));
      check(chatBranchControlsFor(bench.container, chat)).isFalse();
      check(bench.container.read(chatExportAvailableProvider)).isFalse();
    },
    'temporary: no temporary chat, so no Save Chat': (chat) {
      check(isUnstoredChat(chat)).isFalse();
      check(openChatIsTemporary(bench.container.read)).isFalse();
    },
    'model: the one selected stays': (chat) {
      check(chatOwnsSelection(bench.container.read)).isFalse();
      check(bench.container.read(selectedModelProvider))
          .equals(sharedLinkModel);
    },
    'queue and sending: refused, nothing leaves': (_) async {
      await check(durableSend(bench.container, 'Hello', null)).throws<Object>();
      check(await bench.stored()).equals(0);
      check(bench.askedOfChats.length).equals(1);
      check(bench.container.read(chatMessagesProvider).map((m) => m.id))
          .deepEquals(['q1', 'a1']);
    },
    'account change: it closes': (chat) => check(
      accountChangeEndsChat(AccountChange.openWebUiSession, chatOwnerOf(chat)),
    ).isTrue(),
    'folder, pin: none': (chat) {
      check(chat.folderId).isNull();
      check(chat.pinned).isFalse();
    },
  };
  for (final (who, owner) in [('another person', 'avery'), ('me', 'riley')]) {
    for (final MapEntry(key: what, value: holds) in own.entries) {
      test('shared by $who, $what', () async {
        bench.server.share = (status: 200, body: sharedChat(owner: owner));
        final read = await readSharedChatLink(bench.container, sharedLink);
        bench.container
            .read(activeConversationProvider.notifier)
            .set(read.conversation);
        await pumpEventQueue();
        await holds(bench.shown!);
      });
    }
  }
}
