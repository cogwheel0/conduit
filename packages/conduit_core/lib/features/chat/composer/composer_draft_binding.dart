import 'dart:async';

import 'package:conduit_core/utils/debug_logger.dart';

import 'composer_draft_context.dart';
import 'composer_draft_store.dart'
    show ComposerDraftStore, coverDraft, coverRow, uncoverDraft;

/// An editor owns the rendering and serialization of mentions. The binding
/// compares its opaque snapshots and decides which changes may be applied.
abstract interface class ComposerDraftInput {
  String snapshotDraft();
  bool restoreDraft(String snapshot);
  void replacePlainText(String text);
  void addListener(void Function() listener);
  void removeListener(void Function() listener);
}

typedef _DraftSlot = ({ComposerDraftKey key, bool temporary});

_DraftSlot _slot(ComposerDraftContext context) =>
    (key: composerDraftKey(context), temporary: context.temporary);

/// Binds one input to its account/chat without letting a late read replace an
/// edit, prefill, or another chat's input. Temporary inputs stay in memory.
class ComposerDraftBinding {
  ComposerDraftBinding(
    this._controller, {
    required this.onFailure,
    this.onBound,
  }) {
    _observed = _controller.snapshotDraft();
    _controller.addListener(_changed);
  }

  final ComposerDraftInput _controller;
  final void Function(bool loading, void Function() retry) onFailure;

  /// After each bind that lands, the input holding the chat it was bound
  /// to, whether or not its text changed.
  final void Function()? onBound;

  /// What the input last showed for each chat, and the draft under it. A new
  /// chat has one as a temporary chat and one as an ordinary chat: neither
  /// draft is seen in the other.
  final _memory = <_DraftSlot, ({String shown, String? covered})>{};

  /// What each row held when it was first read here. Until then nothing is
  /// written to it but with that under it ([_write]).
  final _rows = <({_DraftSlot slot, ComposerDraftStore? store}), String>{};
  ComposerDraftContext? _context;
  ComposerDraftContext? _requested;
  String _observed = '';
  String? _queued;
  int _version = 0;
  int _revision = 0;
  bool _restoring = false;
  bool _scheduled = false;
  bool _disposed = false;
  bool _loading = false;
  bool _loadFailed = false;
  bool _edited = false;

  /// The draft that the text in the input covers ([applyPrefill]). The input
  /// and its host know the text alone.
  String? _covered;
  bool _staysEmpty = false;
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

  /// New-chat drafts a prefill moved out of ([bind]), each with the draft it
  /// moved to and the last write issued before it moved. Each keeps its copy
  /// until a later write of that draft succeeds.
  final _movedFrom =
      <
        ComposerDraftKey,
        ({
          ComposerDraftContext from,
          String snapshot,
          ComposerDraftKey to,
          int after,
        })
      >{};
  int _writes = 0;

