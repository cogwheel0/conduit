import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart' show AnswerTextSave;
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxKind;
import 'package:conduit_core/database/daos/server_prints.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:conduit_core/network/unanswered.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_merger.dart' show MergeOutcome;
import 'package:conduit_core/sync/pull_sync.dart'
    show PulledChatParseOffload, parsePulledChatWorker;
import 'package:conduit_core/utils/message_tree_utils.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show spokenAroundPluginDrawings;
import 'package:dio/dio.dart' show DioException;
import 'package:meta/meta.dart';

/// Why a branch operation did not happen.
enum ChatBranchFailure {
  /// Not a durable Open WebUI chat, or it has no stored copy to branch.
  unavailable,

  /// A response is still running on this chat. Branches never change under it.
  responseRunning,

  /// A message of this chat waits to be sent, and its answer with it.
  responseWaiting,

  /// The server, account or sign-in session changed mid-operation.
  ownerChanged,

  /// The chat's stored graph has no such message.
  messageNotFound,

  /// The message is not a same-role alternative of the one displayed, so its id
  /// cannot be trusted as a branch.
  notAnAlternative,

  /// A fork needs the server and the device is offline.
  offline,

  /// 403: the account may not import (and so not fork) chats.
  forkForbidden,

  /// 401: the server does not know this chat for this account any more.
  forkSourceMissing,

  /// The server's fork route is absent (an older server).
  forkUnsupported,

  /// 409: a response is still running on the server.
  forkConflict,

  /// Any other failure of the fork request or of storing its answer.
  forkFailed,
}

final class ChatBranchException implements Exception {
  const ChatBranchException(this.reason, {this.notReached = false, this.said});

  final ChatBranchFailure reason;

  /// Whether it did not happen because the server was not reached.
  final bool notReached;

  /// What the server said, where no [reason] of the app's own tells it.
  final ServerSaid? said;

  @override
  String toString() => 'ChatBranchException(${reason.name})';
}

/// The message graph of one chat: every message, not the presentation window.
///
/// Holds only ids, parents, roles, ordered children and a short text preview,
/// so it is cheap to build from a stored envelope and safe to hand across an
/// isolate. Reading it never
/// modifies the stored graph, and malformed input (a missing child, a cycle, an
/// orphan) only shortens a walk.
@immutable
final class ChatBranchGraph {
  const ChatBranchGraph._(this._nodes);

  /// Builds the graph from a chat envelope as [buildChatResponseEnvelope] (or
  /// the server) produces it: the messages of `chat.history`.
  factory ChatBranchGraph.fromEnvelope(Map<String, dynamic> envelope) {
    final chat = envelope['chat'];
    final history = chat is Map ? chat['history'] : null;
    final rawMessages = history is Map ? history['messages'] : null;
    final declared = <String, _Node>{};
    final pointingAt = <String, List<String>>{};
    if (rawMessages is Map) {
      rawMessages.forEach((key, value) {
        final id = normalizeMessageId(key);
        if (id == null || value is! Map) return;
        final parentId = normalizeMessageId(value['parentId']);
        final role = normalizeMessageId(value['role']) ?? '';
        declared[id] = (
          parentId: parentId,
          role: role,
          childrenIds: coerceMessageIdList(value['childrenIds']),
          preview: _previewOf(value['content'], question: role == 'user'),
        );
        if (parentId != null) {
          pointingAt.putIfAbsent(parentId, () => <String>[]).add(id);
        }
      });
    }

    // A child the parent does not list (a stale `childrenIds`) is still its
    // child: append it after the listed ones, in message order.
    final nodes = <String, _Node>{};
    for (final entry in declared.entries) {
      final listed = entry.value.childrenIds
          .where(declared.containsKey)
          .toList();
      final seen = listed.toSet();
      for (final childId in pointingAt[entry.key] ?? const <String>[]) {
        if (seen.add(childId)) listed.add(childId);
      }
      nodes[entry.key] = (
        parentId: entry.value.parentId,
        role: entry.value.role,
        childrenIds: List<String>.unmodifiable(listed),
        preview: entry.value.preview,
      );
    }
    return ChatBranchGraph._(Map<String, _Node>.unmodifiable(nodes));
  }

