import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/shared_chat.dart'
    show kChatWriteAccessMetadataKey;
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

/// How long Open WebUI may still be at a request whose connection broke, before
/// it stores the question: it asks its providers for their models first, for up
/// to 10 seconds.
const requestMayBeUnderWay = Duration(seconds: 15);

/// The waits between the looks for what became of a reply: soon, as one that
/// arrived is seen at once, then past [requestMayBeUnderWay], then for a
/// connection that takes longer to be back.
const undecidedReplyLooks = [
  Duration(seconds: 3),
  Duration(seconds: 5),
  Duration(seconds: 8),
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(minutes: 1),
];

/// Waits between two of them.
final undecidedReplyPauseProvider = Provider<Future<void> Function(Duration)>(
  (_) => Future<void>.delayed,
);

/// The sign-in's own [UndecidedReplies].
final undecidedRepliesProvider = Provider<UndecidedReplies>((ref) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  final container = ref.container;
  final replies = UndecidedReplies((along) {
    if (along.files.isNotEmpty) {
      container.read(attachedFilesProvider.notifier).addUploaded(along.files);
    }
    along.context.forEach(
      container.read(contextAttachmentsProvider.notifier).add,
    );
  });
  ref.onDispose(replies._end);
  return replies;
});

/// What went with a message out of its message box.
typedef SentAlong = ({
  List<FileUploadState> files,
  List<ChatContextAttachment> context,
});

/// The files [ids] of the message [question], as the server has them: a file of
/// this device is gone once it was sent. [states] are those the send took.
List<FileUploadState> uploadedFilesOf(
  ChatMessage question,
  List<String> ids,
  Iterable<FileUploadState> states,
) => [
  for (final id in ids)
    () {
      final sent = states.where((file) => file.fileId == id).firstOrNull;
      final named = question.files
          ?.where((file) => file['id'] == id || file['url'] == id)
          .firstOrNull;
      final inline = id.startsWith('data:');
      return FileUploadState(
        file: File('remote://${inline ? const Uuid().v4() : id}'),
        fileName: sent?.fileName ?? named?['name']?.toString() ?? '',
        fileSize: sent?.fileSize ?? 0,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: id,
        isImage: sent?.isImage ?? named?['type'] == 'image',
        base64DataUrl: sent?.base64DataUrl ?? (inline ? id : null),
        attachedFor: sent?.attachedFor,
      );
    }(),
];

/// Replies in other people's shared chats that may have arrived. Nothing of such
/// a chat is stored, so they are kept here while the app runs.
///
/// Only a copy of the chat, read from the server once the request can't be under
/// way any more, says what became of one: in it, the reply arrived; not in it, its
/// words go back to the chat's message box, and what went with them. What becomes of another reply says
/// nothing of it.
class UndecidedReplies {
  UndecidedReplies([this._putBack]);

  /// Puts what went with a reply into the message box of the chat on show.
  final void Function(SentAlong along)? _putBack;

  /// By the chat's id, each its question and the answer that says so.
  final _waiting = <String, List<List<ChatMessage>>>{};
  final _since = Expando<DateTime>();
  final _along = Expando<SentAlong>();
  final _returned = <String, List<List<ChatMessage>>>{};
  final _listeners = <void Function()>{};
  final _settled = Expando<Completer<void>>();
  final _arrived = Expando<bool>();

  /// Another sign-in has the chats: nothing here is anybody's any more.
  bool get isOver => _over;
  bool _over = false;

  /// Who waits for one of them ([settled]) waits no more.
  void _end() {
    _over = true;
    _waiting.values.expand((replies) => replies).forEach(_settle);
    _waiting.clear();
  }

  /// Told the chat of a reply that was looked for, once a copy settled it, for a
  /// host whose pages don't follow the core's.
  void Function(String chatId)? onFound;