  void _changed() {
    if (_disposed || _restoring) return;
    final snapshot = _controller.snapshotDraft();
    if (snapshot != _observed) {
      _observed = snapshot;
      _revision++;
      _edited = true;
      _prefill = null;
    }
    if (_scheduled) return;
    _scheduled = true;
    // Text, mention registration, and selection may change in one input event.
    scheduleMicrotask(() {
      _scheduled = false;
      if (_disposed) return;
      final staysEmpty = _staysEmpty;
      _staysEmpty = false;
      if (!staysEmpty &&
          _requested == _context &&
          _controller.snapshotDraft().isEmpty) {
        if (_covered case final covered?) _open(covered);
      }
      unawaited(_save());
    });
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

  bool _open(String stored) {
    final (:shown, :covered) = uncoverDraft(stored);
    _covered = covered;
    return _restore(shown);
  }

  /// The row of [context], read for the first time after the input or its
  /// memory may have gone on without it.
  String _firstRead(ComposerDraftContext context, String row) {
    final slot = _slot(context);
    return _rows.putIfAbsent((slot: slot, store: context.store), () {
      if (_memory[slot] case (:final shown, :final covered)) {
        _memory[slot] = uncoverDraft(coverRow(coverDraft(shown, covered), row));
      }
      final current = _context;
      if (_disposed || current == null || _slot(current) != slot) return row;
      final now = coverRow(
        coverDraft(_controller.snapshotDraft(), _covered),
        row,
      );
      if (_controller.snapshotDraft().isEmpty) {
        _open(now);
      } else {
        _covered = uncoverDraft(now).covered;
      }
      return row;
    });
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
    if (_current(next, version) && _context == next) onBound?.call();
  }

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
    final ready = !_loading && !_loadFailed;
    final edited = _edited;
    final snapshot = _controller.snapshotDraft();
    final prefill = _prefill;
    if (!sameKey) _prefill = null;
    // Back on a draft a prefill left, the input shows that draft again.
    _movedFrom.remove(composerDraftKey(next));
    if (previous != null) {
      unawaited(_save());
      // What the input shows goes along; what it covers stays.
      if (modeChanged && (ready || edited)) {
        final left = _covered ?? '';
        _memory[_slot(previous)] = uncoverDraft(left);
        unawaited(_write(previous, left));
      }
    }
    _context = next;
    _queued = null;
    _loading = false;
    _loadFailed = false;
    _failureSaid?.cancel();
    if (remapped &&
        previous != null &&
        previous.owner == next.owner &&
        previous.scope == next.scope &&
        identical(previous.store, next.store)) {
      _loading = true;
      _edited = false;
      final revision = _revision;
      try {
        await next.store?.remap(next.scope, previous.chatId, next.chatId);
        final saved = next.store == null
            ? snapshot
            : await next.store!.read(next.scope, next.chatId);
        if (!_current(next, version)) return;
        _memory.remove(_slot(previous));
        if (revision == _revision && !edited) {
          if (!_open(saved ?? '')) {
            throw const FormatException('Invalid local draft');
          }
          _memory[_slot(next)] = (shown: _observed, covered: _covered);
          _queued = saved ?? '';
        } else {
          _covered ??= uncoverDraft(saved ?? '').covered;
        }
        _rows[(slot: _slot(next), store: next.store)] = '';
      } catch (error) {
        _logFailure('draft-move-failed', error);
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
    // What is covered stays with the draft it was in.
    if (!sameKey || modeChanged) _covered = null;
    // The host supplies an exact send handle when a new comparison receives
    // its stored identity. Keep that input until admission returns.
    if (preserveInput && previous?.owner == next.owner) {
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
      final previousKey = composerDraftKey(previous);
      final nextKey = composerDraftKey(next);
      _memory.remove(_slot(previous));
      // Cleared below, after what is known of it.
      _rows.remove((slot: _slot(previous), store: previous.store));
      if (_memory[_slot(next)] case (:final shown, :final covered)) {
        final there = coverDraft(shown, covered);
        if (there.isNotEmpty) _covered = there;
      }
      // Drafts the prompt left earlier now wait for this one instead.
      _movedFrom.updateAll(
        (_, moved) => moved.to == previousKey
            ? (
                from: moved.from,
                snapshot: moved.snapshot,
                to: nextKey,
                after: _writes,
              )
            : moved,
      );
      final sameRow =
          identical(previous.store, next.store) && previous.scope == next.scope;
      if (previous.store != null && !sameRow) {
        // The old draft is the prompt's only copy on disk until the new one
        // is, so it is cleared once the new one is saved.
        _movedFrom[previousKey] = (
          from: previous,
          snapshot: snapshot,
          to: nextKey,
          after: _writes,
        );
      }
      await _save();
      return;
    }
    if (!reload &&
        !modeChanged &&
        ((previous == null && snapshot.isNotEmpty) ||
            (sameKey && (edited || (previous.store != null && ready))))) {
      _edited = edited || snapshot.isNotEmpty;
      await _save();
      return;
    }
    final brought = modeChanged && snapshot.isNotEmpty;
    _edited = brought;
    if (!brought) _open('');
    _loading = true;
    final revision = _revision;
    final cached = switch (reload ? null : _memory[_slot(next)]) {
      (:final shown, :final covered) => coverDraft(shown, covered),
      null => null,
    };
    try {
      final saved = cached ?? await next.store?.read(next.scope, next.chatId);
      if (!_current(next, version)) return;
      if (brought && cached != null) {
        _covered = cached.isEmpty ? null : cached;
      } else if (brought || revision != _revision) {
        _firstRead(next, saved ?? '');
      } else {
        if (!_open(saved ?? '')) {
          throw const FormatException('Invalid local draft');
        }
        if (next.store != null || cached != null) {
          _memory[_slot(next)] = (shown: _observed, covered: _covered);
        }
        _queued = cached == null ? saved ?? '' : null;
        if (cached == null) {
          _rows[(slot: _slot(next), store: next.store)] = saved ?? '';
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
        if (_edited || (cached != null && !_loadFailed)) {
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
    final shown = _controller.snapshotDraft();
    final snapshot = coverDraft(shown, _covered);
    final saved = snapshot == _queued;
    if (!saved || _memory.containsKey(_slot(context))) {
      _memory[_slot(context)] = (shown: shown, covered: _covered);
    }
    if (saved) return;
    _queued = snapshot;
    if (context.store != null) await _write(context, snapshot);
  }

  Future<void> _write(ComposerDraftContext context, String snapshot) async {
    final write = ++_writes;
    try {
      if (_rows.containsKey((slot: _slot(context), store: context.store))) {
        await context.store?.save(context.scope, context.chatId, snapshot);
      } else {
        await context.store?.saveOver(
          context.scope,
          context.chatId,
          (row) => coverRow(snapshot, _firstRead(context, row)),
        );
      }
      if (context == _context) _failureSaid?.cancel();
      _clearMovedFrom(context, write);
    } catch (error) {
      _logFailure('draft-save-failed', error);
      if (!_disposed && context == _context && context == _requested) {
        _queued = null;
        _report(context, loading: false);
      }
    }
  }

  /// Logs a draft that could not be read or kept, by the error's type only:
  /// its message can quote the chat or what was typed.
  static void _logFailure(String event, Object error) => DebugLogger.warning(
    event,
    scope: 'chat/composer-draft',
    data: {'errorType': error.runtimeType.toString()},
  );

  /// Clears the drafts a prefill moved out of into [savedTo], now that
  /// [write] saved it. A write issued before the move proves nothing, and a
  /// draft the composer is going back to stays. A write still out when the
  /// input is disposed finishes the job.
  void _clearMovedFrom(ComposerDraftContext savedTo, int write) {
    if (_movedFrom.isEmpty) return;
    final savedKey = composerDraftKey(savedTo);
    final requested = _requested;
    final requestedKey = requested == null ? null : composerDraftKey(requested);
    for (final entry in _movedFrom.entries.toList()) {
      final moved = entry.value;
      if (moved.to != savedKey ||
          write <= moved.after ||
          entry.key == requestedKey) {
        continue;
      }
      _movedFrom.remove(entry.key);
      final (:from, :snapshot, to: _, after: _) = moved;
      unawaited(
        from.store!
            .clearIfUnchanged(from.scope, from.chatId, snapshot)
            .catchError((Object _) {}),
      );
    }
  }

  void _report(ComposerDraftContext context, {required bool loading}) {
    if (_failureSaid?.isActive ?? false) return;
    _failureSaid = Timer(_failureQuiet, () {});
    onFailure(loading, () {
      if (_disposed || context != _context || context != _requested) return;
      _failureSaid?.cancel();
      if (loading && !_edited) {
        unawaited(bind(context, reload: true));
      } else {
        unawaited(_save());
      }
    });
  }

  /// The host empties the input, perhaps for a send that is refused yet and
  /// brings its words back: a covered draft shows when its chat is opened next.
  void emptyForNow() {
    if (_controller.snapshotDraft().isEmpty) return;
    _staysEmpty = true;
    _controller.replacePlainText('');
  }

  /// Puts [text] into [target]'s input once any pending switch to [target]
  /// has saved the outgoing chat and read the draft there. That draft is
  /// covered, and is back once the text is sent or emptied. Drops the prefill
  /// if the composer has moved on to another chat. Until it is edited, the text
  /// moves with the input from one new chat to another that [follows] accepts.
  Future<bool> applyPrefill(
    ComposerDraftContext target,
    String text, {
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
    final before = _controller.snapshotDraft();
    _restoring = true;
    try {
      _controller.replacePlainText(text);
      _observed = _controller.snapshotDraft();
    } finally {
      _restoring = false;
    }
    if (before.isNotEmpty &&
        before != _prefill?.snapshot &&
        before != _observed) {
      _covered = coverDraft(before, _covered);
    }
    _prefill = follows == null ? null : (snapshot: _observed, follows: follows);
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
        _revision++;
        _edited = true;
        _prefill = null;
        await _save();
        return true;
      }
    }
    final kept = _memory[_slot(origin)];
    if (kept != null && kept.shown != expectedSnapshot) return false;
    final covered = kept?.covered;
    _memory[_slot(origin)] = (shown: nextSnapshot, covered: covered);
    if (!origin.temporary) {
      await _write(origin, coverDraft(nextSnapshot, covered));
    }
    return true;
  }

  /// Takes what was sent out of [origin]'s draft, whichever draft the input
  /// shows now: [without] is that draft without it.
  Future<void> takeOutSent(
    ComposerDraftContext origin,
    String Function(String snapshot) without,
  ) async {
    if (_disposed) return;
    final key = composerDraftKey(origin);
    final current = _context;
    if (current != null && composerDraftKey(current) == key) {
      final shown = _controller.snapshotDraft();
      final left = without(shown);
      if (left == shown) return;
      final covered = _covered;
      if (!(left.isEmpty && covered != null
          ? _open(covered)
          : _restore(left))) {
        return;
      }
      _revision++;
      _edited = true;
      _prefill = null;
      await _save();
      return;
    }
    final kept = _memory[_slot(origin)];
    if (kept == null) return;
    final left = coverDraft(without(kept.shown), kept.covered);
    _memory[_slot(origin)] = uncoverDraft(left);
    if (!origin.temporary) await _write(origin, left);
  }

  Future<void> markSent(
    ComposerDraftContext origin,
    String sentSnapshot,
  ) async {
    if (!_disposed &&
        _context != null &&
        composerDraftKey(_context!) == composerDraftKey(origin)) {
      await _save();
    }
    final kept = _memory[_slot(origin)];
    if (!_disposed && kept?.shown != sentSnapshot) return;
    try {
      await origin.store?.clearIfUnchanged(
        origin.scope,
        origin.chatId,
        sentSnapshot,
      );
    } catch (error) {
      // The message is sent, whatever becomes of its draft.
      _logFailure('sent-draft-clear-failed', error);
    }
    if (kept != null && _memory[_slot(origin)] == kept) {
      _memory[_slot(origin)] = uncoverDraft(kept.covered ?? '');
    }
  }

  Future<void> flush() async {
    if (_disposed) return;
    final context = _context;
    await _save();
    await context?.store?.flush();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    final write = flush();
    _disposed = true;
    _failureSaid?.cancel();
    _version++;
    _controller.removeListener(_changed);
    await write;
    _memory.clear();
  }
}
