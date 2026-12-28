import 'dart:async';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// Deletes the recordings that sign-outs left before they took them along, and
/// says how many it deleted. One goes only where it is certain that nobody
/// finds it any more: its account is neither saved nor stored here, and no
/// stored note of any account is the one it was made for. Throws, with none of
/// them deleted, where that can't be told. What a sign-out put out of reach
/// ([NoteAudioUploadStore.finishRemovals]) goes in any case.
final removeLeftNoteRecordingsProvider = Provider<Future<int> Function()>((
  ref,
) {
  return () async {
    final store = ref.read(noteAudioUploadStoreProvider);
    if (store == null) return 0;
    await store.finishRemovals();
    // First: an account is saved before anything is recorded in it.
    final found = await store.readable();
    if (found.isEmpty) return 0;
    final saved = await ref
        .read(optimizedStorageServiceProvider)
        .getOpenWebUiRegistryStrict();
    final stored = await ref.read(databaseManagerProvider).storedNotes();
    final accounts = {
      for (final account in saved.accounts) account.id,
      ...stored.serverIds,
    };
    var removed = 0;
    for (final recording in found) {
      if (recording.isOfAny(accounts) ||
          stored.noteIds.contains(recording.noteId)) {
        continue;
      }
      try {
        await store.remove(recording);
        removed++;
      } catch (error) {
        DebugLogger.warning(
          'left-recording-not-removed',
          scope: 'notes/audio',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
    return removed;
  };
});

/// Runs [removeLeftNoteRecordingsProvider] once, when the start is long over.
/// The host keeps it alive.
final leftNoteRecordingsCleanupProvider = Provider<void>((ref) {
  if (ref.watch(noteAudioUploadStoreProvider) == null) return;
  final timer = Timer(const Duration(minutes: 1), () async {
    try {
      final removed = await ref.read(removeLeftNoteRecordingsProvider)();
      if (removed == 0) return;
      DebugLogger.info(
        'left-recordings-removed',
        scope: 'notes/audio',
        data: {'count': removed},
      );
    } catch (error) {
      DebugLogger.warning(
        'left-recordings-kept',
        scope: 'notes/audio',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  });
  ref.onDispose(timer.cancel);
});
