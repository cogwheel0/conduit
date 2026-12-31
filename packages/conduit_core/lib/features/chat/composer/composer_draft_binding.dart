import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

import '../providers/undecided_replies.dart';
import 'composer_draft_context.dart';
import 'composer_draft_store.dart'
    show
        ComposerDraftStore,
        CoveredDraft,
        coverDraft,
        draftHolds,
        draftSays,
        draftWithAbove,
        draftWithMessages,
        draftWithWords,
        joinDrafts,
        takeDraftOut,
        uncoverDraft;
import 'sent_messages.dart' show PressedMessage;

/// An editor owns the rendering and serialization of mentions. The binding
/// compares its opaque snapshots and decides which changes may be applied.
abstract interface class ComposerDraftInput {
  String snapshotDraft();
  bool restoreDraft(String snapshot);
  void replacePlainText(String text);
  void addListener(void Function() listener);
  void removeListener(void Function() listener);
}

/// One chat's draft, as a temporary chat or an ordinary one, in one store.
/// The input shows [shown] of the one it is bound to, and the row holds
/// [content], worked out as it is written ([ComposerDraftBinding._write]).
class _Draft {
  _Draft(this.context) : read = context.temporary;

  ComposerDraftContext context;
  String shown = '';

  /// What is under [shown]: it is back once that is sent or emptied.
  CoveredDraft? under;

  /// Whether what the row held is in here. A temporary chat has no row.
  bool read;

  /// Whether there is anything to show again without reading the row.
  late bool known = read;

  /// Whether [shown] is a text the app put in, not edited since.
  bool putIn = false;

  /// The last text the app put in, and what the input showed with it.
  ({String text, String shown})? lastPutIn;

  /// Whether [shown] went out, though the input still has it.
  bool sent = false;

  /// Where [shown] was sent from, while it goes along into the chat that its
  /// send makes.
  ComposerDraftContext? sentFrom;

  /// How often [shown] was edited: the same words typed again are another
  /// draft than the one that was sent.
  int edits = 0;

  /// The send the input was emptied for, while its answer is awaited: a
  /// refused one brings its words back over [under], which waits for that.
  int? emptiedFor;

  /// [shown] without the words of a post that is out, and whether they were
  /// taken out or written over here since: what begins with them after that
  /// was typed anew.
  String Function(String snapshot)? withoutPost;
  bool postRewritten = false;
  String? queued;

  /// Whether its last write failed: the row does not hold [content].
  bool unsaved = false;

  /// What the row held when this draft last read or wrote it; null while that is
  /// not known. Another box can have written it since.
  String? row;

  /// Its [text] was taken out of the row.
  void rowCleared(String text) {
    if (row case final held?) row = takeDraftOut(held, text) ?? held;
  }

  /// The draft that the [text] shown here moved to, and the last write before
  /// that. It stays here too until a later write has stored it there, or until
  /// it was sent or removed there.
  ({_Draft to, int after, String text})? moved;

  String get content => sent ? under?.draft ?? '' : coverDraft(shown, under);

  /// Puts [text] over what is here. Two drafts under it are joined, the
  /// older one first; a text that was put in gives way, and what was recorded
  /// for it goes with [text]. So does what was recorded since [since], for a
  /// text that comes from another draft.
  void cover(String text, {required bool putIn, DateTime? since}) {
    settle();
    final joins = shown.isNotEmpty && !this.putIn;
    final draft = joins ? joinDrafts(under?.draft, shown) : under?.draft;
    under = putIn || draft != null
        ? (
            draft: draft,
            since: (joins ? null : under?.since) ?? since ?? clock.now(),
          )
        : null;
    shown = text;
    this.putIn = putIn;
    known = true;
  }

  /// The messages whose words are in it again, kept until it is stored.
  final instead = <String>{};

  /// Takes the text over the draft away.
  void uncover() {
    shown = under?.draft ?? '';
    under = null;
    emptiedFor = null;
    putIn = sent = false;
  }

  /// Without a text left over it, the draft under it is the one to show.
  void settle() {
    if (sent || shown.isEmpty) uncover();
  }

  /// Puts [texts] behind the words here, with what the [row] holds if that was
  /// not read yet, or stored by another box since this could not be.
  void append(String row, List<String> texts) {
    final known = unsaved ? this.row : null;
    known == null || row == known ? take(row) : join(row);
    settle();
    shown = draftWithMessages(shown, texts);
    edits += 1;
    this.known = true;
    putIn = false;
  }

  _Draft copy() => _Draft(context)
    ..shown = shown
    ..under = under
    ..read = read
    ..putIn = putIn
    ..unsaved = unsaved
    ..row = row
    ..sent = sent;

  /// What the row held, under whatever came before it was read.
  void take(String row) {
    if (read) return;
    read = known = true;
    if (row.isEmpty) return;
    final (shown: top, :covered) = uncoverDraft(row);
    if (content.isEmpty && !sent) {
      shown = top;
      under = covered;
    } else {
      final draft = joinDrafts(joinDrafts(covered?.draft, top), under?.draft);
      if (draft != null) {
        under = (draft: draft, since: under?.since ?? clock.now());
      }
    }
  }

