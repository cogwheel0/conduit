import 'dart:async';

import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../database/daos/sent_words.dart';
import '../../../services/share_staging_cleanup.dart';
import '../../../services/stored_file_names.dart';
import '../../../utils/debug_logger.dart';
import 'composer_draft_context.dart';
import 'composer_draft_store.dart';
import 'stored_composer_item.dart';

part 'waiting_messages.dart';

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
  /// [boxTakesBack] says that the message box shows it again where it fails and
  /// can't be sent again from its chat; with
  /// [takes] the stored draft is emptied, in the same write. [model] is the one it
  /// goes to, whatever the draft is for; undecided where that isn't known.
  /// [picked] is what was picked in a plain [text] ([StoredPicks]).
  SentMessage? keep(
    ComposerDraftContext from,
    String text, {
    required StoredComposerModel model,
    bool plain = false,
    bool withItems = true,
    bool boxTakesBack = false,
    bool takes = false,
    String? picked,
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
      boxTakesBack: boxTakesBack,
      takes: takes,
      picked: picked,
    );
    _kept.add(message);
    return message;
  }

  /// One message is to wait in a queue ([WaitingMessage.keep]).
  WaitingMessage waiting() => WaitingMessage._();

  /// [waiting] go out of their queue as one message. Until it has let go of them
  /// ([SentMessage.outOfQueue]) they wait on where that fails.
  SentMessage goes(List<WaitingMessage> waiting) {
    final message = SentMessage._waited(this, [
      for (final one in waiting) one._row,
    ]);
    _kept.add(message);
    return message;
  }

  /// The message [messageId] of a chat is safe.
  void safe(String? messageId) => of(messageId)?.safe().ignore();

  /// The message [messageId], which failed and stands in its chat, is sent once
  /// more from there: on its way again.
  SentMessage? again(String? messageId) => of(messageId)?.._standsIn = null;

  /// What is kept of the message [messageId] now. An edit has that id too, once it
  /// goes out: who sends one holds on to its own.
  SentMessage? of(String? messageId) => messageId == null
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

/// A message as it is kept on the disk.
final class _Row {
  _Row(this.store, this.words);

  final String id = const Uuid().v4();
  ComposerDraftStore? store;
  SentWords words;
  bool over = false;

  /// Its writes that are not done yet, where it waited: later ones come after.
  Future<void>? _before;