  final Map<String, _Node> _nodes;

  bool contains(String messageId) => _nodes.containsKey(messageId);

  Set<String> get messageIds => _nodes.keys.toSet();

  /// The leaf selecting [messageId] leads to: from it, always the last child.
  String? leafBelow(String messageId) => deepestLastChildId<_Node>(
    messageId,
    messagesById: _nodes,
    childrenIdsOf: (node) => node.childrenIds,
  );

  /// Ids sharing [messageId]'s parent in display order, [messageId] included.
  List<String> siblingIdsOf(String messageId) => orderedSiblingIds<_Node>(
    messageId,
    messagesById: _nodes,
    parentIdOf: (node) => node.parentId,
    childrenIdsOf: (node) => node.childrenIds,
  );

  /// Whether [candidateId] is another message answering the same parent in the
  /// same role as [displayedId]: the only thing a displayed alternative may be.
  bool isAlternativeOf(String candidateId, String displayedId) {
    if (candidateId == displayedId) return false;
    final candidate = _nodes[candidateId];
    final displayed = _nodes[displayedId];
    if (candidate == null || displayed == null) return false;
    return candidate.parentId == displayed.parentId &&
        candidate.role == displayed.role &&
        siblingIdsOf(displayedId).contains(candidateId);
  }

  /// The alternatives to [messageId] (same parent, same role, [messageId]
  /// included) in display order, or null when it is not in the graph.
  ChatBranchSiblings? siblingsOf(String messageId) {
    final displayed = _nodes[messageId];
    if (displayed == null) return null;
    final ids = [
      for (final id in siblingIdsOf(messageId))
        if (_nodes[id]!.role == displayed.role) id,
    ];
    return ChatBranchSiblings(
      messageId: messageId,
      ids: ids,
      previews: {
        for (final id in ids)
          if (_nodes[id]!.preview.isNotEmpty) id: _nodes[id]!.preview,
      },
    );
  }
}

typedef _Node = ({
  String? parentId,
  String role,
  List<String> childrenIds,
  String preview,
});

/// Longest preview kept per message: enough for a two-line subtitle, small
/// enough that a long chat's graph stays cheap to pass between isolates.
const int _previewLength = 160;
final _previewWords = RegExp('\\S{1,${_previewLength + 1}}');

/// A message's text on one line, shortened to [_previewLength]. Only plain text
/// parts count; attachments and other parts have nothing to show here.
String _previewOf(Object? content, {required bool question}) {
  String text;
  if (content is String) {
    text = content;
  } else if (content is List) {
    text = content
        .whereType<Map>()
        .where((part) => part['type'] == 'text')
        .map((part) => part['text'])
        .whereType<String>()
        .join(' ');
  } else {
    return '';
  }
  text = question ? shownQuestionText(text) : spokenAroundPluginDrawings(text);
  // Read only enough normalized text to distinguish a full preview from a
  // truncated one. Bound each match too: a single word can be megabytes long.
  final preview = StringBuffer();
  for (final match in _previewWords.allMatches(text.trim())) {
    if (preview.isNotEmpty) preview.write(' ');
    final word = match[0]!;
    final remaining = _previewLength + 1 - preview.length;
    preview.write(
      word.length > remaining ? word.substring(0, remaining) : word,
    );
    if (preview.length > _previewLength) break;
  }
  final collapsed = preview.toString();
  if (collapsed.length <= _previewLength) return collapsed;
  // Never cut a surrogate pair in half.
  final lead = collapsed.codeUnitAt(_previewLength - 1);
  final end = lead >= 0xD800 && lead <= 0xDBFF
      ? _previewLength - 1
      : _previewLength;
  return '${collapsed.substring(0, end).trimRight()}…';
}

/// The alternatives to one displayed message, identified by their real message
/// ids, in the order Open WebUI shows them.
@immutable
final class ChatBranchSiblings {
  const ChatBranchSiblings({
    required this.messageId,
    required this.ids,
    this.previews = const <String, String>{},
  });

  /// The message these are alternatives to.
  final String messageId;

  /// Same parent and role, [messageId] included.
  final List<String> ids;