  /// What another box stored in the [row] since this could not be written goes
  /// under it, but for words that are in both.
  void join(String row) {
    final (shown: top, :covered) = uncoverDraft(row);
    bool there(String words) =>
        draftHolds(top, words) || draftHolds(covered?.draft, words);
    if (under case (:final draft?, :final since) when there(draft)) {
      under = (draft: null, since: since);
    }
    if (!sent && under?.draft == null && there(shown)) {
      shown = '';
      under = null;
    }
    read = false;
    take(row);
  }
}

final messageBoxesProvider = Provider((ref) {
  final boxes = MessageBoxes();
  // By the container: nothing watches this provider, whose own would pause.
  final replies = ref.container.listen(undecidedRepliesProvider, (_, replies) {
    boxes
      .._endReturns?.call()
      .._replies = replies
      .._endReturns = replies.whenReturned(boxes._takeReturned);
  }, fireImmediately: true);
  ref.onDispose(replies.close);
  return boxes;
});

/// The message boxes there are, each while its composer is.
class MessageBoxes {
  final _bindings = <ComposerDraftBinding>{};
  final _whenEmpty = <void Function()>{};

  /// What boxes that are gone held in the demo: its pages can be left for a sign-in,
  /// and are there again after one that was given up. The key names which demo.
  final _ofDemo = <(ComposerDraftKey, bool temporary), String>{};

  void _leftInDemo(Iterable<_Draft> drafts) {
    for (final draft in drafts) {
      if (!isDemoDraftOwner(draft.context.owner)) continue;
      _ofDemo.removeWhere((left, _) => left.$1.owner != draft.context.owner);
      final key = (composerDraftKey(draft.context), draft.context.temporary);
      draft.content.isEmpty
          ? _ofDemo.remove(key)
          : _ofDemo[key] = draft.content;
    }
  }

  /// Whose words can go back into a box.
  UndecidedReplies? _replies;
  void Function()? _endReturns;

  void _takeReturned() {
    for (final binding in _bindings) {
      binding._takeReturned();
    }
  }

  /// Whether a new chat is begun in one: words are in it, or it listens.
  bool get beginNewChat => _bindings.any((binding) => binding._beginsNewChat);

  /// Whether a new chat has words of the user's own, not only ones the app put
  /// in.
  bool get typedInNewChat => _bindings.any(
    (binding) => binding._beginsNewChat && binding._prefill == null,
  );

  /// Whether a new chat still holds a text put in from outside, edited or not.
  bool get holdGiven => _bindings.any(
    (binding) =>
        binding._beginsNewChat &&
        binding._draft?.under != null &&
        !binding._draft!.sent,
  );

  /// Whether the new chat of [left], which was left, holds such a text still.
  bool leftGiven(ComposerDraftContext left) => _bindings.any(
    (binding) => binding._drafts.any(
      (draft) =>
          composerDraftKey(draft.context) == composerDraftKey(left) &&
          !draft.context.temporary &&
          draft.under != null &&
          draft.shown.isNotEmpty &&
          !draft.sent,
    ),
  );

  /// Whether one hears words now.
  bool get listen =>
      _bindings.any((binding) => binding.listening?.call() ?? false);

  /// Runs [empty] when words or listening end and no new chat is begun; the
  /// answer ends that.
  void Function() whenEmpty(void Function() empty) {
    _whenEmpty.add(empty);
    return () => _whenEmpty.remove(empty);
  }

  /// The temporary chat [chatId], left by now, was saved: the words left in it
  /// are the draft of the saved one, [saved].
  Future<void> savedAside(String chatId, ComposerDraftContext saved) =>
      Future.wait([
        for (final binding in _bindings) ?binding._savedAside(chatId, saved),
      ]);

  /// The draft of chat [chatId] in [store], whose row is [row], with [texts]
  /// behind it. A box that has that draft shows them once `stored` is called,
  /// which is for when they are.
  ({String row, void Function() stored}) withMessages(
    ComposerDraftStore store,
    String chatId,
    String row,
    List<String> texts,
  ) {
    final boxes = [
      for (final binding in _bindings)
        ?binding._withMessages(store, chatId, row, texts),
    ];
    return (
      row: boxes.firstOrNull?.row ?? draftWithMessages(row, texts),
      stored: () {
        for (final box in boxes) {
          box.stored(boxes.first.row);
        }
      },
    );
  }

  /// A box holds nothing any more, or listens no more.
  void ended() {
    if (_whenEmpty.isEmpty || beginNewChat) return;
    for (final empty in [..._whenEmpty]) {
      empty();
    }
  }
}

/// Binds one input to its account/chat without letting a late read replace an
/// edit, prefill, or another chat's input. Temporary inputs stay in memory.
class ComposerDraftBinding {
  ComposerDraftBinding(
    this._controller, {
    required this.onFailure,
    this.onBound,
    this.boxes,
    this.listening,
    this.onFailureOver,
    this.storeOf,
  }) {
    boxes?._bindings.add(this);
    _observed = _controller.snapshotDraft();
    _controller.addListener(_changed);
  }

  final ComposerDraftInput _controller;
  final void Function(bool loading, void Function() retry) onFailure;

  /// After each bind that lands, the input holding the chat it was bound
  /// to, whether or not its text changed.
  final void Function()? onBound;

  /// Where the input is asked about while it is there.
  final MessageBoxes? boxes;

  /// Whether the input hears words that are not in it yet.
  final bool Function()? listening;
  bool _listened = false;

