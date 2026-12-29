part of 'chat_providers.dart';

/// The folder [chat]'s requests name: a temporary one's own. The server reads
/// a stored chat's from the chat, and has none for a temporary one.
Future<String?> _temporaryChatFolderId(dynamic ref, Conversation? chat) async =>
    isUnstoredChat(chat)
    ? (await folderOfAccount(ref, chat?.folderId)).id
    : null;

/// The id [folderId] has now ([SyncEngine.folderIdNow]).
String? _folderIdNow(dynamic ref, String? folderId) => folderId == null
    ? null
    : (ref.read(syncEngineProvider.notifier) as SyncEngine).folderIdNow(
        folderId,
      );

/// Whether the new chat on show is still that of folder [draftFolderId]'s page
/// ([newChatDraftFolderProvider]), wherever its chat goes: by the ids
/// both have now, as whoever put the draft's folder back may hold the old one.
bool _draftIsInFolder(dynamic ref, String? draftFolderId) =>
    _folderIdNow(ref, ref.read(newChatDraftFolderProvider) as String?) ==
    _folderIdNow(ref, draftFolderId);

/// [folderId] while the account in charge has that folder, else null. A
/// temporary chat can outlast its folder, and one on a device's own model the
/// account it was started under. Not [known] when the account's folders cannot
/// be read: then nobody can say whose the folder is, or that it is gone.
Future<({String? id, bool known, bool canWrite})> folderOfAccount(
  dynamic ref,
  String? folderId,
) async {
  folderId = _folderIdNow(ref, folderId);
  const gone = (id: null, known: true, canWrite: false);
  const unknown = (id: null, known: false, canWrite: false);
  if (folderId == null || folderId.isEmpty) return gone;
  try {
    final folders = await ref.read(foldersProvider.future) as List<Folder>;
    final listed = folders.where((folder) => folder.id == folderId).firstOrNull;
    if (listed != null) {
      return (id: folderId, known: true, canWrite: listed.canWrite);
    }
    // The list is empty after a failed read too, and without the account's
    // store. The store itself says whether the folder is gone.
    final store = _readAppDatabaseOrNull(ref);
    if (store == null) return unknown;
    // One deleted here is still in it until the server has deleted it too.
    final stored = await store.foldersDao.getFolder(folderId);
    if (stored == null || stored.deleted) return gone;
    final canWrite = folderFromRow(stored).canWrite;
    return (id: folderId, known: true, canWrite: canWrite);
  } catch (_) {
    return unknown;
  }
}

/// [folderId] while a new chat can be made in it, else null: once the account
/// in charge has it no more, or may not add to it. What asks for it can have
/// known it before that. It stays where the folders can't be read.
Future<String?> folderForNewChat(dynamic ref, String? folderId) async {
  final folder = await folderOfAccount(ref, folderId);
  if (!folder.known) return folderId;
  return folder.canWrite ? folder.id : null;
}

/// How long a message or a call waits for the folder of its new chat to be asked
/// for its model.
const kFolderModelWait = Duration(seconds: 5);

/// The folder the new chat goes in is being asked for its model.
final class FolderModelLookup {
  FolderModelLookup._(this._counts);

  /// Whether its answer would still be taken: not once a model was picked.
  final bool Function() _counts;
  final _done = Completer<void>();
}

/// The lookup under way, or null. Until it is over, the model shown is not yet
/// the new chat's.
final folderModelLookupProvider =
    NotifierProvider<FolderModelLookups, FolderModelLookup?>(
      FolderModelLookups.new,
    );

class FolderModelLookups extends Notifier<FolderModelLookup?> {
  @override
  FolderModelLookup? build() => null;

  Future<void> _during(
    bool Function() counts,
    Future<void> Function() look,
  ) async {
    final lookup = state = FolderModelLookup._(counts);
    try {
      await look();
    } finally {
      lookup._done.complete();
      if (ref.mounted && identical(state, lookup)) state = null;
    }
  }
}

/// Waits until the new chat's folder has said its model, for [kFolderModelWait]
/// at most: it throws then, and the model shown is the one. Null when nobody
/// asks the folder, or a model was picked meanwhile.
Future<void> Function()? folderModelToCome(ChatModelRead read) {
  final lookup = read(folderModelLookupProvider);
  return lookup == null || !lookup._counts()
      ? null
      : () => lookup._done.future.timeout(kFolderModelWait);
}
