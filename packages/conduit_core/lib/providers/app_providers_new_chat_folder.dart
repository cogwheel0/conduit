part of 'app_providers.dart';

/// The folder the Open WebUI account in use wants its new chats in, as chosen
/// on this device: its id, or null for none. [newChatFolderProvider] says
/// whether it can take them.
class NewChatFolderChoice extends Notifier<String?> {
  StreamSubscription<RemapEvent>? _ids;

  @override
  String? build() {
    ref.watch(activePersonProvider);
    ref.onDispose(() {
      unawaited(_ids?.cancel());
      _ids = null;
    });
    if (!PreferencesStore.isReady) {
      // The settings open the store, and change once it is.
      ref.watch(appSettingsProvider);
      return null;
    }
    final chosen = PreferencesStore.getString(
      scopedPreferenceReadKey(PreferenceKeys.newChatFolder),
    );
    if (chosen == null || chosen.isEmpty) return null;
    _followId();
    return chosen;
  }

  Future<void> choose(String? folderId) async {
    final key = scopedPreferenceWriteKey(PreferenceKeys.newChatFolder);
    state = folderId;
    if (folderId != null) _followId();
    try {
      await PreferencesStore.putOrKeep(key, folderId);
    } catch (_) {
      if (ref.mounted) ref.invalidateSelf();
      rethrow;
    }
  }

  /// A folder made offline gets another id from the server.
  void _followId() {
    _ids ??= ref.read(syncEngineProvider.notifier).remapEvents.listen((event) {
      if (event.entityKind == 'folder' && event.fromId == state) {
        unawaited(
          choose(event.toId).catchError((Object error) {
            // The old id goes on being read as the new one in this run.
            DebugLogger.warning(
              'new-chat-folder-not-followed',
              scope: 'folders/new-chats',
              data: {'errorType': error.runtimeType.toString()},
            );
          }),
        );
      }
    });
  }
}

final newChatFolderChoiceProvider =
    NotifierProvider<NewChatFolderChoice, String?>(NewChatFolderChoice.new);

/// The folder new chats start in: the one chosen, while the account has it and
/// may add to it. Null when they start outside every folder.
final newChatFolderProvider = Provider<String?>((ref) {
  final chosen = ref.watch(newChatFolderChoiceProvider);
  if (chosen == null || !ref.watch(foldersAvailableProvider)) return null;
  final folders = ref.watch(foldersProvider).value ?? const <Folder>[];
  final engine = ref.read(syncEngineProvider.notifier);
  // While the folder's id changes, the list and the choice can be a step apart.
  final now = engine.folderIdNow(chosen);
  final takesChats = folders.any(
    (folder) => engine.folderIdNow(folder.id) == now && folder.canWrite,
  );
  return takesChats ? now : null;
});