  /// What [listening] answers may be another. Safe while widgets build: the
  /// boxes hear of it after.
  void listeningChanged() {
    final listens = listening?.call() ?? false;
    if (_listened && !listens) scheduleMicrotask(() => boxes?.ended());
    _listened = listens;
  }

  /// Of the chat it is bound to: on the way to another, it still holds that
  /// one's words. Words on their way in a send ([emptyFor]) count too: the chat
  /// they were written for stays as it is until that is settled.
  bool get _beginsNewChat =>
      (_context?.chatId ?? '').isEmpty &&
      (_controller.snapshotDraft().isNotEmpty ||
          _draft?.emptiedFor != null ||
          (listening?.call() ?? false));

  /// What [onFailure] told last no longer holds: the draft is saved now, or
  /// the input moved on.
  final void Function()? onFailureOver;

  /// The store that a draft left before there was one belongs in by now.
  final ComposerDraftStore? Function(ComposerDraftContext draft)? storeOf;

  final _drafts = <_Draft>[];
  _Draft? _draft;
  ComposerDraftContext? _context;
  ComposerDraftContext? _requested;
  String _observed = '';
  int _version = 0;
  int _revision = 0;
  bool _restoring = false;
  bool _scheduled = false;
  bool _disposed = false;
  bool _loading = false;
  bool _loadFailed = false;
  bool _edited = false;

  int _prefillsAsked = 0;
  int _prefillShown = 0;
  Future<void>? _binding;

  /// Runs while a failure just reported is not said again: longer than its
  /// notice stays, so typing on does not keep one over the input.
  Timer? _failureSaid;
  static const _failureQuiet = Duration(seconds: 30);

  /// The last prefill applied, while the input still holds it untouched, and
  /// which other new chats it may follow ([applyPrefill]).
  ({String snapshot, bool Function(ComposerDraftContext) follows})? _prefill;

  int _writes = 0;

  void _changed() {
    if (_disposed || _restoring) return;
    _observe();
    if (_scheduled) return;
    _scheduled = true;
    // Text, mention registration, and selection may change in one input event.
    scheduleMicrotask(() {
      _scheduled = false;
      if (_disposed) return;
      _observe();
      if (_draft case final draft?
          when draft.emptiedFor == null &&
              _requested == _context &&
              draft.shown.isEmpty &&
              draft.under != null) {
        draft.uncover();
        _show(draft);
      }
      unawaited(_save());
      if (_observed.isEmpty) boxes?.ended();
    });
  }

  void _observe() {
    final snapshot = _controller.snapshotDraft();
    if (snapshot == _observed) return;
    _observed = snapshot;
    _revision++;
    _edited = true;
    _prefill = null;
    if (_draft?.withoutPost case final without?
        when without(snapshot) == snapshot) {
      _draft!.postRewritten = true;
    }
    _draft
      ?..shown = snapshot
      ..edits += 1
      ..known = true
      ..putIn = false
      ..sent = false
      ..emptiedFor = null;
  }

  /// Which draft a send takes, for [markSent]: another number once it is
  /// edited, whatever it says by then.
  int get draftEdits {
    if (!_disposed) _observe();
    return _draft?.edits ?? 0;
  }

  /// The chat and account the input is bound to now; null before the first
  /// bind.
  ComposerDraftContext? get context => _context;

  /// The input's bind or its draft's read is on its way: an edit now would
  /// stand in for a draft not read yet, and the read would never replace it.
  bool get isLoading => !_disposed && (_context != _requested || _loading);

  /// The read of [context]'s saved draft failed: the input is its own,
  /// and a stored draft may still exist.
  bool get readFailed => _loadFailed;

  bool get settled => !_disposed && _context != null && !isLoading;

  bool _current(ComposerDraftContext context, int version) =>
      !_disposed && version == _version && context == _requested;

  bool _restore(String snapshot) {
    _restoring = true;
    try {
      final restored = _controller.restoreDraft(snapshot);
      _observed = _controller.snapshotDraft();
      return restored;
    } finally {
      _restoring = false;
    }
  }

  bool _show(_Draft draft) {
    if (draft.shown == _controller.snapshotDraft()) return true;
    final shown = _restore(draft.shown);
    draft.shown = _observed;
    return shown;
  }

  /// The draft of [context], if it was here. Without a store it is the one
  /// last shown for that chat, and one from before there was a store gets it.
  _Draft? _find(ComposerDraftContext context) {
    final drafts = _drafts.where(
      (draft) =>
          composerDraftKey(draft.context) == composerDraftKey(context) &&
          draft.context.temporary == context.temporary,
    );
    if (context.store == null) return drafts.lastOrNull;
    for (final draft in drafts) {
      if (identical(draft.context.store, context.store)) return draft;
    }
    return drafts.where((draft) => draft.context.store == null).firstOrNull
      ?..context = context;
  }

  Future<void> bind(
    ComposerDraftContext next, {
    bool reload = false,
    bool preserveInput = false,
    bool remapped = false,
  }) async {
    _requested = next;
    final version = ++_version;
    await (_binding = _bind(
      next,
      version: version,
      reload: reload,
      preserveInput: preserveInput,
      remapped: remapped,
    ));
    if (_current(next, version) && _context == next) {
      _takeReturned();
      onBound?.call();
    }
    saveLeft();
  }

