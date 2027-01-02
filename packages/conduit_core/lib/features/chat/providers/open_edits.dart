import 'dart:async';
import 'dart:convert';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatSessionHandleProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/utils/debug_logger.dart';

import '../composer/composer_draft_context.dart';

/// What is typed in the edit of a sent message, until it is saved or cancelled.
typedef OpenEdit = ({
  String words,

  /// Its save is on its way: no editor shows it.
  bool saving,
});

/// Whose edits they are, and where: a LibreChat account keeps its id from one
/// session to the next.
typedef OpenEditsPlace = (ComposerDraftKey box, Object? libreChat);

/// The open edits of chats and channels, by where the message box beside them keeps
/// its draft, and by message. They are stored where that draft is, and go with it.
final openEditsProvider =
    NotifierProvider<OpenEdits, Map<OpenEditsPlace, Map<String, OpenEdit>>>(
      OpenEdits.new,
    );

/// The edits open in the chat on screen.
final openChatEditsProvider = Provider.autoDispose<Map<String, OpenEdit>>((
  ref,
) {
  final box = ref.watch(composerDraftContextProvider);
  scheduleMicrotask(() {
    if (ref.mounted) unawaited(ref.read(openEditsProvider.notifier).bring(box));
  });
  ref.watch(openEditsProvider);
  return ref.read(openEditsProvider.notifier).of(box);
});

/// For messages [ids] of the open chat that are being deleted: lets go of what is
/// typed over them, once they are.
void Function() forgetsEditsOf(dynamic ref, List<String> ids) {
  final edits = ref.read(openEditsProvider.notifier) as OpenEdits;
  if (edits._held.isEmpty) return () {};
  final box = ref.read(composerDraftContextProvider) as ComposerDraftContext;
  return () {
    for (final id in ids) {
      edits.forget(box, id);
    }
  };
}

class OpenEdits extends Notifier<Map<OpenEditsPlace, Map<String, OpenEdit>>> {
  final _brought = <OpenEditsPlace, Future<void>>{};
  final _toStore = <OpenEditsPlace>{};
  Object? _libreChat;

  @override
  Map<OpenEditsPlace, Map<String, OpenEdit>> build() {
    _libreChat =
        ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? ref.watch(libreChatSessionHandleProvider)
        : null;
    final epoch = ref.watch(openWebUiAuthSessionEpochProvider);
    // Another session's words are nobody's here. What is still to be written goes
    // after that.
    bool stays(OpenEditsPlace place) =>
        _toStore.contains(place) ||
        identical(place.$2, _libreChat) &&
            switch (place.$1.owner.session) {
              null => true,
              (_, final session) => identical(session, epoch),
              final session => identical(session, epoch),
            };
    _brought.removeWhere((place, _) => !stays(place));
    return _held = {
      for (final MapEntry(key: place, :value) in _held.entries)
        if (stays(place)) place: value,
    };
  }

  OpenEditsPlace _at(ComposerDraftContext box) => (composerDraftKey(box), _libreChat);

  /// The state, also for a write whose turn comes after the end.
  Map<OpenEditsPlace, Map<String, OpenEdit>> _held = const {};

  Map<String, OpenEdit> of(ComposerDraftContext box) =>
      _held[_at(box)] ?? const {};

  /// Brings what an earlier run left in [box].
  Future<void> bring(ComposerDraftContext box) =>
      _brought[_at(box)] ??= _bring(box);

  Future<void> _bring(ComposerDraftContext box) async {
    final store = box.store;
    if (store == null || box.temporary) return;
    final key = _at(box);
    try {
      final stored = await store.readEdits(box.scope, box.chatId);
      if (stored == null || !ref.mounted) return;
      if (jsonDecode(stored) case final Map<String, dynamic> words) {
        _set(key, {
          for (final MapEntry(key: id, :value) in words.entries)
            if (value is String) id: (words: value, saving: false),
          // Typed since.
          ...?_held[key],
        });
      }
    } catch (error) {
      unawaited(_brought.remove(key));
      _log('open-edits-not-read', error);
    }
  }

  /// [words] are in the editor of message [id].
  void type(ComposerDraftContext box, String id, String words) =>
      _put(box, id, (words: words, saving: false));

  /// Message [id]'s edit is saved: it waits here, in case that is refused.
  void saving(ComposerDraftContext box, String id, String words) =>
      _put(box, id, (words: words, saving: true));

  /// The save of [id]'s edit was refused, unless another was begun since.
  void refused(ComposerDraftContext box, String id) {
    final edit = of(box)[id];
    if (edit == null || !edit.saving) return;
    _put(box, id, (words: edit.words, saving: false));
  }

  /// [id]'s edit was taken, and nothing typed since.
  void taken(ComposerDraftContext box, String id) {
    if (of(box)[id]?.saving ?? false) forget(box, id);
  }

  /// Message [id]'s edit was cancelled, or the message deleted.
  void forget(ComposerDraftContext box, String id) {
    if (!of(box).containsKey(id)) return;
    _set(_at(box), {...of(box)}..remove(id));
    unawaited(_store(box));
  }

  void _put(ComposerDraftContext box, String id, OpenEdit edit) {
    if (of(box)[id] == edit) return;
    _set(_at(box), {...of(box), id: edit});
    unawaited(_store(box));
  }

  void _set(OpenEditsPlace key, Map<String, OpenEdit> edits) {
    state = _held = edits.isEmpty
        ? ({..._held}..remove(key))
        : {..._held, key: edits};
  }

  /// Stores what [box] has when its turn comes: one write for what is typed until
  /// then.
  Future<void> _store(ComposerDraftContext box) async {
    final store = box.store;
    final key = _at(box);
    if (store == null || box.temporary || !_toStore.add(key)) return;
    // What is stored there is not lost under what is typed first.
    await bring(box);
    try {
      await store.writeEdits(box.scope, box.chatId, () {
        _toStore.remove(key);
        final edits = _held[key] ?? const {};
        return edits.isEmpty
            ? ''
            : jsonEncode({
                for (final MapEntry(key: id, :value) in edits.entries)
                  id: value.words,
              });
      });
    } catch (error) {
      _toStore.remove(key);
      _log('open-edits-not-stored', error);
    }
  }

  static void _log(String what, Object error) => DebugLogger.warning(
    what,
    scope: 'chat/edit',
    data: {'errorType': error.runtimeType.toString()},
  );
}
