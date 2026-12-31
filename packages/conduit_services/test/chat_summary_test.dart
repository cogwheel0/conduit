@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/providers/app_providers.dart'
    show withChatStorageProvenance;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A chat as the windows list and open it: another user's chat, reached
/// through a folder shared with this account, is read-only, as the core
/// decides it for a phone (issue #710).
void main() {
  Conversation chat({String? owner}) => Conversation(
    id: 'chat-1',
    title: 'Trip plans',
    createdAt: DateTime.utc(2026, 11, 1),
    updatedAt: DateTime.utc(2026, 11, 2),
    userId: owner,
  );

  final fixture = jsonDecode(
    File('../conduit_core/test/fixtures/chat_summaries.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final row
      in (fixture['summaries'] as List).cast<Map<String, dynamic>>()) {
    test(row['case'] as String, () {
      final base = chat(owner: row['owner'] as String?);
      final offset = row['readOffset'] as int?;
      final stored = base.copyWith(
        lastReadAt: offset == null
            ? null
            : base.updatedAt.add(Duration(seconds: offset)),
        pinned: row['pinned'] == true,
        archived: row['archived'] == true,
        shareId: row['shared'] == true ? 'link' : null,
      );
      final summary = chatSummaryOf(
        row['device'] == true
            ? withChatStorageProvenance(stored, ChatStorageKind.directLocal)
            : stored,
        currentUserId: row['loading'] == true ? null : 'self',
        generating: row['answering'] == true,
        awaitingApproval: row['approval'] == true,
      );
      expect([
        for (final entry in summary.toJson().entries)
          if (entry.value == true) entry.key,
      ], unorderedEquals(row['flags'] as List));
    });
  }

  group('a folder shared with the account', () {
    test('says whose it is and whether chats may be put in it', () {
      final shared = folderSummaryOf(
        const Folder(
          id: 'folder-1',
          name: 'Trip planning',
          shared: true,
          ownerName: 'Riley Example',
          permission: 'read',
        ),
      );
      expect(shared.shared, isTrue);
      expect(shared.ownerName, 'Riley Example');
      expect(shared.canWrite, isFalse);

      final writable = folderSummaryOf(
        const Folder(
          id: 'folder-2',
          name: 'Team notes',
          shared: true,
          permission: 'write',
        ),
      );
      expect(writable.canWrite, isTrue);

      final own = folderSummaryOf(
        const Folder(id: 'folder-3', name: 'Mine', isExpanded: true),
      );
      expect((own.shared, own.canWrite, own.expanded), (false, true, true));
    });

    test('lists its chats in it, another user\'s read-only', () {
      final chats = folderChatSummaries(
        <Conversation>[
          // The server's shared-chats route does not always name the folder.
          chat(owner: 'user-b'),
          Conversation(
            id: 'chat-2',
            title: 'Mine, in their folder',
            createdAt: DateTime.utc(2026, 11, 1),
            updatedAt: DateTime.utc(2026, 11, 3),
            folderId: 'folder-1',
            userId: 'user-a',
          ),
        ],
        folderId: 'folder-1',
        summarize: (chat) => chatSummaryOf(chat, currentUserId: 'user-a'),
      );
      expect(chats.map((c) => (c.id, c.folderId, c.readOnly)), [
        ('chat-1', 'folder-1', true),
        ('chat-2', 'folder-1', false),
      ]);
      // Nobody said what may be done with them.
      expect(chats.map((c) => c.menu).toSet(), {const ChatMenuAbilities()});
    });
  });

  test('a chat whose rule cannot be read offers nothing, Delete included', () {
    final gone = ProviderContainer()..dispose();
    final menu = chatMenuAbilitiesOf(gone, chat());
    expect(menu.toJson().values, everyElement(isFalse));
  });

  group('answerModelNameOf', () {
    ChatMessage answer(Map<String, dynamic>? metadata) => ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'Basil and thyme.',
      timestamp: DateTime.utc(2026, 11, 2),
      model: 'hermes:agent:desktop:7f3a9c',
      metadata: metadata,
    );

    test('the name the answer kept, for a window to fall back to', () {
      expect(
        answerModelNameOf(
          answer(<String, dynamic>{'modelName': ' Demo Model Large '}),
        ),
        'Demo Model Large',
      );
      expect(
        answerModelNameOf(
          answer(<String, dynamic>{'model_name': 'Demo Model Large'}),
        ),
        'Demo Model Large',
      );
    });

    test('none when it kept none', () {
      expect(answerModelNameOf(answer(null)), isNull);
      expect(
        answerModelNameOf(answer(<String, dynamic>{'modelName': '  '})),
        isNull,
      );
    });
  });

  group('siblingIdsOf', () {
    ChatMessage message(
      String id, {
      List<String> versions = const <String>[],
      Map<String, dynamic>? metadata,
    }) => ChatMessage(
      id: id,
      role: 'assistant',
      content: id,
      timestamp: DateTime.utc(2026, 11, 2),
      metadata: metadata,
      versions: <ChatMessageVersion>[
        for (final version in versions)
          ChatMessageVersion(
            id: version,
            content: version,
            timestamp: DateTime.utc(2026, 11, 2),
          ),
      ],
    );

    test('none without versions', () {
      expect(siblingIdsOf(message('a2'), null), isEmpty);
    });

    test("in the parent's order, wherever the shown one stands", () {
      final parent = ChatMessage(
        id: 'q1',
        role: 'user',
        content: 'Which liner?',
        timestamp: DateTime.utc(2026, 11, 2),
        metadata: <String, dynamic>{
          'childrenIds': <String>['a1', 'a2', 'a3'],
        },
      );
      expect(
        siblingIdsOf(message('a2', versions: <String>['a1', 'a3']), parent),
        <String>['a1', 'a2', 'a3'],
      );
    });

    test('none where an answer kept its id as it was written again: by id its '
        'versions are not to be told apart', () {
      for (final (id, versions) in [
        ('b1', ['a1', 'a1']),
        ('b1', ['a1', 'b1']),
        ('a1', ['a1', 'a1']),
      ]) {
        expect(siblingIdsOf(message(id, versions: versions), null), isEmpty);
      }
    });

    test('versions then the shown one when the parent does not say', () {
      expect(
        siblingIdsOf(message('a2', versions: <String>['a1']), null),
        <String>['a1', 'a2'],
      );
    });
  });
}