  int _sends = 0;

  /// Runs [send], which takes what it sent out of the input ([markSent]). Words
  /// that come back meanwhile wait until then: behind those on their way, they
  /// would keep them there.
  Future<void> whileSending(Future<void> Function() send) async {
    _sends++;
    try {
      await send();
    } finally {
      _sends--;
      _takeReturned();
    }
  }

  /// The words of replies in another person's chat that did not arrive go behind
  /// what the input holds.
  void _takeReturned() {
    final (context, draft) = (_context, _draft);
    if (_disposed || _sends > 0 || context == null || draft == null) return;
    if (context.scope != 'readonly' || _requested != context) return;
    final words = boxes?._replies?.takeReturned(context.chatId) ?? const [];
    if (words.isEmpty) return;
    _observe();
    draft.append('', words);
    _prefill = null;
    _show(draft);
  }

  /// Saves what was left in other chats before there was a store, where there
  /// is one by now, and what could not be written there. For the host to call
  /// when a store opens, too: the chat on screen need not change then.
  void saveLeft() {
    if (_disposed) return;
    _writeAll(
      (draft) =>
          draft.unsaved ||
          draft.context.store == null &&
              !draft.context.temporary &&
              draft.content.isNotEmpty,
    ).ignore();
  }

  Future<void> _writeAll(bool Function(_Draft draft) left) => Future.wait([
    for (final draft in _drafts)
      if (draft != _draft && left(draft)) _write(draft),
  ]);

  Future<void> _bind(
    ComposerDraftContext next, {
    required int version,
    required bool reload,
    required bool preserveInput,
    required bool remapped,
  }) async {
    // Provider changes can arrive during construction of the input.
    await Future<void>.value();
    if (!_current(next, version)) return;
    final previous = _context;
    final sameKey =
        previous != null &&
        composerDraftKey(previous) == composerDraftKey(next);
    final modeChanged = sameKey && previous.temporary != next.temporary;
    _observe();
    final edited = _edited;
    final snapshot = _controller.snapshotDraft();
    final prefill = _prefill;
    if (!sameKey) _prefill = null;
    if (previous != null) unawaited(_save());
    final from = _draft;
    final moves =
        remapped &&
        previous != null &&
        previous.owner == next.owner &&
        previous.scope == next.scope &&
        (identical(previous.store, next.store) || previous.store == null);
    if (moves) {
      _drafts.remove(_find(next));
      from!.context = next;
    }
    final draft = _draft = moves
        ? from!
        : _find(next) ??
              (_Draft(next)
                ..shown =
                    boxes?._ofDemo[(composerDraftKey(next), next.temporary)] ??
                    '');
    _drafts
      ..remove(draft)
      ..add(draft);
    // Back on a draft a prefill left, the input shows that draft again.
    final left = draft.moved?.text;
    draft.moved = null;
    _context = next;
    _loading = false;
    _loadFailed = false;
    _failureOver();
    // Kept only here until now: its chat was stored nowhere, and has no row.
    if (moves && previous.store == null) {
      _edited = edited || draft.content.isNotEmpty;
      if (_edited) await _save();
      return;
    }
    if (moves) {
      _loading = true;
      _edited = false;
      final revision = _revision;
      var unread = next.store != null;
      try {
        await next.store?.remap(next.scope, previous.chatId, next.chatId);
        final saved = await next.store?.read(next.scope, next.chatId);
        unread = false;
        if (!_current(next, version)) return;
        if (next.store != null) draft.row = saved ?? '';
        if (next.store != null && revision == _revision && !edited) {
          draft
            ..shown = ''
            ..under = null
            ..read = false
            ..take(saved ?? '');
          if (!_show(draft)) {
            throw const FormatException('Invalid local draft');
          }
          draft.queued = saved ?? '';
        }
      } catch (error) {
        _logFailure('draft-move-failed', error);
        // The row there may be another box's, newer than the one moved.
        if (unread) draft.unsaved = true;
        if (_current(next, version)) {
          _loadFailed = true;
          _report(next, loading: true);
        }
      } finally {
        if (_current(next, version)) {
          _loading = false;
          _edited = _edited || edited;
          if (_edited) await _save();
        }
      }
      return;
    }
    // The host supplies an exact send handle when a new comparison receives
    // its stored identity. Keep that input until admission returns.
    if (preserveInput && previous?.owner == next.owner) {
      // What its row holds is this very text, saved on the way.
      draft
        ..shown = snapshot
        ..read = draft.known = true
        ..sentFrom = from!.sentFrom ?? from.context
        ..edits = from.edits
        ..sent = from.sent;
      _edited = edited;
      return;
    }
    // A new chat can change backend after a prefill lands, as when the
    // default model loads late. An untouched prefill moves with it, out of
    // the draft it first went into.
    if (prefill != null &&
        previous != null &&
        !sameKey &&
        previous.chatId.isEmpty &&
        next.chatId.isEmpty &&
        previous.temporary == next.temporary &&
        snapshot == prefill.snapshot &&
        prefill.follows(next)) {
      _prefill = prefill;
      _edited = true;
      draft
        ..cover(snapshot, putIn: true, since: from?.under?.since)
        ..edits = from!.edits;
      _moveOn(
        from,
        draft,
        snapshot,
        leaves:
            !identical(previous.store, next.store) ||
            previous.scope != next.scope,
      );
      await _save();
      return;
    }
    if (draft == from && !reload && (edited || draft.read) ||
        previous == null && snapshot.isNotEmpty) {
      if (previous == null) draft.cover(snapshot, putIn: false);
      _edited = edited || snapshot.isNotEmpty;
      await _save();
      return;
    }
    // The same chat, as another kind of chat or in another store. What the
    // input shows goes along; what is under it stays.
    final brought =
        sameKey &&
        draft != from &&
        snapshot.isNotEmpty &&
        (modeChanged || edited);
    if (brought) {
      if (draft.shown == left) draft.uncover();
      draft
        ..cover(snapshot, putIn: from!.putIn, since: from.under?.since)
        ..edits = from.edits;
      _moveOn(from, draft, snapshot, leaves: !modeChanged);
    }
    if (modeChanged) {
      from!.uncover();
      unawaited(_write(from));
    }
    _edited = brought;
    if (reload) draft.read = draft.known = false;
    final known = draft.known && !brought;
    draft.settle();
    if (!brought) _show(draft);
    _loading = true;
    final revision = _revision;
    try {
      if (!known && !draft.read) {
        final left = [
          for (final draft in _drafts)
            if (draft.unsaved &&
                draft.instead.isNotEmpty &&
                _wasThatOf(next, draft))
              draft,
        ];
        if (left.isNotEmpty) {
          await Future.wait(left.map(_leaveForGood));
          if (!_current(next, version)) return;
        }
        final saved = await next.store?.read(next.scope, next.chatId);
        if (!_current(next, version)) return;
        if (next.store != null) {
          final untouched = !brought && revision == _revision;
          draft
            ..row = saved ?? ''
            ..take(saved ?? '');
          if (!_show(draft)) {
            draft
              ..under = null
              ..read = draft.known = false;
            throw const FormatException('Invalid local draft');
          }
          if (untouched) draft.queued = saved ?? '';
        }
      }
    } catch (error) {
      _logFailure('draft-read-failed', error);
      if (_current(next, version) && revision == _revision) {
        _loadFailed = true;
        _report(next, loading: true);
      }
    } finally {
      if (_current(next, version)) {
        _loading = false;
        if (_edited || (known && !_loadFailed)) {
          await _save();
        }
      }
    }
  }

