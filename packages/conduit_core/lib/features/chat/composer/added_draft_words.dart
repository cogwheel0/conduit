import 'package:riverpod/riverpod.dart';

import 'composer_draft_context.dart';

/// Words the app added below a stored draft that a window keeps the whole text
/// of. Until a window has read the draft again, a save of its own text would
/// write over them: each such save takes them along instead.
final class AddedDraftWords {
  final _added = <Object, String>{};

  /// The account's own, whichever of its sessions.
  static Object _key(ComposerDraftContext draft) => (
    draft.owner.backend,
    draft.owner.account,
    draft.owner.principal,
    draft.scope,
    draft.chatId,
  );

  void add(ComposerDraftContext draft, String words) => _added.update(
    _key(draft),
    (before) => '$before\n$words',
    ifAbsent: () => words,
  );

  /// The window has read [text], which can be from before the words were added.
  void read(ComposerDraftContext draft, String text) {
    if (_added[_key(draft)] case final words? when text.endsWith(words)) {
      take(draft);
    }
  }

  /// The words added to [draft] that no window has read yet.
  String? unread(ComposerDraftContext draft) => _added[_key(draft)];

  /// The words added to [draft] that nobody has read yet, no longer kept here.
  String? take(ComposerDraftContext draft) => _added.remove(_key(draft));
}

final addedDraftWordsProvider = Provider<AddedDraftWords>(
  (_) => AddedDraftWords(),
);
