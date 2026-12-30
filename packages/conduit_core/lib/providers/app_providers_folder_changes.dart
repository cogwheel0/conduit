part of 'app_providers.dart';

/// A change to folder [id] that the server was asked for and has not answered.
final class _FolderChange {
  _FolderChange.of(this.id, this.part, Folder Function(Folder folder) change)
    : apply = ((folders) => [
        for (final folder in folders) folder.id == id ? change(folder) : folder,
      ]);

  /// [asked] is what the server was asked to delete, once it was: a list read
  /// meanwhile can have the folder itself gone already.
  _FolderChange.delete(this.id, Set<String> asked)
    : part = 'folder',
      apply = ((folders) {
        final gone = {...asked, ...folderSubtree(folders, id)};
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

/// Whether the account of [db] is the one in charge, be it in another session
/// than the one that asked: its list shows what was asked for.
bool _isInCharge(ProviderContainer container, AppDatabase? db) {
  try {
    return identical(db, container.read(appDatabaseProvider));
  } catch (_) {
    // The next account's, which could not open.
    return false;
  }
}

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

  /// Shows it while [make] runs, until the server's own is listed: from then on
  /// that one is it, whatever it is renamed to or wherever it is moved. [make]
  /// can ask whether it was.
  Future<T> _during<T>(
    OpenWebUiAccountHold account,
    String name,
    String? parentId,
    Future<T> Function(bool Function() wasListed) make,
  ) async {
    final db = account.database;
    if (db == null) return make(() => false);
    final folder = Folder(
      id: '$kFolderBeingMadePrefix${const Uuid().v4()}',
      name: name,
      parentId: parentId,
    );
    final all = _foldersBeingMade[db] ??= [];
    void show() {
      if (ref.mounted) ref.invalidateSelf();
    }

    all.add(folder);
    show();
    // One there already can still be stored under the name that a rename on its
    // way takes from it.
    final before = {
      for (final other
          in ref.container.read(foldersProvider.notifier)._stored ??
              const <Folder>[])
        other.id,
    };
    final listed = ref.container.listen(foldersProvider, (_, _) {
      final folders = ref.container.read(foldersProvider.notifier)._stored;
      if (folders == null ||
          !_isInCharge(ref.container, db) ||
          !folders.any(
            (other) =>
                !before.contains(other.id) && _isSamePlace(other, folder),
          )) {
        return;
      }
      if (all.remove(folder)) show();
    });
    try {
      return await make(() => !all.contains(folder));
    } finally {
      listed.close();
      all.remove(folder);
      show();
    }
  }
}

String? _parentOf(Folder folder) =>
    folder.parentId?.isEmpty ?? true ? null : folder.parentId;

bool _isSamePlace(Folder listed, Folder made) =>
    !listed.shared &&
    _parentOf(listed) == _parentOf(made) &&
    listed.name.toLowerCase() == made.name.toLowerCase();

/// [folders] for a list that is only looked at, with [made]
/// ([foldersBeingMadeProvider]) in their places. The server's own can be read
/// before it says that it made it: it has one folder of a name (in any case) in
/// each place, so that one is it.
List<Folder> foldersWithThoseBeingMade(
  List<Folder> folders,
  List<Folder> made,
) {
  if (made.isEmpty) return folders;
  final ids = {for (final folder in folders) folder.id};
  return [
    ...folders,
    for (final (index, folder) in made.indexed)
      if ((_parentOf(folder) == null || ids.contains(_parentOf(folder))) &&
          ![
            ...folders,
            ...made.take(index),
          ].any((other) => _isSamePlace(other, folder)))
        folder,
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}