  Future<void> _save() async {
    final context = _context;
    if (_disposed ||
        context == null ||
        _restoring ||
        ((_loading || _loadFailed) && !_edited)) {
      return;
    }
    final draft = _draft!;
    if (context.store == null) {
      if (draft.shown.isEmpty && draft.emptiedFor == null) _clearMoved(draft);
      return;
    }
    if (draft.content == draft.queued) return;
    await _write(draft);
  }

  /// The writes on their way, which can still fail.
  final _writing = <Future<void>>{};

  Future<void> _write(_Draft draft) {
    final write = _writeNow(draft);
    _writing.add(write);
    return write.whenComplete(() => _writing.remove(write));
  }

  Future<void> _writeNow(_Draft draft) async {
    if (draft.context case final left when left.store == null) {
      final store = left.temporary || _disposed ? null : storeOf?.call(left);
      if (store == null) return;
      draft.context = (
        owner: left.owner,
        scope: left.scope,
        chatId: left.chatId,
        store: store,
        temporary: false,
      );
    }
    final context = draft.context;
    final write = ++_writes;
    draft.queued = draft.content;
    String? written;
    final instead = {...draft.instead};
    try {
      await context.store?.saveOver(context.scope, context.chatId, (row) {
        // As of now: a write before this one can have failed, or stored it.
        final known = draft.unsaved ? draft.row : null;
        known == null || row == known ? draft.take(row) : draft.join(row);
        draft.row = row;
        if (draft == _draft && !_disposed && !draft.sent) _show(draft);
        return written = draft.queued = draft.content;
      }, instead: instead);
      draft.instead.removeAll(instead);
      draft.unsaved = false;
      draft.row = written ?? draft.row;
      if (draft == _draft) _failureOver();
      if (context.store != null) _clearMoved(draft, write);
    } catch (error) {
      _logFailure('draft-save-failed', error);
      draft
        ..queued = null
        ..unsaved = true;
      if (!_disposed && draft == _draft && _context == _requested) {
        _report(_context!, loading: false);
      }
    }
  }

  ({String row, void Function(String now) stored})? _withMessages(
    ComposerDraftStore store,
    String chatId,
    String row,
    List<String> texts,
  ) {
    if (_disposed) return null;
    _observe();
    final draft = _drafts
        .where(
          (draft) =>
              identical(draft.context.store, store) &&
              draft.context.scope == 'chat' &&
              draft.context.chatId == chatId,
        )
        .firstOrNull;
    if (draft == null) return null;
    final read = draft.read;
    final words = (draft.copy()..append(row, texts)).content;
    return (
      row: words,
      stored: (now) {
        // Read since, the row had them already.
        if (!read && draft.read) return;
        if (!_disposed) _observe();
        draft
          ..append(row, texts)
          ..queued = words
          ..row = words;
        if (!_disposed && draft == _draft && _requested == _context) {
          _prefill = null;
          _show(draft);
        }
        if (draft.content != words) {
          // Typed or sent meanwhile.
          unawaited(_write(draft));
        } else if (now == words) {
          draft.unsaved = false;
          if (draft == _draft) _failureOver();
        }
      },
    );
  }

