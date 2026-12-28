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
Future<({String? id, bool known})> folderOfAccount(
  dynamic ref,
  String? folderId,
) async {
  folderId = _folderIdNow(ref, folderId);
  if (folderId == null || folderId.isEmpty) return (id: null, known: true);
  try {
    final folders = await ref.read(foldersProvider.future) as List<Folder>;
    if (folders.any((folder) => folder.id == folderId)) {
      return (id: folderId, known: true);
    }
    // The list is empty after a failed read too, and without the account's
    // store. The store itself says whether the folder is gone.
    final store = _readAppDatabaseOrNull(ref);
    if (store == null) return (id: null, known: false);
    // One deleted here is still in it until the server has deleted it too.
    final stored = await store.foldersDao.getFolder(folderId);
    final there = stored != null && !stored.deleted;
    return (id: there ? folderId : null, known: true);
  } catch (_) {
    return (id: null, known: false);
  }
}

/// [folderId] while a new chat can be made in it, else null: once the account
/// in charge has it no more, or may not add to it. What asks for it can have
/// known it before that. It stays where the folders can't be read.
Future<String?> folderForNewChat(dynamic ref, String? folderId) async {
  final (:id, :known) = await folderOfAccount(ref, folderId);
  if (!known) return folderId;
  if (id == null) return null;
  final folders = await ref.read(foldersProvider.future) as List<Folder>;
  final readOnly = folders.any((folder) => folder.id == id && !folder.canWrite);
  return readOnly ? null : id;
}
