import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../database/daos/sent_words.dart';
import '../../../utils/debug_logger.dart';
import 'composer_draft_context.dart';
import 'composer_draft_store.dart';
import 'stored_composer_item.dart';

/// The messages between the press of Send and the moment they are safe: stored
/// in their chat, or taken by their server. Meanwhile their words and files are
/// kept beside the draft they came from. If the app ends before that, they are in
/// that draft again when it is read ([ComposerDraftStore.read]); nothing is sent
/// again by itself.
///
/// This alone says when one is no longer on its way. Whoever reads a draft
/// meanwhile, once or twice, finds nothing of it.
final sentMessagesProvider = Provider<SentMessages>((ref) {
  final messages = SentMessages._(ref.container);
  ref.onDispose(() => messages._closing = true);
  return messages;
});

final class SentMessages {
  SentMessages._(this.container);

  /// The app's own, where no other shows the chat of a message.
  final ProviderContainer container;

  final _kept = <SentMessage>{};

  /// The app ends: what fails from here on was not refused.
  bool _closing = false;

  /// Keeps [text], sent from the draft at [from], and what is stored beside that
  /// draft's words. Null where drafts are not kept, as in a temporary chat. A send
  /// need not wait for it: whoever empties the message box does
  /// ([SentMessage.stored]). [plain] where the host's drafts are plain texts.
  /// Without [withItems] the message takes nothing that is attached there.
  /// [boxHasIt] says that the message box holds on to it until it is taken; with
  /// [takes] the stored draft is emptied, in the same write. [model] is the one it
  /// goes to, whatever the draft is for; undecided where that isn't known.
  SentMessage? keep(
    ComposerDraftContext from,
    String text, {
    required StoredComposerModel model,
    bool plain = false,
    bool withItems = true,
    bool boxHasIt = false,
    bool takes = false,
  }) {
    final store = from.store;
    if (store == null || from.temporary) return null;
    final message = SentMessage._(
      this,
      store,
      scope: from.scope,
      chatId: from.chatId,
      words: SentWords(text, plain: plain),
      model: model,
      withItems: withItems,
      boxHasIt: boxHasIt,
      takes: takes,
    );
    _kept.add(message);
    return message;
  }

  /// The message [messageId] of a chat is safe.
  void safe(String? messageId) => _of(messageId)?.safe().ignore();

  /// The edited message [messageId] is sent into a [session] of its own.
  void goesInto(String? messageId, String session) =>
      _of(messageId)?.goesInto(session);

  /// The message [messageId], which failed and stands in its chat, is sent once
  /// more from there: on its way again.
  SentMessage? again(String? messageId) => _of(messageId)?.._standsIn = null;

  SentMessage? _of(String? messageId) => messageId == null
      ? null
      : _kept
            .where((message) => message.messageId == messageId)
            .firstOrNull;

  /// The chat that [shownIn] had is closed, and what failed in it seen no more.
  void chatClosed(ProviderContainer shownIn) {
    for (final message in [..._kept]) {
      if (identical(message._standsIn, shownIn)) message.notSent();
    }
  }
}

final class SentMessage {
  SentMessage._(
    this._messages,
    this._store, {
    required String scope,
    required String chatId,
    required SentWords words,
    required StoredComposerModel model,
    required bool withItems,
    required this.boxHasIt,
    required bool takes,
  }) : _scope = scope,
       _chatId = chatId,
       _words = words {
    stored = _logged(
      () => _store.sending(
        _id,
        _scope,
        _chatId,
        _words,
        withItems: withItems,
        takes: takes,
        model: model,
      ),
    );
  }

  final SentMessages _messages;
  final ComposerDraftStore _store;
  final String _scope;
  final String _chatId;
  final String _id = const Uuid().v4();
  final bool boxHasIt;
  SentWords _words;
  bool _over = false;

  /// Where it stands, failed, for the user to see and send again.
  ProviderContainer? _standsIn;

  /// Done once its words are on the disk, or can't be.
  late final Future<void> stored;

  /// The message it takes the place of, in a chat where that keeps its id.
  String? _edits;

  String? get messageId => _edits ?? _words.messageId;

  /// It is the edited message [messageId], which keeps that id. The disk is told
  /// what it was: found by its id, it can be the message before the edit. It takes
  /// the place of an earlier edit of that message, which failed.
  void edits(String messageId, EditedQuestion question) {
    _messages.safe(messageId);
    _edits = messageId;
    _tell(_words.as(edit: question));
  }

  /// The edit is sent into [session], not into its chat's own.
  void goesInto(String session) {
    if (_words.edit case final edit?) _tell(_words.as(edit: edit.into(session)));
  }

  /// What will tell, after the app has ended, that it was safe all the same.
  void known({
    String? said,
    String? messageId,
    String? parentId,
    List<String>? before,
    String? startsChat,
  }) {
    _tell(
      _words.as(
        said: said,
        messageId: messageId,
        parentId: parentId,
        before: before,
        startsChat: startsChat,
      ),
    );
  }

  void _tell(SentWords words) {
    if (_over) return;
    _words = words;
    _logged(() => _store.sendingAs(_id, words)).ignore();
  }

  /// It is stored in its chat, its server has it, or its words are in a message
  /// box.
  Future<void> safe() {
    if (!_end()) return Future<void>.value();
    return _logged(() => _store.safe(_id));
  }

  /// It was refused, and who sent it has its words, also where it is [notSent].
  void refused() {
    if (_messages._closing) return;
    _end();
    _logged(() => _store.safe(_id)).ignore();
  }

  /// It failed, and is seen so in the chat that [container] shows. Its words are
  /// there meanwhile, not in the draft too. False when it is over.
  bool stands(ProviderContainer container) {
    if (_over || _messages._closing) return false;
    _standsIn = container;
    return true;
  }

  bool standsIn(ProviderContainer container) =>
      !_over && identical(_standsIn, container);

  /// Nobody has it, and it is seen nowhere: its words are in the draft when that
  /// is read next.
  void notSent() {
    if (_end()) _store.notSent(_id);
  }

  /// [notSent], and in the draft again at once.
  Future<void> putBack() async {
    notSent();
    await stored;
    if (!_messages._closing) await _store.read(_scope, _chatId);
  }

  bool _end() {
    _standsIn = null;
    _messages._kept.remove(this);
    if (_over) return false;
    return _over = true;
  }

  static Future<void> _logged(Future<void> Function() write) async {
    try {
      await write();
    } catch (error) {
      // Its account's storage closes, or the disk is full: the message goes out
      // all the same.
      DebugLogger.warning(
        'sent-words-not-kept',
        scope: 'chat/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
}