  Future<void>? _savedAside(String chatId, ComposerDraftContext saved) {
    final draft = _drafts
        .where(
          (draft) =>
              draft != _draft &&
              draft.context.temporary &&
              draft.context.chatId == chatId &&
              draft.context.owner == saved.owner &&
              draft.context.scope == saved.scope,
        )
        .lastOrNull;
    if (draft == null) return null;
    draft
      ..context = saved
      // The saved chat is new.
      ..row = '';
    return draft.content.isEmpty ? null : _write(draft);
  }

  /// Logs a draft that could not be read or kept, by the error's type only:
  /// its message can quote the chat or what was typed.
  static void _logFailure(String event, Object error) => DebugLogger.warning(
    event,
    scope: 'chat/composer-draft',
    data: {'errorType': error.runtimeType.toString()},
  );

  /// The [text] that [from] shows moves to [to], with [leaves] out of [from].
  /// The drafts it left earlier wait for [to] now, too.
  void _moveOn(_Draft from, _Draft to, String text, {required bool leaves}) {
    for (final draft in _drafts) {
      if (draft.moved case final moved? when moved.to == from) {
        draft.moved = (to: to, after: _writes, text: moved.text);
      }
    }
    if (leaves) from.moved = (to: to, after: _writes, text: text);
    to.queued = null;
  }

  /// Takes a text out of the drafts it moved out of into [to], now that
  /// [write] saved it there, or without one, now that it was sent or removed.
  /// A write issued before the move proves nothing, and a draft the composer is
  /// going back to stays, as does one with other words by now.
  void _clearMoved(_Draft to, [int? write]) {
    for (final draft in _drafts) {
      final moved = draft.moved;
      if (moved == null || moved.to != to) continue;
      if (write != null && write <= moved.after) continue;
      if (_requested case final requested?
          when _mayBe(requested, draft.context)) {
        continue;
      }
      draft.moved = null;
      if (draft.shown != moved.text) continue;
      draft
        ..uncover()
        ..queued = null;
      unawaited(_clearRow(draft.context, moved.text));
    }
  }

  /// Whether [requested] can turn out to be the draft of [context].
  static bool _mayBe(
    ComposerDraftContext requested,
    ComposerDraftContext context,
  ) =>
      composerDraftKey(requested) == composerDraftKey(context) &&
      requested.temporary == context.temporary &&
      (requested.store == null || identical(requested.store, context.store));

  /// Takes [shown] out of its row, if that still shows it.
  Future<void> _clearRow(
    ComposerDraftContext context,
    String shown,
  ) async {
    try {
      await context.store?.clearIfUnchanged(
        context.scope,
        context.chatId,
        shown,
      );
      for (final draft in _drafts) {
        if (composerDraftKey(draft.context) == composerDraftKey(context) &&
            identical(draft.context.store, context.store)) {
          draft.rowCleared(shown);
        }
      }
    } catch (error) {
      // The text is sent or kept elsewhere, whatever becomes of this copy.
      _logFailure('draft-clear-failed', error);
    }
  }

  void _failureOver() {
    if (_failureSaid == null) return;
    _failureSaid?.cancel();
    _failureSaid = null;
    onFailureOver?.call();
  }

  void _report(ComposerDraftContext context, {required bool loading}) {
    if (_failureSaid?.isActive ?? false) return;
    _failureSaid = Timer(_failureQuiet, () {});
    onFailure(loading, () {
      if (_disposed || context != _context || context != _requested) return;
      _failureOver();
      if (loading && !_edited) {
        unawaited(bind(context, reload: true));
      } else {
        unawaited(_save());
      }
    });
  }

  /// The host empties the input for its send [send], which can still be refused
  /// and bring its words back: a covered draft waits for [sendTaken], or until
  /// its chat is opened next.
  void emptyFor(int send) {
    if (_controller.snapshotDraft().isEmpty) return;
    _controller.replacePlainText('');
    _draft?.emptiedFor = send;
  }

  /// The send [send] that the input was emptied for ([emptyFor]) was taken:
  /// the draft under its text is back.
  void sendTaken(int send) {
    if (_disposed) return;
    for (final draft in _drafts) {
      if (draft.emptiedFor != send || draft.shown.isNotEmpty) continue;
      draft.uncover();
      _clearMoved(draft);
      if (draft == _draft && _requested == _context) _show(draft);
    }
  }

  /// The words [snapshot] that [origin]'s input was emptied for ([emptyFor]) were
  /// not taken: they are in that draft again, above what was written since. The box
  /// that shows it now has them, which may be another one than this; the store where
  /// none has it. A temporary chat's words are stored nowhere: with the last box
  /// that has their draft they are gone, as that chat is. What is kept of the message
  /// [pressed] goes as they are stored.
  Future<void> giveBack(
    ComposerDraftContext origin,
    String snapshot, {
    PressedMessage? pressed,
  }) async {
    final instead = pressed?.record?.backToDraft() ?? const <String>{};
    final having = [
      for (final binding in {this, ...?boxes?._bindings})
        if (!binding._disposed)
          if (binding._find(origin) case final draft?)
            (binding: binding, draft: draft),
    ];
    final at =
        having.where((at) => at.draft == at.binding._draft).firstOrNull ??
        having.firstOrNull;
    if (at != null) return at.binding._takeBack(at.draft, snapshot, instead);
    try {
      await origin.store?.saveOver(
        origin.scope,
        origin.chatId,
        (row) => draftWithAbove(row, snapshot),
        instead: instead,
      );
    } catch (_) {
      // No box has the words: what is kept of them is in the draft when that is
      // read next.
      instead.forEach(origin.store!.notSent);
      rethrow;
    }
  }

