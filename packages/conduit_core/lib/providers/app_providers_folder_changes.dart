part of 'app_providers.dart';

/// A change to folder [id] that the server was asked for and has not answered.
final class _FolderChange {
  _FolderChange.of(this.id, this.part, Folder Function(Folder folder) change)
    : apply = ((folders) => [
        for (final folder in folders) folder.id == id ? change(folder) : folder,
      ]);

  _FolderChange.delete(this.id, Set<String> subtree)
    : part = 'folder',
      apply = ((folders) {
        // Also what has come into it since.
        final gone = {...subtree, ...folderSubtree(folders, id)};
        return [
          for (final folder in folders)
            if (!gone.contains(folder.id)) folder,
        ];
      });

  final String id;

  /// What of the folder it changes.
  final String part;
  final List<Folder> Function(List<Folder> folders) apply;
  final answered = Completer<void>();
}

/// By the account's database, in the order asked. The list shows them over what is
/// stored, whatever is read meanwhile; nothing of them is stored before the server
/// has taken it.
final Expando<List<_FolderChange>> _folderChanges = Expando('folder-changes');

List<Folder> _foldersAsAsked(AppDatabase? db, List<Folder> folders) {
  for (final change
      in (db == null ? null : _folderChanges[db]) ?? const <_FolderChange>[]) {
    folders = change.apply(folders);
  }
  return folders;
}

/// Counts each change asked for, and each refused: a host that sends its windows
/// the folders does so then.
final foldersShownOtherwiseProvider =
    NotifierProvider<FoldersShownOtherwise, int>(FoldersShownOtherwise.new);

class FoldersShownOtherwise extends Notifier<int> {
  @override
  int build() => 0;

  void _count() => state++;
}

final Expando<List<Folder>> _foldersBeingMade = Expando('folders-being-made');

/// Stands for each folder that the account's server is asked to make. Not among
/// [foldersProvider]'s, as everything there can be opened and filled.
final foldersBeingMadeProvider =
    NotifierProvider<FoldersBeingMade, List<Folder>>(FoldersBeingMade.new);

class FoldersBeingMade extends Notifier<List<Folder>> {
  @override
  List<Folder> build() {
    final db = ref.watch(appDatabaseProvider);
    return [...?(db == null ? null : _foldersBeingMade[db])];
  }

  @override
  bool updateShouldNotify(List<Folder> previous, List<Folder> next) =>
      !const ListEquality<Folder>().equals(previous, next);

  Future<T> _during<T>(
    OpenWebUiAccountHold account,
    String name,
    String? parentId,
    Future<T> Function() make,
  ) async {
    final db = account.database;
    if (db == null) return make();
    final folder = Folder(
      id: '$kFolderBeingMadePrefix${const Uuid().v4()}',
      name: name,
      parentId: parentId,
    );
    final all = _foldersBeingMade[db] ??= [];
    void show() {
      if (account.isCurrent) ref.invalidateSelf();
    }

    all.add(folder);
    show();
    try {
      return await make();
    } finally {
      all.remove(folder);
      show();
    }
  }
}

/// [folders] for a list that is only looked at, with [made]
/// ([foldersBeingMadeProvider]) in their places. The server's own can be read
/// before it says that it made it: it has one folder of a name (in any case) in
/// each place, so that one is it.
List<Folder> foldersWithThoseBeingMade(
  List<Folder> folders,
  List<Folder> made,
) {
  if (made.isEmpty) return folders;
  String? parentOf(Folder folder) =>
      folder.parentId?.isEmpty ?? true ? null : folder.parentId;
  (String?, String) place(Folder folder) =>
      (parentOf(folder), folder.name.toLowerCase());
  final taken = {
    for (final folder in folders)
      if (!folder.shared) place(folder),
  };
  final ids = {for (final folder in folders) folder.id};
  return [
    ...folders,
    for (final folder in made)
      if ((parentOf(folder) == null || ids.contains(parentOf(folder))) &&
          taken.add(place(folder)))
        folder,
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}