  /// A short one-line excerpt of each version's text, by id. A version with no
  /// text (only attachments, say) has no entry.
  final Map<String, String> previews;

  /// [messageId]'s 0-based position among [ids].
  int get index => ids.indexOf(messageId);

  bool contains(String candidateId) => ids.contains(candidateId);
}

/// Whether the branch ending at [leafId] is to be made the active one of [chatId],
/// whose current message is [current] and which has [messageIds]. Asked under the
/// chat's lock, right before the write: nothing changes the chat in between.
typedef ChatBranchStands = bool Function({
  required String chatId,
  required String? current,
  required Set<String> messageIds,
  required String leafId,
});

/// Top-level so a worker isolate can run it.
ChatBranchGraph parseChatBranchGraphWorker(Map<String, dynamic> envelope) =>
    ChatBranchGraph.fromEnvelope(envelope);

typedef ChatBranchGraphOffload = Future<ChatBranchGraph> Function(
  Map<String, dynamic> envelope,
);

/// Fetches the chat's authoritative envelope for the account that started the
/// operation (never whoever is signed in by the time the answer arrives).
typedef ChatEnvelopeLoader = Future<Map<String, dynamic>?> Function(
  String chatId,
);

/// Sends the fork request for the account that started the operation.
typedef ChatForkRequest = Future<Map<String, dynamic>> Function(
  String chatId,
  String messageId,
);

/// Sends the clone request for the account that started the operation.
typedef ChatCloneRequest = Future<Map<String, dynamic>> Function(String chatId);

@immutable
final class ChatBranchSelection {
  const ChatBranchSelection({required this.leafId, required this.changed});

  /// The leaf now (or already) active: where the chosen branch ends.
  final String leafId;

  /// False when the chat already was on [leafId]; nothing was written.
  final bool changed;
}

@immutable
final class ChatForkOutcome {
  const ChatForkOutcome({required this.chatId});

  /// The new chat's server id, already stored locally.
  final String chatId;
}

/// Refuses a change to chat [chatId], or a copy of it, while an answer is still
/// to come: with [ChatBranchFailure.responseWaiting] while a message waits to be
/// sent, one given up on included, and with
/// [ChatBranchFailure.responseRunning] while only one is being answered, by the
/// outbox or by the host's own word ([answering]). The message that waits is
/// named first: once it was sent and answered, so was the one before it.
Future<void> refuseWithAnswerToCome(
  AppDatabase database,
  String chatId, {
  required bool Function() answering,
}) async {
  final owed = await database.outboxDao.answersOwed(chatId);
  if (owed.waits) {
    throw const ChatBranchException(ChatBranchFailure.responseWaiting);
  }
  if (owed.answering || answering()) {
    throw const ChatBranchException(ChatBranchFailure.responseRunning);
  }
}

/// Branch operations on one Open WebUI chat, bound to the owner that began
/// them.
///
/// Every read and write goes through the one database that owner captured, and
/// [ownerIsCurrent] is asked after each await and immediately before each write
/// so a server, account or session change in between aborts without touching
/// anything. The service is built per operation and holds no state.
final class ChatBranchService {
  const ChatBranchService({
    required this.database,
    required this.locks,
    required this.ownerIsCurrent,
    required this.nowEpochSeconds,
    this.graphOffload,
    this.rowsParseOffload,
    this.authoritativeLoader,
    this.responseIsRunning,
  });

  final AppDatabase database;
  final ChatLocks locks;
  final bool Function() ownerIsCurrent;
  final int Function() nowEpochSeconds;

  /// Parses a large graph off the UI isolate. Null parses inline.
  final ChatBranchGraphOffload? graphOffload;

  /// Decomposes a large server envelope off the UI isolate. Null parses inline.
  final PulledChatParseOffload? rowsParseOffload;

  /// Loads a chat whose body is not stored yet. Without one, such a chat has no
  /// graph to branch.
  final ChatEnvelopeLoader? authoritativeLoader;

  /// Whether a response is running on the chat in memory (a stream the database
  /// does not know about yet). Queued completions are found in the database.
  final bool Function(String chatId)? responseIsRunning;

  void _requireOwner() {
    if (!ownerIsCurrent()) {
      throw const ChatBranchException(ChatBranchFailure.ownerChanged);
    }
  }