  /// No box will show [draft] again, nor try to store it. Words that came back to
  /// it and could not be stored are in the draft when that is read next.
  static void _abandon(_Draft draft) {
    final store = draft.context.store;
    if (store != null) draft.instead.forEach(store.notSent);
    draft.instead.clear();
  }

  /// Whether [draft] was [next]'s before its account was opened anew, and is found
  /// no more.
  static bool _wasThatOf(ComposerDraftContext next, _Draft draft) {
    final context = draft.context;
    return (context.owner != next.owner ||
            !identical(context.store, next.store)) &&
        context.owner.backend == next.owner.backend &&
        context.owner.account == next.owner.account &&
        context.owner.principal == next.owner.principal &&
        context.scope == next.scope &&
        context.chatId == next.chatId;
  }

  /// Words that came back to [draft], which is left for good, are stored now, or
  /// in the draft when that is read next.
  Future<void> _leaveForGood(_Draft draft) async {
    await _write(draft);
    if (!draft.unsaved) return;
    _drafts.remove(draft);
    _abandon(draft);
  }

  Future<void> _takeBack(_Draft draft, String snapshot, Set<String> instead) {
    if (draft == _draft) _observe();
    draft
      ..shown = joinDrafts(snapshot, draft.shown, between: '\n\n') ?? ''
      ..instead.addAll(instead)
      ..edits += 1
      ..known = true
      ..emptiedFor = null
      ..putIn = false
      ..sent = false;
    if (draft == _draft && _requested == _context) {
      _prefill = null;
      _revision++;
      _edited = true;
      _show(draft);
    }
    return _write(draft);
  }

  /// What [origin]'s input shows takes the recordings begun after this along as
  /// it is sent: older ones belong to what is under it. Null: all of them.
  DateTime? takesRecordingsAfter(ComposerDraftContext origin) => _disposed
      ? null
      : _find(origin)?.under?.since;

  /// Puts [text] into [target]'s input once any pending switch to [target]
  /// has saved the outgoing chat and read the draft there. That draft is
  /// covered, and is back once the text is sent or emptied. Drops the prefill
  /// if the composer has moved on to another chat. Until it is edited, the text
  /// moves with the input from one new chat to another that [follows] accepts.
  /// With [below], it goes below what the input holds of a text put in before,
  /// edited or not.
  Future<bool> applyPrefill(
    ComposerDraftContext target,
    String text, {
    bool below = false,
    bool Function(ComposerDraftContext current)? matchesTarget,
    bool Function(ComposerDraftContext next)? follows,
  }) async {
    final asked = ++_prefillsAsked;
    // Let pending provider binds finish saving any outgoing input first.
    await Future<void>.value();
    while (!_disposed &&
        _requested != null &&
        (_requested != _context || _loading)) {
      await _binding;
    }
    if (_disposed) return false;
    final current = _context;
    if (current == null || _requested != current) return false;
    final matches =
        matchesTarget?.call(current) ??
        (current.temporary == target.temporary &&
            composerDraftKey(current) == composerDraftKey(target));
    // A bind overtaken by another can end last, and this with it.
    if (!matches || asked < _prefillShown) return false;
    _prefillShown = asked;
    _observe();
    final draft = _draft!;
    // The text that came last, again: once, while nobody changed the words.
    if (below &&
        !draft.sent &&
        draft.shown.isNotEmpty &&
        draft.lastPutIn == (text: text, shown: draft.shown)) {
      return true;
    }
    var joined = below && draft.under != null && !draft.sent
        ? draftWithWords(draft.shown, text)
        : null;
    // The same words once, while nobody changed them.
    if (joined != null && draft.putIn && draftSays(draft.shown, text)) {
      joined = null;
    }
    _restoring = true;
    try {
      joined == null
          ? _controller.replacePlainText(text)
          : _controller.restoreDraft(joined);
      _observed = _controller.snapshotDraft();
    } finally {
      _restoring = false;
    }
    if (joined == null) {
      draft.cover(_observed, putIn: true);
    } else {
      draft
        ..shown = _observed
        ..edits += 1;
    }
    draft.lastPutIn = (text: text, shown: _observed);
    _prefill = follows == null || !draft.putIn
        ? null
        : (snapshot: _observed, follows: follows);
    _revision++;
    _edited = true;
    _loadFailed = false;
    await _save();
    return true;
  }

