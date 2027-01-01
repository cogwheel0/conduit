import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/held_for_account.dart';
import 'package:conduit_core/providers/unanswered_changes.dart';
import 'package:conduit_core/providers/unanswered_deletes.dart';
import 'package:conduit_core/providers/unanswered_switches.dart';
import 'package:conduit_core/features/librechat/models/librechat_prompts.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/models/answer_failure.dart' show AnswerErrorCode;

/// The signed-in LibreChat user's memories and whether the assistant may use
/// them.
@immutable
final class LibreChatMemoryState {
  const LibreChatMemoryState({required this.memories, required this.enabled});

  final LibreChatMemories memories;

  /// The user's own switch (`personalization.memories`), on unless they
  /// turned it off.
  final bool enabled;
}

final libreChatMemoriesProvider =
    AsyncNotifierProvider<LibreChatMemoriesController, LibreChatMemoryState>(
      LibreChatMemoriesController.new,
    );

/// Reads and edits the signed-in LibreChat user's memories. Every change is
/// read back from the server, which owns the token budget and the keys.
class LibreChatMemoriesController extends AsyncNotifier<LibreChatMemoryState>
    with HeldForAccount<LibreChatMemoryState> {
  /// The one switch there is, on [_switchOf]'s server.
  static const _own = 'memories';
  var _switch = UnansweredSwitches<String>();
  LibreChatApiService? _switchOf;

  /// The memories being deleted, by key, on [_switchOf]'s server.
  var _deletes = _noDeletes();

  /// What [_switchOf]'s server said, and the memories being saved over it.
  var _saves = UnansweredChanges<LibreChatMemories>();

  /// Over once every save asked for so far is answered.
  Future<void> _saved = Future.value();

  /// By the key that a memory is shown under while it is saved: the one that the server
  /// has it under once that is answered, or null for none. A key that is taken stays
  /// that of the memory that has it, whatever is tried over it.
  final _keys = <String, Future<String?>>{};

  Future<String?> _keyAtServer(String key) => _keys[key] ?? Future.value(key);

  static UnansweredDeletes<String, LibreChatMemory> _noDeletes() =>
      UnansweredDeletes((memory) => memory.key);

  @override
  Future<LibreChatMemoryState> build() async {
    startForAccount();
    final api = ref.watch(libreChatApiServiceProvider);
    if (!identical(api, _switchOf)) {
      _switchOf = api;
      _switch = UnansweredSwitches();
      _deletes = _noDeletes();
      _saves = UnansweredChanges();
      _saved = Future.value();
      _keys.clear();
    }
    if (api == null) {
      return const LibreChatMemoryState(
        memories: LibreChatMemories(),
        enabled: true,
      );
    }
    final building = ref;
    final saves = _saves;
    final answers = saves.answers;
    final results = await Future.wait<Object?>([
      api.memories(),
      api.currentUser(),
    ]);
    final personalization =
        (results[1]! as LibreChatUser).raw['personalization'];
    final read = LibreChatMemories.fromJson(
      results[0]! as Map<String, dynamic>,
    );
    // One asked for before a save that has been answered since is read again
    // ([_reload]), and says nothing of it.
    if (building.mounted && answers == saves.answers) saves.read(read);
    return LibreChatMemoryState(
      memories: _left(saves.shown ?? read),
      enabled: _switch.shown(
        _own,
        personalization is! Map || personalization['memories'] != false,
      ),
    );
  }

  /// Saves the memory [key] with [value]. [originalKey] names the memory
  /// being edited, which may be renamed to [key]; null adds a new one.
  /// Shown at once, and as it was again where the server refuses it (a duplicate
  /// key, the token limit), which throws what it said.
  Future<void> save({
    String? originalKey,
    required String key,
    required String value,
  }) async {
    final api = _requireApi();
    final draft = LibreChatMemoryDraft(
      originalKey: originalKey,
      key: key,
      value: value,
    );
    final saves = _saves;
    bool still() => ref.mounted && identical(saves, _saves);
    final before = originalKey == null
        ? Future<String?>.value()
        : _keyAtServer(originalKey);
    final shows = saves.shown?.canSave(draft) ?? false;
    final saving = saves.change<void>(
      over: (shown) => shown.saving(draft),
      send: () async {
        final at = await before;
        await (at == null
            ? api.createMemory(draft.key, draft.value)
            : api.updateMemory(
                at,
                draft.value,
                newKey: draft.key == at ? null : draft.key,
              ));
      },
      taken: (said, _) => said?.saving(draft),
      shows: () {
        final (current, shown) = (state.value, saves.shown);
        if (!still() || current == null || shown == null) return;
        state = AsyncData(
          LibreChatMemoryState(
            memories: _left(shown),
            enabled: current.enabled,
          ),
        );
      },
    );
    _saved = saving.then((_) {}, onError: (Object _) {});
    final named = shows
        ? _keys[draft.key] = saving.then(
            (_) => draft.key,
            onError: (Object _) => before,
          )
        : null;
    try {
      await saving;
    } finally {
      if (named != null && identical(_keys[draft.key], named)) {
        _keys.remove(draft.key);
      }
      // Also refused: an answer that never came leaves it open what the server has.
      if (still()) await _reload();
    }
  }

  /// Deletes the memory [key]: gone at once, and back in its place where that is
  /// refused, which throws. One that is just being added or renamed is deleted once
  /// that is answered, under the key it has then.
  Future<void> delete(String key) async {
    final api = _requireApi();
    final deletes = _deletes;
    final named = _keyAtServer(key);
    bool still() => ref.mounted && identical(deletes, _deletes);
    Future<void> leave(String key, Future<void> Function() send) =>
        deletes.press(
          key,
          send: send,
          shows: () {
            final current = state.value;
            if (!still() || current == null) return;
            final left = _left(current.memories);
            state = AsyncData(
              LibreChatMemoryState(
                memories: left.having(deletes.back(key, left.memories)),
                enabled: current.enabled,
              ),
            );
          },
        );
    try {
      await leave(key, () async {
        await _saved;
        final at = await named;
        if (at == null) return;
        Future<void> send() => api.deleteMemory(at);
        await (at == key ? send() : leave(at, send));
      });
    } finally {
      // Also refused: an answer that never came leaves it open what the server has.
      if (still()) await _reload();
    }
  }

  LibreChatMemories _left(LibreChatMemories memories) =>
      memories.having(_deletes.left(memories.memories));

  /// Shown at once, and as it was again where that is refused, which throws. Answers
  /// whether it was not turned once more since.
  Future<bool> setEnabled(bool enabled) async {
    final api = _requireApi();
    final switches = _switch;
    bool still() => ref.mounted && identical(switches, _switch);
    try {
      return await switches.press(
        _own,
        enabled,
        said: state.value?.enabled ?? !enabled,
        send: (on) async {
          await api.setMemoriesEnabled(on);
          return on;
        },
        shows: (on) {
          final current = state.value;
          if (!still() || current == null) return;
          state = AsyncData(
            LibreChatMemoryState(memories: current.memories, enabled: on),
          );
        },
      );
    } finally {
      // A read a save or delete started before this may still be on its way
      // with the old setting: read again, after the change, in its place.
      if (still()) await _reload();
    }
  }

  /// Reads the list again after a write the server accepted, without
  /// waiting on it: a read that fails (and is retried) shows on the page,
  /// while the write itself reports success, so it is not tried again.
  Future<void> _reload() async {
    ref.invalidateSelf();
    future.ignore();
  }

  LibreChatApiService _requireApi() =>
      ref.read(libreChatApiServiceProvider) ??
      (throw const LibreChatApiException(
        message: 'The LibreChat account is not signed in.',
        reason: AnswerErrorCode.signedOut,
      ));
}