  /// The complete graph of [chatId], read in one database snapshot, or null when
  /// the chat is absent or has no stored body. A chat whose body is not stored
  /// is first loaded authoritatively and merged through the database contract.
  Future<ChatBranchGraph?> readGraph(String chatId) async {
    _requireOwner();
    var graph = await _readStoredGraph(chatId);
    if (graph == null && await _needsBody(chatId)) {
      await _materialize(chatId);
      graph = await _readStoredGraph(chatId);
    }
    _requireOwner();
    return graph;
  }

  /// The complete envelope of [chatId] as stored on this device, read in one
  /// database snapshot: every message and branch, edits not yet sent, params and
  /// timestamps, never the visible window. Null when the chat is absent. A chat
  /// whose body is not stored yet is first loaded authoritatively and merged
  /// through the database contract, like [readGraph].
  Future<Map<String, dynamic>?> readEnvelope(String chatId) async {
    _requireOwner();
    var stored = await _readStoredRows(chatId);
    if (stored == null && await _needsBody(chatId)) {
      await _materialize(chatId);
      stored = await _readStoredRows(chatId);
    }
    _requireOwner();
    return stored == null
        ? null
        : buildChatResponseEnvelope(stored.chat, stored.rows);
  }

  /// Makes [messageId] the chat's active branch: its leaf becomes `currentId`.
  ///
  /// One locked unit: the owner and the running-response check, the graph read,
  /// the leaf resolution and the transactional write. A running response on the
  /// chat blocks it, and it never stops one. Where [stands] says no, nothing is
  /// written.
  Future<ChatBranchSelection> selectBranch({
    required String chatId,
    required String messageId,
    String? alternativeTo,
    ChatBranchStands? stands,
  }) async {
    _requireOwner();
    if (await _needsBody(chatId)) await _materialize(chatId);
    return locks.runExclusive(chatId, () async {
      _requireOwner();
      await requireNothingOwed(chatId);
      final graph = await _readStoredGraph(chatId);
      if (graph == null) {
        throw const ChatBranchException(ChatBranchFailure.unavailable);
      }
      if (!graph.contains(messageId)) {
        throw const ChatBranchException(ChatBranchFailure.messageNotFound);
      }
      if (alternativeTo != null &&
          !graph.isAlternativeOf(messageId, alternativeTo)) {
        throw const ChatBranchException(ChatBranchFailure.notAnAlternative);
      }
      final leafId = graph.leafBelow(messageId);
      if (leafId == null) {
        throw const ChatBranchException(ChatBranchFailure.messageNotFound);
      }
      if (stands != null) {
        final current = (await database.chatsDao.getChat(
          chatId,
        ))?.currentMessageId;
        _requireOwner();
        if (!stands(
          chatId: chatId,
          current: current,
          messageIds: graph.messageIds,
          leafId: leafId,
        )) {
          return ChatBranchSelection(leafId: current ?? leafId, changed: false);
        }
      }
      final written = await database.chatsDao.patchChatCurrentMessageWithOutbox(
        chatId,
        leafId,
        updatedAt: nowEpochSeconds(),
      );
      if (written == null) {
        throw const ChatBranchException(ChatBranchFailure.unavailable);
      }
      return ChatBranchSelection(leafId: leafId, changed: written);
    });
  }

  /// Forks [chatId] at [messageId] on the server and stores the answer.
  ///
  /// Sends [request] exactly once and never falls back to a whole-chat clone. A
  /// stopped response, a missing source and an unsupported server each surface
  /// as their own [ChatBranchFailure]. The returned envelope is the whole
  /// authoritative chat: it is stored as given (id, folder, title, params and
  /// full graph), never rebuilt from what is on screen. If the owner changed
  /// while the request was in flight nothing is stored: the fork exists on that
  /// account's server and its next sync brings it in.
  Future<ChatForkOutcome> forkAt({
    required String chatId,
    required String messageId,
    required ChatForkRequest request,
  }) async {
    _requireOwner();
    final graph = await readGraph(chatId);
    if (graph == null) {
      throw const ChatBranchException(ChatBranchFailure.unavailable);
    }
    if (!graph.contains(messageId)) {
      throw const ChatBranchException(ChatBranchFailure.messageNotFound);
    }

    return _storeCopyOf(
      chatId,
      await _askForCopy(() => request(chatId, messageId)),
    );
  }