  /// A late dictation result belongs to the input that started it. Keep a
  /// newer edit, and never insert an older chat's words into the visible chat.
  Future<bool> applyDictation(
    ComposerDraftContext origin,
    String expectedSnapshot,
    String nextSnapshot,
  ) async {
    // Let a pending provider bind finish its outgoing input snapshot first.
    await Future<void>.value();
    if (_disposed) return false;
    final key = composerDraftKey(origin);
    final current = _context;
    var sameChat = current != null && composerDraftKey(current) == key;
    if (!sameChat &&
        current != null &&
        current.owner == origin.owner &&
        current.scope == origin.scope &&
        identical(current.store, origin.store) &&
        origin.store != null &&
        !origin.temporary &&
        !current.temporary) {
      sameChat =
          await origin.store!.resolveChatId(origin.scope, origin.chatId) ==
          current.chatId;
    }
    if (current != null && current == _context && sameChat) {
      if (current.temporary != origin.temporary) return false;
      if (_requested == current) {
        if (_controller.snapshotDraft() != expectedSnapshot) return false;
        if (!_restore(nextSnapshot)) return false;
        _draft!
          ..shown = _observed
          ..edits += 1
          ..putIn = false
          ..sent = false;
        _revision++;
        _edited = true;
        _prefill = null;
        await _save();
        return true;
      }
    }
    final draft = _find(origin) ?? _Draft(origin);
    if (draft.known && draft.shown != expectedSnapshot) return false;
    draft
      ..shown = nextSnapshot
      ..edits += 1
      ..known = true
      ..putIn = false
      ..sent = false;
    await _write(draft);
    return true;
  }

  /// A post of [origin]'s draft goes out: [without] is that draft without it.
  void postBegins(
    ComposerDraftContext origin,
    String Function(String snapshot) without,
  ) {
    if (_disposed) return;
    _find(origin)
      ?..withoutPost = without
      ..postRewritten = false;
  }

  /// The post of [origin]'s draft is over; refused, its words stay.
  void postEnds(ComposerDraftContext origin) {
    if (_disposed) return;
    _find(origin)?.withoutPost = null;
  }

  /// Takes what was sent out of [origin]'s draft, whichever draft the input
  /// shows now: [without] is that draft without it. Words written in its place
  /// since [postBegins] stay whole.
  Future<void> takeOutSent(
    ComposerDraftContext origin,
    String Function(String snapshot) without,
  ) async {
    if (_disposed) return;
    final draft = _find(origin);
    if (draft == null) return;
    final here = draft == _draft;
    draft.withoutPost = null;
    if (draft.postRewritten) return;
    final left = without(draft.shown);
    if (left == draft.shown) return;
    draft
      ..shown = left
      ..settle();
    if (!here) return _write(draft);
    if (!_show(draft)) return;
    _revision++;
    _edited = true;
    _prefill = null;
    await _save();
  }

  /// The text of [origin] that went along into the chat its send made is sent
  /// there too: out of the box as soon as that empties, and out of a chat left
  /// since, or whose box is closed, now. Runs what it changes here at once.
  Future<void> _markSentAlong(
    ComposerDraftContext origin,
    String sentSnapshot,
    bool Function(_Draft draft) isSent,
  ) {
    final left = <ComposerDraftContext>[];
    for (final draft in _drafts) {
      final from = draft.sentFrom;
      if (from == null || composerDraftKey(from) != composerDraftKey(origin)) {
        continue;
      }
      draft.sentFrom = null;
      if (!isSent(draft)) continue;
      draft.queued = null;
      if (draft == _draft && !_disposed) {
        draft.sent = true;
      } else {
        draft.uncover();
        left.add(draft.context);
      }
    }
    return Future.wait([for (final at in left) _clearRow(at, sentSnapshot)]);
  }

  /// [sentSnapshot], sent from [origin], is stored as a message. [edits] is
  /// [draftEdits] as it was sent: a draft edited since is not that one, though
  /// it says the same. Null goes by the text alone.
  Future<void> markSent(
    ComposerDraftContext origin,
    String sentSnapshot, {
    int? edits,
  }) async {
    bool isSent(_Draft draft) =>
        draft.shown == sentSnapshot && (edits == null || draft.edits == edits);
    // Before anything is awaited: the box can be left right away.
    final along = [_markSentAlong(origin, sentSnapshot, isSent)];
    if (!_disposed &&
        _context != null &&
        composerDraftKey(_context!) == composerDraftKey(origin)) {
      await _save();
      along.add(_markSentAlong(origin, sentSnapshot, isSent));
    }
    if (_find(origin) case final draft?) {
      if (!isSent(draft)) {
        // A text put in during the send has it for its draft.
        final under = draft.under;
        if (under?.draft != sentSnapshot) return;
        draft.under = (draft: null, since: under!.since);
        return _write(draft);
      }
      if (draft == _draft) {
        draft.sent = true;
      } else {
        draft.uncover();
      }
      draft.queued = null;
      _clearMoved(draft);
    }
    await Future.wait([...along, _clearRow(origin, sentSnapshot)]);
  }

  Future<void> flush() async {
    if (_disposed) return;
    final context = _context;
    await _save();
    await Future.wait([..._writing]);
    await Future.wait([
      for (final draft in _drafts)
        if (draft.unsaved) _write(draft),
    ]);
    await context?.store?.flush();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    boxes?._bindings.remove(this);
    final write = flush();
    boxes?._leftInDemo(_drafts);
    _disposed = true;
    _failureSaid?.cancel();
    _version++;
    _controller.removeListener(_changed);
    try {
      await write;
    } finally {
      _drafts.forEach(_abandon);
    }
  }
}
