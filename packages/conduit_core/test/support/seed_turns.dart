import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart' show Value;

/// The `blobMeta` of a chat the server keeps with a history.
final String kStoredHistory = jsonEncode({
  'blobHadHistory': true,
  'historyHadMessages': true,
  'historyHadCurrentId': true,
});

/// Stores in chat [chatId] a question, its answer [answerId], still streaming,
/// and a question sent after it.
Future<void> seedFollowedAnswer(
  AppDatabase db,
  String chatId,
  String answerId,
) async {
  final turns = [
    ('first-question', null, 'Sow the basil?'),
    (answerId, 'first-question', ''),
    ('second-question', answerId, 'And the mint?'),
  ];
  for (final (index, (id, parent, words)) in turns.indexed) {
    final role = words.isEmpty ? 'assistant' : 'user';
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: id,
            chatId: chatId,
            parentId: Value(parent),
            role: role,
            content: words,
            createdAt: index,
            orderIndex: index,
            payload: jsonEncode({
              'id': id,
              'parentId': parent,
              'role': role,
              'content': words,
              if (words.isEmpty) 'isStreaming': true,
            }),
          ),
        );
  }
}