  /// Copies the whole of [chatId] on the server (Open WebUI's Clone) and
  /// stores the copy, as [forkAt] stores a fork: sent once, the server's
  /// answer stored as given, its failures classified as a fork's.
  ///
  /// A change of the chat still on its way to the server (an `updateChat`
  /// op) refuses it as [ChatBranchFailure.offline]: the server's
  /// copy, which it clones, lacks that change.
  Future<ChatForkOutcome> cloneWhole({
    required String chatId,
    required ChatCloneRequest request,
  }) async {
    _requireOwner();
    // Under the chat's lock from the check through the server's answer, so
    // no edit here lands between them; the copy is stored under its own.
    // It is asked for once admitted: an account-wide change waited for here
    // ends before, and none starts while the lock is held.
    final copy = await locks.runExclusive(chatId, () async {
      _requireOwner();
      if (await database.outboxDao.hasUnconfirmedUpdate(chatId)) {
        final waiting = await database.outboxDao.activeForChat(
          chatId,
          domainKind: OutboxKind.updateChat,
        );
        throw ChatBranchException(
          ChatBranchFailure.offline,
          // One the server refused waits for nothing, whatever else of the
          // chat does.
          notReached: waiting.any(
            (op) => op.kind == OutboxKind.updateChat.name,
          ),
        );
      }
      _requireOwner();
      return _askForCopy(() => request(chatId));
    });
    return _storeCopyOf(chatId, copy);
  }

  /// Copies a shared chat into the account's own chats on the server (Open
  /// WebUI's Clone Chat on a `/s/{id}` page) and stores the copy, as
  /// [forkAt] stores a fork. [shareId] names no chat of this device's, so
  /// there is nothing of its own to send first.
  Future<ChatForkOutcome> cloneShared({
    required String shareId,
    required ChatCloneRequest request,
  }) async {
    _requireOwner();
    return _storeCopyOf(shareId, await _askForCopy(() => request(shareId)));
  }

  /// Sends [request], and says with its answer when it was sent: what an
  /// answer is stored by ([_storeEnvelope]) is always from before it.
  Future<_ServerRead<T>> _ask<T>(Future<T> Function() request) async {
    final generation = locks.generation;
    final readAt = database.chatsDao.beginServerRead();
    return (answer: await request(), generation: generation, readAt: readAt);
  }

  Future<_ServerRead<Map<String, dynamic>>> _askForCopy(
    Future<Map<String, dynamic>> Function() request,
  ) async {
    try {
      return await _ask(request);
    } on ChatBranchException {
      rethrow;
    } catch (error) {
      final reason = chatBranchFailureForForkError(error);
      throw ChatBranchException(
        reason,
        notReached: gotNoAnswer(error),
        said: reason == ChatBranchFailure.forkFailed ? serverSaid(error) : null,
      );
    }
  }

  Future<ChatForkOutcome> _storeCopyOf(
    String chatId,
    _ServerRead<Map<String, dynamic>> copy,
  ) async {
    _requireOwner();

    final forkId = copy.answer['id'];
    if (forkId is! String || forkId.isEmpty || forkId == chatId) {
      throw const ChatBranchException(ChatBranchFailure.forkFailed);
    }
    try {
      await _storeEnvelope(
        forkId,
        copy.answer,
        read: copy,
        staleFailure: ChatBranchFailure.forkFailed,
      );
    } on ChatBranchException {
      rethrow;
    } catch (_) {
      throw const ChatBranchException(ChatBranchFailure.forkFailed);
    }
    // Stored for the account that asked; one in charge since could not
    // open it.
    _requireOwner();
    return ChatForkOutcome(chatId: forkId);
  }

