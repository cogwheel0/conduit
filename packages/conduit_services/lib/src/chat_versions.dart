import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart' as core;
import 'package:conduit_protocol/conduit_protocol.dart';

import 'composer_wire.dart';

/// Root questions have no parent whose children the transcript parser
/// can fold into versions. Use the stored graph, as the phone's pager
/// does, but keep the alternatives out of the conversation sent to models.
Future<void> includeRootQuestions(
  AppDatabase? database,
  String chatId,
  List<ChatMessageDto> messages,
) async {
  if (database == null || messages.isEmpty) return;
  final first = messages.first;
  if (first.role != 'user' ||
      first.hidden ||
      first.serverRows.isNotEmpty ||
      first.versions.isNotEmpty) {
    return;
  }
  final roots = await database.messagesDao.rootQuestionVersions(chatId);
  if (roots.length < 2) return;
  final history = <String, Map<String, dynamic>>{};
  final contents = <String, String>{};
  final timestamps = <String, int>{};
  for (final row in roots) {
    if (row.id.trim() != row.id || row.id.isEmpty) continue;
    final Object? raw;
    try {
      raw = jsonDecode(row.payload);
    } on FormatException {
      continue;
    }
    if (raw is! Map<String, dynamic> ||
        serverWrittenKindOf(row.role, raw['meta']) != null) {
      continue;
    }
    history[row.id] = raw;
    contents[row.id] = _questionContent(raw['content']);
    timestamps[row.id] = row.createdAt * 1000;
  }
  final graph = ChatBranchGraph.fromEnvelope({
    'chat': {
      'history': {'messages': history},
    },
  });
  final group = graph.siblingsOf(first.id);
  if (group == null || group.ids.length < 2) return;
  messages[0] = first.copyWith(
    siblingIds: group.ids,
    versions: [
      for (final id in group.ids)
        if (id != first.id)
          ChatMessageVersionDto(
            id: id,
            content: contents[id] ?? '',
            shownText: shownTextOf(contents[id] ?? ''),
            timestampMs: timestamps[id]!,
          ),
    ],
  );
}

String _questionContent(Object? content) {
  if (content is String) return content;
  if (content is List) {
    final buffer = StringBuffer();
    for (final part in content) {
      if (part is Map && part['type'] == 'text') {
        final text = part['text']?.toString();
        if (text != null && text.isNotEmpty) {
          buffer.write(text);
        }
      }
    }
    return buffer.toString();
  }
  return content?.toString() ?? '';
}

/// [message] and its versions, by id, in the order the server keeps them:
/// its parent's `childrenIds`, then any the parent does not list (the
/// versions, then the message, oldest first). Empty without versions, and
/// where two have the same id, as after a Direct answer written again: only
/// their place tells those apart.
List<String> siblingIdsOf(core.ChatMessage message, core.ChatMessage? parent) {
  if (message.versions.isEmpty) return const <String>[];
  final own = <String>[for (final version in message.versions) version.id];
  own.add(message.id);
  final wanted = own.toSet();
  if (wanted.length < own.length) return const <String>[];
  final ordered = <String>[];
  final children = parent?.metadata?['childrenIds'];
  if (children is List) {
    for (final child in children) {
      final id = '$child';
      if (wanted.contains(id) && !ordered.contains(id)) ordered.add(id);
    }
  }
  for (final id in own) {
    if (!ordered.contains(id)) ordered.add(id);
  }
  return ordered;
}
