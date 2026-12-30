part of 'sent_messages.dart';

/// A message that waits in a queue. It is kept as one that is sent: if the app
/// ends before it was, it is in the draft of its chat again, and nothing is sent by
/// itself. The queue says when it changes, goes ([SentMessages.goes]) or is taken
/// out.
final class WaitingMessage {
  WaitingMessage._();

  final _Row _row = _Row(null, const SentWords(''));

  /// What is stored beside its words.
  List<String> _items = const [];
  bool _awaitsChat = false;

  /// Whether its last write that ended failed.
  bool get failed => _failed;
  bool _failed = false;

  /// The message box still has it: once it is stored here, the stored draft is
  /// empty, in the same write.
  bool takesDraft = false;

  String get id => _row.id;

  /// Done once what was said of it so far is on the disk, or can't be.
  Future<void> get stored => _row._before ?? Future<void>.value();

  /// It is [words] now, and waits in the chat whose draft is [from], beside what
  /// [items] makes of what was stored before. [model]: the one it is for, for as
  /// long as the chat isn't stored. [written] runs once this is on the disk, or
  /// [failed].
  void keep(
    ComposerDraftContext from,
    SentWords words, {
    required Future<List<String>> Function(List<String> known) items,
    required StoredComposerModel? model,
    void Function()? written,
  }) {
    _row
      .._before ??= Future<void>.value()
      ..store = from.store
      ..words = words
      ..then((store) async {
        final bool there;
        try {
          final now = await items(_items);
          if (_row.over) return;
          there = await store.waiting(
            id,
            from.scope,
            from.chatId,
            words,
            now,
            model: model,
            takes: takesDraft,
          );
          _items = now;
        } catch (_) {
          _failed = true;
          written?.call();
          rethrow;
        }
        takesDraft = _failed = false;
        written?.call();
        if (!there) _awaitChat(store, from.chatId).ignore();
      }).ignore();
  }

  Future<void> _awaitChat(ComposerDraftStore store, String chatId) async {
    if (_awaitsChat) return;
    _awaitsChat = true;
    try {
      while (!_row.over) {
        // Before it is looked for, so that none comes in between.
        final changed = store.chatsChanged..ignore();
        if (await store.placeWaiting(id, chatId)) return;
        await changed;
      }
    } catch (_) {
      // Its storage was closed.
    } finally {
      _awaitsChat = false;
    }
  }

  /// Its queue is gone, and nobody has it: it is in the draft when that is read
  /// next.
  void leave() {
    if (_row._before == null) return;
    // What is still to be written is, first.
    _row.then((store) async {
      _row.over = true;
      store.notSent(id);
    }).ignore();
  }

  /// It was taken out of the queue.
  void drop() {
    _row.over = true;
    if (_row._before != null) {
      _row.then((store) => store.safe(id)).ignore();
    }
  }
}