  /// Those of chat [chatId] that a copy asked for now misses only if they did not
  /// arrive, for [settle].
  List<List<ChatMessage>> of(String chatId) => [
    for (final reply in _waiting[chatId] ?? const <List<ChatMessage>>[])
      if (clock.now().difference(_since[reply]!) >= requestMayBeUnderWay) reply,
  ];

  bool hasAny(String chatId) => _waiting.containsKey(chatId);

  /// Once [reply] waits no more, whoever read the copy that settled it.
  Future<void> settled(List<ChatMessage> reply) =>
      (_settled[reply] ??= Completer<void>()).future;

  /// Whether [reply] arrived; null while that isn't known, and for one put away.
  bool? arrived(List<ChatMessage> reply) => _arrived[reply];

  bool has(String chatId, List<ChatMessage> reply) =>
      _waiting[chatId]?.contains(reply) ?? false;

  void add(String chatId, List<ChatMessage> reply, {SentAlong? along}) {
    _since[reply] = clock.now();
    if (along != null) _along[reply] = along;
    (_waiting[chatId] ??= []).add(reply);
  }

  /// [copy], read as [response], with those behind it that it doesn't settle.
  /// [asked] are the ones it can tell of ([of], as it was asked for). Without the
  /// [response] it is one branch of the chat, and a reply can be on another. Where
  /// the account may no longer write there is no box for the words.
  Conversation settle(
    Conversation copy,
    Map<String, dynamic>? response,
    List<List<ChatMessage>> asked,
  ) {
    final waiting = _waiting[copy.id];
    if (waiting == null) return copy;
    final stored = switch (response) {
      {'chat': {'history': {'messages': final Map messages}}} => messages,
      _ => null,
    };
    final mayWrite = copy.metadata[kChatWriteAccessMetadataKey] == true;
    waiting.removeWhere((reply) {
      final id = reply.first.id;
      if ((stored?.containsKey(id) ?? false) ||
          copy.messages.any((message) => message.id == id)) {
        _settle(reply, arrived: true);
        return true;
      }
      if (stored == null || !mayWrite || !asked.contains(reply)) return false;
      (_returned[copy.id] ??= []).add(reply);
      _settle(reply, arrived: false);
      return true;
    });
    if (waiting.isEmpty) _waiting.remove(copy.id);
    return copy.copyWith(
      messages: [...copy.messages, for (final reply in waiting) ...reply],
    );
  }

  void _settle(List<ChatMessage> reply, {bool? arrived}) {
    _arrived[reply] = arrived;
    final settled = _settled[reply] ??= Completer<void>();
    if (!settled.isCompleted) settled.complete();
  }

  /// The user puts the reply [questionId] away, and its words with it.
  void drop(String chatId, String questionId) {
    final waiting = _waiting[chatId]
      ?..removeWhere((reply) {
        final goes = reply.first.id == questionId;
        if (goes) _settle(reply);
        return goes;
      });
    if (waiting?.isEmpty ?? false) _waiting.remove(chatId);
  }

  /// The words that go back to chat [chatId]'s message box, for who shows it.
  /// What went with them is put there, or given to [into], for a box elsewhere.
  List<String> takeReturned(
    String chatId, {
    void Function(SentAlong along)? into,
  }) {
    final replies = _returned.remove(chatId) ?? const [];
    for (final reply in replies) {
      if (_along[reply] case final along?) (into ?? _putBack)?.call(along);
    }
    return [
      for (final reply in replies)
        if (reply.first.content.isNotEmpty) reply.first.content,
    ];
  }

  /// Runs [take] whenever words may be there ([takeReturned]); the answer ends
  /// that.
  void Function() whenReturned(void Function() take) {
    _listeners.add(take);
    return () => _listeners.remove(take);
  }

  /// Words that [settle] gave back can go into a box now.
  void tellReturned() {
    if (_returned.isEmpty) return;
    for (final take in [..._listeners]) {
      take();
    }
  }
}