  /// Runs [write] on the disk; what fails there is logged, and never stops the
  /// message.
  Future<void> then(Future<void> Function(ComposerDraftStore store) write) {
    final before = _before;
    Future<void> run() => _logged(() async => write(store!));
    if (before == null) return run();
    return _before = before.then((_) => run());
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

/// One press of Send in a message box. It has a record of its words, which nobody
/// else's send takes: the press goes along with its own send ([during]), and that
/// takes the record once ([take]).
final class PressedMessage {
  PressedMessage(this.record);

  static const _key = #pressedMessage;

  /// Null where its chat keeps no drafts.
  final SentMessage? record;

  /// Whether its send has the record, and says what becomes of it.
  bool get taken => _taken;
  bool _taken = false;

  Future<T> during<T>(Future<T> Function() send) =>
      runZoned(send, zoneValues: {_key: this});

  /// The record of the press that the send running now was made with.
  static SentMessage? take() {
    final pressed = Zone.current[_key];
    if (pressed is! PressedMessage || pressed._taken) return null;
    pressed._taken = true;
    return pressed.record?.._pressed = true;
  }
}

final class SentMessage {
  SentMessage._(
    this._messages,
    ComposerDraftStore store, {
    required String scope,
    required String chatId,
    required SentWords words,
    required StoredComposerModel model,
    required bool withItems,
    required this.boxTakesBack,
    required bool takes,
    required String? picked,
  }) : _rows = [_Row(store, words)],
       waited = false {
    final row = _rows.single;
    stored = row.then(
      (store) => store.sending(
        row.id,
        scope,
        chatId,
        words,
        withItems: withItems,
        takes: takes,
        picked: picked,
        model: model,
      ),
    );
    _readAgain = () => store.read(scope, chatId);
  }

  SentMessage._waited(this._messages, this._rows)
    : boxTakesBack = false,
      waited = true,
      _inQueue = true {
    stored = Future.wait([for (final row in _rows) ?row._before]);
  }

  final SentMessages _messages;

  /// One, or those that waited and go out together.
  final List<_Row> _rows;
  final bool boxTakesBack;

  /// Its message box has the words, and puts them back ([backToDraft]).
  bool get fromPress => _pressed;
  bool _pressed = false;

  /// True once it is safe, false once its words go back to the draft. Not done
  /// while neither is known: it is on its way, or stands in its chat, failed.
  Future<bool> get whenSafe => _safe.future;
  final _safe = Completer<bool>();
  Future<void> Function()? _readAgain;
  bool _over = false;

  /// Whether the queue it waited in has it still.
  bool _inQueue = false;

  /// Whether it waited in a queue: that doesn't say what becomes of one that
  /// fails, but holds on to it until it is [outOfQueue].
  final bool waited;

  /// Where it stands, failed, for the user to see and send again.
  ProviderContainer? _standsIn;

  /// Done once its words are on the disk, or can't be.
  late final Future<void> stored;

  /// The message it takes the place of, in a chat where that keeps its id.
  String? _edits;

  String? get messageId => _edits ?? _rows.first.words.messageId;

  /// Whether its queue is gone while it was on its way: nobody else has it then.
  bool _queueClosed = false;

  /// Its queue lets go of it: from now on it is as any other that is sent.
  void outOfQueue() => _inQueue = _queueClosed = false;

  /// Its queue is gone with its chat. Unless it is safe yet, it is in the draft
  /// again when that is read next.
  void queueClosed() {
    if (!_inQueue) return;
    _inQueue = false;
    _queueClosed = true;
    if (_over) _letBack();
  }

  /// Whether it is an edit that went out.
  bool get isEdit => _edits != null;

  /// The disk knows where it goes ([goesOut], [goesInto]).
  Future<void> told = Future<void>.value();

  /// It has what [write] writes beside its words, which no draft had. It doesn't go
  /// out before that is on the disk, or can't be.
  void holds(
    Future<List<String>> Function(void Function(String kept) begins) write,
  ) {
    _items = _Row._logged(
      () => storeKeptFiles((begins) async {
        final held = await write(begins);
        if (held.isEmpty) return;
        _files.addAll(held.expand(StoredComposerItem.fileNames));
        await Future.wait([
          for (final row in _rows)
            row.then((store) => store.sendingWith(row.id, held)),
        ]);
      }),
    );
  }

  /// The files written for it alone.
  final _files = <String>{};

  Future<void> _items = Future<void>.value();

  /// It goes to Hermes as the edited message [messageId], which keeps that id, and
  /// nobody gives it up any more. An earlier edit of that message, which failed, is
  /// over with that. [place] is null where it goes into a session still to be made
  /// ([goesInto]).
  void goesOut(String messageId, EditPlace? place) {
    final earlier = _messages.of(messageId);
    if (!identical(earlier, this)) earlier?.safe().ignore();
    _edits = messageId;
    _acceptedIn.clear();
    told = Future.wait([_tell((words) => words.at(place)), _items]);
  }

  /// An edit goes into a session made for it.
  void goesInto(EditPlace place) {
    if (isEdit) told = _tell((words) => words.at(place));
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
      (words) => words.as(
        said: said,
        messageId: messageId,
        parentId: parentId,
        before: before,
        startsChat: startsChat,
      ),
    ).ignore();
  }

  Future<void> _tell(SentWords Function(SentWords words) more) async {
    if (!_over) await _write(more);
  }

  Future<void> _write(SentWords Function(SentWords words) more) async {
    await Future.wait([
      for (final row in _rows)
        () {
          final words = row.words = more(row.words);
          return row.then((store) => store.sendingAs(row.id, words));
        }(),
    ]);
  }

  Future<void> _drop() async {
    for (final row in _rows) {
      row.over = true;
    }
    await Future.wait([
      for (final row in _rows) row.then((store) => store.safe(row.id)),
    ]);
    await _items;
    if (_files.isEmpty) return;
    // Those that something stored still names stay.
    await sweepStagedFiles(
      named: _files,
      runBegan: DateTime.fromMillisecondsSinceEpoch(0),
      storedNames: () => _messages.container.read(storedFileNamesProvider)(),
    );
  }

  /// It is stored in its chat, its server has it, or its words are in a message
  /// box. Done once nothing of it is kept any more.
  Future<void> safe() {
    if (!_end(safe: true)) return _dropped;
    return _dropped = _drop();
  }

  Future<void> _dropped = Future<void>.value();

  /// Its server has it, by [run]. An edit in Hermes is kept until its [answered] all
  /// the same: a turn that fails there can end without the question in its history.
  void accepted(Object run) {
    _acceptedIn.add(run);
    isEdit ? isOpen = true : safe().ignore();
  }

  final _acceptedIn = <Object>{};

  /// The [run] ended without an error. Its server answered it, if it was [accepted] in
  /// that one: one that is sent again can be stopped before.
  void answered(Object run) {
    if (_acceptedIn.contains(run)) safe().ignore();
  }

  /// It was refused, and who sent it has its words, also where it is [notSent].
  void refused() {
    if (_messages._closing) return;
    if (_queueClosed) return notSent();
    _end();
    if (!_inQueue) _drop().ignore();
  }

  /// The draft it was written in takes its words again, and drops what is kept of it
  /// under these ids as it stores them. It is kept until then: the app may end.
  Set<String> backToDraft() {
    _end();
    return {for (final row in _rows) row.id};
  }

  /// It failed, and is seen so in the chat that [container] shows. Its words are
  /// there meanwhile, not in the draft too. False when it is over.
  bool stands(ProviderContainer container) {
    if (_over || _messages._closing) return false;
    if (_inQueue) {
      _end();
      return false;
    }
    _standsIn = container;
    return true;
  }

  bool standsIn(ProviderContainer container) =>
      !_over && identical(_standsIn, container);

  /// Nobody has it, and it is seen nowhere: its words are in the draft when that
  /// is read next.
  void notSent() {
    // Its server has an edit whose session nobody learned of: no history can say so
    // later.
    if (_acceptedIn.isNotEmpty && _rows.every((row) => row.words.edit == null)) {
      safe().ignore();
      return;
    }
    if (!_end() || _inQueue) return;
    _letBack();
  }

  void _letBack() {
    for (final row in _rows) {
      // What is still to be written is, first.
      row.then((store) async => store.notSent(row.id)).ignore();
    }
  }

  /// Its server's own history shows that it never got it: its words are in the draft
  /// at once, as any that were not sent.
  Future<void> neverTaken() async {
    _acceptedIn.clear();
    await _write((words) => words.at(null));
    notSent();
    if (!_messages._closing) await _readAgain?.call();
  }

  /// Nobody knows yet whether Hermes has it, or keeps it: its history will say.
  bool isOpen = false;

  /// [notSent], and in the draft again at once.
  Future<void> putBack() async {
    notSent();
    await stored;
    if (!_messages._closing) await _readAgain?.call();
  }

  bool _end({bool safe = false}) {
    _standsIn = null;
    _messages._kept.remove(this);
    if (_over) return false;
    _safe.complete(safe);
    return _over = true;
  }
}