  /// The text an edit of answer [messageId] starts from: its words as
  /// stored. Null when they are split around tool calls; a missing answer
  /// is [ChatBranchFailure.messageNotFound].
  Future<String?> editableText({
    required String chatId,
    required String messageId,
  }) async {
    _requireOwner();
    if (await _needsBody(chatId)) await _materialize(chatId);
    final read = await database.chatsDao.editableAnswerTextOf(
      chatId,
      messageId,
    );
    _requireOwner();
    if (!read.found) {
      throw const ChatBranchException(ChatBranchFailure.messageNotFound);
    }
    return read.text;
  }

  /// Saves [text] as answer [messageId]'s text (Save), or as another answer
  /// to the same question under [copyId], made current (Save as Copy). One
  /// locked unit, refused while a response runs on the chat. Answers with
  /// the answer now shown, and whether anything was written.
  Future<({String messageId, bool changed})> editAnswer({
    required String chatId,
    required String messageId,
    required String text,
    String? copyId,
  }) async {
    _requireOwner();
    if (await _needsBody(chatId)) await _materialize(chatId);
    return locks.runExclusive(chatId, () async {
      _requireOwner();
      await requireNothingOwed(chatId);
      _requireOwner();
      final now = nowEpochSeconds();
      final saved = copyId == null
          ? await database.chatsDao.saveAnswerTextWithOutbox(
              chatId,
              messageId,
              text: text,
              updatedAt: now,
            )
          : await database.chatsDao.insertAnswerCopyWithOutbox(
              chatId,
              messageId,
              copyId: copyId,
              text: text,
              updatedAt: now,
            );
      return switch (saved) {
        AnswerTextSave.saved => (messageId: copyId ?? messageId, changed: true),
        AnswerTextSave.unchanged => (messageId: messageId, changed: false),
        // Text split around tool calls is edited block by block on the web;
        // a window offers no Edit for such an answer.
        AnswerTextSave.structured => throw const ChatBranchException(
          ChatBranchFailure.unavailable,
        ),
        AnswerTextSave.unavailable => throw const ChatBranchException(
          ChatBranchFailure.messageNotFound,
        ),
      };
    });
  }

  /// Puts a question with [text] and an empty answer by [model] after the
  /// chat's current message, made current, with no model asked (Open
  /// WebUI's Generate Message Pair). Refused while a response runs.
  Future<void> addMessagePair({
    required String chatId,
    required String questionId,
    required String answerId,
    required String text,
    required String model,
  }) async {
    _requireOwner();
    if (await _needsBody(chatId)) await _materialize(chatId);
    await locks.runExclusive(chatId, () async {
      _requireOwner();
      await requireNothingOwed(chatId);
      _requireOwner();
      final added = await database.chatsDao.insertMessagePairWithOutbox(
        chatId,
        questionId: questionId,
        answerId: answerId,
        text: text,
        model: model,
        updatedAt: nowEpochSeconds(),
      );
      if (!added) {
        throw const ChatBranchException(ChatBranchFailure.unavailable);
      }
    });
  }

  /// [refuseWithAnswerToCome] for [chatId].
  Future<void> requireNothingOwed(String chatId) =>
      refuseWithAnswerToCome(
        database,
        chatId,
        answering: () => responseIsRunning?.call(chatId) == true,
      );

  Future<bool> _needsBody(String chatId) async {
    final row = await database.chatsDao.getChat(chatId);
    return row != null && !row.deleted && !row.bodySynced;
  }

  Future<({ChatRow chat, List<MessageRow> rows})?> _readStoredRows(
    String chatId,
  ) async {
    final stored = await database.transaction(() async {
      final chat = await database.chatsDao.getChat(chatId);
      if (chat == null || chat.deleted || !chat.bodySynced) return null;
      final rows = await database.messagesDao.getForChat(chatId);
      return (chat: chat, rows: rows);
    });
    _requireOwner();
    return stored;
  }

  Future<ChatBranchGraph?> _readStoredGraph(String chatId) async {
    final stored = await _readStoredRows(chatId);
    if (stored == null) return null;
    final envelope = buildChatResponseEnvelope(stored.chat, stored.rows);
    final offload = graphOffload;
    final graph =
        offload != null &&
            stored.rows.length > kLocalConversationWorkerThreshold
        ? await offload(envelope)
        : ChatBranchGraph.fromEnvelope(envelope);
    _requireOwner();
    return graph;
  }

