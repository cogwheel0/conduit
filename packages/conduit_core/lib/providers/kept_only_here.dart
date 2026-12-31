import 'dart:async';

import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart'
    show noteAudioUploadStoreProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// Whether there are chats and notes that no server has, on this device alone:
/// a sign-out that takes them deletes them for good.
///
/// The state is what signing out of everything would delete, as [read] last
/// found it, for a question that is built before it is asked.
final keptOnlyHereProvider = NotifierProvider<KeptOnlyHereReader, KeptOnlyHere>(
  KeptOnlyHereReader.new,
);

/// How long a question waits for the answer.
final keptOnlyHereLimitProvider = Provider<Duration>(
  (_) => const Duration(seconds: 3),
);

class KeptOnlyHereReader extends Notifier<KeptOnlyHere> {
  @override
  KeptOnlyHere build() => (chats: false, notes: false);

  /// What signing out of everything would delete: the chats of Direct
  /// connections and Apple's models, the earlier messages of copied Hermes
  /// chats, and what any Open WebUI server never got.
  Future<KeptOnlyHere> read() async {
    final found = await _orAll(() async {
      final chats = await ref.read(deviceChatsExistProvider)();
      final unsent = await _neverSent();
      return (chats: chats || unsent.chats, notes: unsent.notes);
    });
    if (ref.mounted) state = found;
    return found;
  }

  /// What signing out of every account would delete, where what the device
  /// itself keeps stays.
  Future<KeptOnlyHere> ofAccounts() => _orAll(_neverSent);

  /// What signing out of Open WebUI account [accountId] would delete.
  Future<KeptOnlyHere> ofAccount(String accountId) => _orAll(
    () => _neverSent(accountId),
  );

  /// A recording that waits for its note is part of a note.
  Future<KeptOnlyHere> _neverSent([String? accountId]) async {
    final unsent = await ref
        .read(databaseManagerProvider)
        .neverSent(serverId: accountId);
    final recordings = ref.read(noteAudioUploadStoreProvider);
    return (
      chats: unsent.chats,
      notes:
          unsent.notes ||
          await recordings?.holds(serverId: accountId) == true,
    );
  }

  /// Not known is said as if there were some: the user can still look.
  Future<KeptOnlyHere> _orAll(Future<KeptOnlyHere> Function() look) async {
    try {
      return await look().timeout(ref.read(keptOnlyHereLimitProvider));
    } catch (error) {
      DebugLogger.warning(
        'kept-only-here-unread',
        scope: 'auth/sign-out',
        data: {'errorType': error.runtimeType.toString()},
      );
      return (chats: true, notes: true);
    }
  }
}
