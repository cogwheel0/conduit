import 'dart:async';

import 'package:conduit_core/utils/debug_logger.dart';

import 'composer_draft_context.dart';

/// An editor owns the rendering and serialization of mentions. The binding
/// compares its opaque snapshots and decides which changes may be applied.
abstract interface class ComposerDraftInput {
  String snapshotDraft();
  bool restoreDraft(String snapshot);

  /// Puts [snapshot] above what the input holds, keeping both. False, with
  /// nothing changed, for a snapshot it cannot read.
  bool restoreDraftAbove(String snapshot);
  void replacePlainText(String text);
  void addListener(void Function() listener);
  void removeListener(void Function() listener);
}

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
  final _memory = <ComposerDraftKey, String>{};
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
  bool _failureShown = false;

  /// Drafts whose stored text could not be read. Nothing is written over one
  /// until it has been: what is typed meanwhile stays in [_memory].
  final _unread = <ComposerDraftKey>{};

  /// The [_version] a read before saving is under way for.
  int? _readingBeforeSave;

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
      if (!_disposed) unawaited(_save());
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

  bool _restore(String snapshot, {bool above = false}) {
    _restoring = true;
    try {
      final restored = above
          ? _controller.restoreDraftAbove(snapshot)
          : _controller.restoreDraft(snapshot);
      _observed = _controller.snapshotDraft();
      return restored;
    } finally {
      _restoring = false;
    }
  }

  Future<void> bind(
    ComposerDraftContext next, {
    bool reload = false,
    bool preserveInput = false,
    bool remapped = false,
  }) async {
    _requested = next;
    final version = ++_version;
    await _bind(
      next,
      version: version,
      reload: reload,
      preserveInput: preserveInput,
      remapped: remapped,
    );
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
    final nextKey = composerDraftKey(next);
    final sameKey = previous != null && composerDraftKey(previous) == nextKey;
    final ready = !_loading && !_loadFailed;
    final edited = _edited;
    final snapshot = _controller.snapshotDraft();
    final prefill = _prefill;
    if (!sameKey) _prefill = null;
    // Back on a draft a prefill left, the input shows that draft again.
    _movedFrom.remove(nextKey);
    if (previous != null) {
      if (!_unread.contains(composerDraftKey(previous))) {
        unawaited(_save());
      } else if (edited) {
        // Read below, or on the next visit; never both here and there.
        _memory[composerDraftKey(previous)] = snapshot;
      }
      if (sameKey &&
          !previous.temporary &&
          next.temporary &&
          !_unread.contains(nextKey)) {
        unawaited(_write(previous, ''));
      }
    }
    _context = next;
    _queued = null;
    _loading = false;
    _loadFailed = !remapped && _unread.contains(nextKey);
    _failureShown = false;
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
        _memory.remove(composerDraftKey(previous));
        final unread = _unread.remove(composerDraftKey(previous));
        if (revision == _revision && !edited) {
          if (!_restore(saved ?? '')) {
            throw const FormatException('Invalid local draft');
          }
          _memory[nextKey] = _observed;
          _queued = saved ?? '';
        } else if (unread) {
          _unread.add(nextKey);
          _loadFailed = true;
        }
      } catch (error) {
        _logFailure('draft-move-failed', error);
        if (_current(next, version)) {
          _noteUnread(nextKey, error);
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
      _memory.remove(previousKey);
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
    final modeChanged = sameKey && previous.temporary != next.temporary;
    if (!reload &&
        ((previous == null && snapshot.isNotEmpty) ||
            (sameKey &&
                (edited ||
                    modeChanged ||
                    (previous.store != null && ready))))) {
      _edited = edited || snapshot.isNotEmpty;
      await _save();
      return;
    }
    _edited = false;
    final unread = _unread.contains(nextKey);
    _restore(unread ? _memory[nextKey] ?? '' : '');
    _loadFailed = false;
    _loading = true;
    final revision = _revision;
    final cached = reload || unread ? null : _memory[nextKey];
    try {
      final saved = cached ?? await next.store?.read(next.scope, next.chatId);
      if (!_current(next, version)) return;
      _unread.remove(nextKey);
      if (unread && _controller.snapshotDraft().isNotEmpty) {
        if (saved != null) _restore(saved, above: true);
        _edited = true;
      } else if (revision == _revision) {
        if (!_restore(saved ?? '')) {
          throw const FormatException('Invalid local draft');
        }
        if (next.store != null || cached != null) {
          _memory[nextKey] = _observed;
        }
        _queued = cached == null ? saved ?? '' : null;
      }
    } catch (error) {
      _logFailure('draft-read-failed', error);
      _noteUnread(nextKey, error);
      if (_current(next, version)) {
        _loadFailed = true;
        if (_controller.snapshotDraft().isNotEmpty) _edited = true;
        _report(next, loading: true);
        // The notice leaves by itself: the first edit that still cannot be
        // saved says it again, with its Retry.
        _failureShown = false;
      }
    } finally {
      if (_current(next, version)) {
        _loading = false;
        if (!_loadFailed && (_edited || cached != null)) {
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
    final snapshot = _controller.snapshotDraft();
    if (_unread.contains(composerDraftKey(context)) &&
        context.store != null &&
        !_loading) {
      _memory[composerDraftKey(context)] = snapshot;
      return _readBeforeSaving(context);
    }
    if (snapshot == _queued) return;
    _memory[composerDraftKey(context)] = snapshot;
    _queued = snapshot;
    if (context.store != null) await _write(context, snapshot);
  }

  void _noteUnread(ComposerDraftKey key, Object error) {
    // Read, but not a draft: there is nothing in it to keep.
    if (error is! FormatException) _unread.add(key);
  }

  /// The input was edited while its stored draft is still unread: reads it
  /// first, and puts it above what was typed.
  Future<void> _readBeforeSaving(ComposerDraftContext context) async {
    final version = _version;
    // Left already: what was typed waits in memory for the next visit.
    if (context != _requested || _readingBeforeSave == version) return;
    _readingBeforeSave = version;
    final String? saved;
    try {
      saved = await context.store?.read(context.scope, context.chatId);
    } catch (error) {
      _logFailure('draft-read-failed', error);
      if (_current(context, version)) _report(context, loading: true);
      return;
    } finally {
      if (_readingBeforeSave == version) _readingBeforeSave = null;
    }
    if (!_current(context, version)) return;
    _unread.remove(composerDraftKey(context));
    _loadFailed = false;
    _failureShown = false;
    if (saved != null) {
      _restore(saved, above: true);
      _revision++;
      _prefill = null;
    }
    _edited = true;
    onBound?.call();
    await _save();
  }

  Future<void> _write(ComposerDraftContext context, String snapshot) async {
    final write = ++_writes;
    try {
      await context.store?.save(context.scope, context.chatId, snapshot);
      if (context == _context) _failureShown = false;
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
    if (_failureShown) return;
    _failureShown = true;
    onFailure(loading, () {
      if (_disposed || context != _context || context != _requested) return;
      _failureShown = false;
      if (loading && !_edited) {
        unawaited(bind(context, reload: true));
      } else {
        unawaited(_save());
      }
    });
  }

  /// Replaces [target]'s input with [text] once any pending switch to [target]
  /// has saved the outgoing chat. Drops the prefill if the composer has moved
  /// on to another chat. Until it is edited, the text moves with the input
  /// from one new chat to another that [follows] accepts.
  Future<bool> applyPrefill(
    ComposerDraftContext target,
    String text, {
    bool Function(ComposerDraftContext current)? matchesTarget,
    bool Function(ComposerDraftContext next)? follows,
  }) async {
    // Let pending provider binds finish saving any outgoing input first.
    await Future<void>.value();
    while (!_disposed && _requested != null && _requested != _context) {
      await Future<void>.value();
    }
    if (_disposed) return false;
    final current = _context;
    if (current == null || _requested != current) return false;
    final matches =
        matchesTarget?.call(current) ??
        (current.temporary == target.temporary &&
            composerDraftKey(current) == composerDraftKey(target));
    if (!matches) return false;
    _restoring = true;
    try {
      _controller.replacePlainText(text);
      _observed = _controller.snapshotDraft();
    } finally {
      _restoring = false;
    }
    _prefill = follows == null ? null : (snapshot: _observed, follows: follows);
    _revision++;
    _edited = true;
    _loadFailed = _unread.contains(composerDraftKey(current));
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
        _memory[key] = nextSnapshot;
        await _save();
        return true;
      }
    }
    if ((_memory[key] ?? expectedSnapshot) != expectedSnapshot) return false;
    _memory[key] = nextSnapshot;
    if (!origin.temporary && !_unread.contains(key)) {
      await _write(origin, nextSnapshot);
    }
    return true;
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
    final key = composerDraftKey(origin);
    if (!_disposed && _memory[key] != sentSnapshot) return;
    if (origin.store != null) {
      await origin.store!.clearIfUnchanged(
        origin.scope,
        origin.chatId,
        sentSnapshot,
      );
    }
    if (_memory[key] == sentSnapshot) _memory[key] = '';
  }

  Future<void> flush() async {
    if (_disposed) return;
    final context = _context;
    await _save();
    // The app is leaving the screen, and a notice shown before it with it.
    _failureShown = false;
    await context?.store?.flush();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    final write = flush();
    _disposed = true;
    _version++;
    _controller.removeListener(_changed);
    await write;
    _memory.clear();
  }
}