  Future<void> _materialize(String chatId) async {
    final loader = authoritativeLoader;
    if (loader == null) {
      throw const ChatBranchException(ChatBranchFailure.unavailable);
    }
    final read = await _ask(() => loader(chatId));
    final envelope = read.answer;
    _requireOwner();
    if (envelope == null || envelope['id'] != chatId) {
      throw const ChatBranchException(ChatBranchFailure.unavailable);
    }
    await _storeEnvelope(chatId, envelope, read: read);
  }

  /// Stores a server envelope through the database's three-way merge, under the
  /// chat's lock, so a local edit already queued for this chat is kept.
  ///
  /// [read] says when the envelope was asked for. An account-wide change that
  /// ended since may have deleted the chat, so a stale read is dropped with
  /// [staleFailure] instead of bringing it back. So is one of a chat deleted
  /// here since.
  Future<void> _storeEnvelope(
    String chatId,
    Map<String, dynamic> envelope, {
    required _ServerRead<Object?> read,
    ChatBranchFailure staleFailure = ChatBranchFailure.unavailable,
  }) async {
    final chat = envelope['chat'];
    final messageCount = switch (chat) {
      {'history': {'messages': final Map<dynamic, dynamic> messages}} =>
        messages.length,
      _ => 0,
    };
    final offload = rowsParseOffload;
    final (:rows, :prints) =
        offload != null && messageCount > kLocalConversationWorkerThreshold
        ? await offload(envelope)
        : parsePulledChatWorker(envelope);
    _requireOwner();

    final rawMeta = envelope['meta'];
    final meta = rawMeta is Map
        ? <String, dynamic>{
            for (final entry in rawMeta.entries)
              entry.key.toString(): entry.value,
          }
        : null;
    meta?.remove('_conduit_tasks');
    final shareId = envelope['share_id'];
    await locks.runExclusive(chatId, () async {
      _requireOwner();
      if (read.generation != locks.generation) {
        throw ChatBranchException(staleFailure);
      }
      final write = await database.transaction(() async {
        final write = await database.chatsDao.mergeServerChat(
          server: rows,
          readAt: read.readAt,
          shareId: shareId is String ? shareId : null,
          userId: envelope['user_id']?.toString(),
          meta: meta,
        );
        if (write.stored) {
          await database.messagesDao.notePulledCopy(
            chatId,
            prints,
            rowsKept: write.outcome == MergeOutcome.noRemoteChange,
          );
        }
        return write;
      });
      if (write.deletedHere) throw ChatBranchException(staleFailure);
    });
  }
}

/// A server's answer, with the lock generation and the read
/// (`ChatsDao.beginServerRead`) from before it was asked for.
typedef _ServerRead<T> = ({T answer, int generation, int readAt});

/// Classifies a failed fork request. The route answers 403 without
/// `chat.import`, 401 for a chat the account does not own, 404 for an unknown
/// message, 409 while a response runs, and is simply absent on older servers.
@visibleForTesting
ChatBranchFailure chatBranchFailureForForkError(Object error) {
  if (error is! DioException) return ChatBranchFailure.forkFailed;
  final status = error.response?.statusCode;
  switch (status) {
    case 403:
      return ChatBranchFailure.forkForbidden;
    case 401:
      return ChatBranchFailure.forkSourceMissing;
    case 409:
      return ChatBranchFailure.forkConflict;
    case 405:
      return ChatBranchFailure.forkUnsupported;
    case 404:
      return _responseDetail(error.response?.data) == 'message not found'
          ? ChatBranchFailure.messageNotFound
          : ChatBranchFailure.forkUnsupported;
    default:
      return ChatBranchFailure.forkFailed;
  }
}

String? _responseDetail(Object? data) {
  Object? decoded = data;
  if (decoded is List<int>) {
    try {
      decoded = jsonDecode(utf8.decode(decoded, allowMalformed: true));
    } on FormatException {
      return null;
    }
  } else if (decoded is String) {
    try {
      decoded = jsonDecode(decoded);
    } on FormatException {
      return decoded.toString();
    }
  }
  if (decoded is Map) {
    final detail = decoded['detail'];
    return detail is String ? detail : null;
  }
  return null;
}
