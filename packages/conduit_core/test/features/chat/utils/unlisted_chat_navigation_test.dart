import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, annotateConversationStorage;
import 'package:conduit_core/features/chat/utils/unlisted_chat_navigation.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/unlisted_chat.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show chatStorageKindOf;
import 'package:test/test.dart';

/// Where a sub-agent's chat opens from, and where its page goes back to.
/// Every chat is invented.
void main() {
  final epoch = DateTime.utc(2026, 12, 1);
  Conversation chat(String id, {Map<String, dynamic> metadata = const {}}) =>
      Conversation(
        id: id,
        title: id,
        createdAt: epoch,
        updatedAt: epoch,
        metadata: metadata,
      );

  test('a report opens its sub-agent chat from Open WebUI, by its title', () {
    final summary = subAgentChatToOpen('chat-sub-1', title: 'Tide pool facts');
    check(summary.id).equals('chat-sub-1');
    check(summary.title).equals('Tide pool facts');
    check(chatStorageKindOf(summary)).equals(ChatStorageKind.openWebUi);
  });

  test('back from it opens the chat it was started from', () {
    final lead = chat('chat-lead', metadata: {'pinned-here': true});
    final sub = chat(
      'chat-sub-1',
      metadata: {
        kUnlistedChatMetadataKey: true,
        kUnlistedChatParentMetadataKey: 'chat-lead',
      },
    );
    // The listed copy, so the selection reads it as the chat it was.
    check(unlistedChatParentToOpen(sub, [chat('chat-other'), lead]))
        .identicalTo(lead);
    // Not listed (an archived lead, say): opened by its id from Open WebUI.
    final byId = unlistedChatParentToOpen(sub, const [])!;
    check(byId.id).equals('chat-lead');
    check(chatStorageKindOf(byId)).equals(ChatStorageKind.openWebUi);
    // An on-device chat under the same raw id is another chat: Back goes to
    // Open WebUI's, by its id.
    final onDevice = annotateConversationStorage(
      chat('chat-lead'),
      ChatStorageKind.directLocal,
    );
    final past = unlistedChatParentToOpen(sub, [onDevice])!;
    check(past).not((it) => it.identicalTo(onDevice));
    check(chatStorageKindOf(past)).equals(ChatStorageKind.openWebUi);
    final listedLead = annotateConversationStorage(
      lead,
      ChatStorageKind.openWebUi,
    );
    check(unlistedChatParentToOpen(sub, [onDevice, listedLead]))
        .identicalTo(listedLead);
    // Any other chat, and an unlisted one naming no parent, have no such back.
    check(unlistedChatParentToOpen(lead, [lead])).isNull();
    check(
      unlistedChatParentToOpen(
        chat('chat-sub-2', metadata: {kUnlistedChatMetadataKey: true}),
        [lead],
      ),
    ).isNull();
  });
}
