import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/held_for_account.dart';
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
  var _deletes = UnansweredDeletes<String>();

  @override
  Future<LibreChatMemoryState> build() async {
    startForAccount();
    final api = ref.watch(libreChatApiServiceProvider);
    if (!identical(api, _switchOf)) {
      _switchOf = api;
      _switch = UnansweredSwitches();
      _deletes = UnansweredDeletes();
    }
    if (api == null) {
      return const LibreChatMemoryState(
        memories: LibreChatMemories(),
        enabled: true,
      );
    }
    final results = await Future.wait<Object?>([
      api.memories(),
      api.currentUser(),
    ]);
    final personalization =
        (results[1]! as LibreChatUser).raw['personalization'];
    return LibreChatMemoryState(
      memories: _left(
        LibreChatMemories.fromJson(results[0]! as Map<String, dynamic>),
      ),
      enabled: _switch.shown(
        _own,
        personalization is! Map || personalization['memories'] != false,
      ),
    );
  }

  /// Saves the memory [key] with [value]. [originalKey] names the memory
  /// being edited, which may be renamed to [key]; null adds a new one.
  /// Throws what the server said when it refuses (a duplicate key, the token
  /// limit).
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
    if (originalKey == null) {
      await api.createMemory(draft.key, draft.value);
    } else {
      await api.updateMemory(originalKey, draft.value, newKey: draft.newKey);
    }
    await _reload();
  }

  /// Deletes the memory [key]: gone at once, and back in its place where that is
  /// refused, which throws.
  Future<void> delete(String key) async {
    final api = _requireApi();
    final deletes = _deletes;
    bool still() => ref.mounted && identical(deletes, _deletes);
    final before = state.value?.memories.memories ?? const <LibreChatMemory>[];
    final at = before.indexWhere((memory) => memory.key == key);
    try {
      await deletes.press(
        key,
        send: () => api.deleteMemory(key),
        shows: () {
          final current = state.value;
          if (!still() || current == null || at < 0) return;
          final left = _left(current.memories);
          state = AsyncData(
            LibreChatMemoryState(
              memories:
                  deletes.isOut(key) ||
                      left.memories.any((memory) => memory.key == key)
                  ? left
                  : left.having([
                      ...left.memories.take(at),
                      before[at],
                      ...left.memories.skip(at),
                    ]),
              enabled: current.enabled,
            ),
          );
        },
      );
    } finally {
      // Also refused: an answer that never came leaves it open what the server has.
      if (still()) await _reload();
    }
  }

  LibreChatMemories _left(LibreChatMemories memories) => memories.having([
    for (final memory in memories.memories)
      if (!_deletes.isOut(memory.key)) memory,
  ]);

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
