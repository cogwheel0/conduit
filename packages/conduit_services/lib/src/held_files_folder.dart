import 'dart:io';

/// Makes the folder one service keeps people's files in until their message
/// goes, and deletes what runs that ended without letting go left behind.
///
/// Each folder is one process's: it holds a file that process keeps locked,
/// and the system lets the lock go when the process ends, however it ends.
/// So a folder whose lock is free was left behind.
final class HeldFilesFolders {
  HeldFilesFolders(
    this.prefix, {
    Directory? root,
    Future<void> Function()? beforeOwned,
  }) : _root = root,
       _beforeOwned = beforeOwned;

  /// What the names of this service's folders start with.
  final String prefix;

  /// Where they are made, and swept: the system's temporary folder unless
  /// given.
  final Directory? _root;

  /// Waited for between making a folder and taking its lock: a test's gate.
  final Future<void> Function()? _beforeOwned;

  /// The file in each folder its process holds locked while it runs.
  static const String _ownerName = '.owner';

  /// The folders held in this process: a file lock tells processes apart,
  /// not services in one process, so a sweep skips these itself.
  static final Set<String> _live = <String>{};

  /// A folder being made, under a name no sweep takes: it is renamed to
  /// [prefix] only once its lock is held, so an unlocked folder of that name
  /// was left by a process that has ended. One a process ended in while
  /// making holds no file, only its lock's.
  String get _makingPrefix => '.${prefix}new-';

  Directory get _parent => _root ?? Directory.systemTemp;

  Future<int>? _swept;

  /// A new folder, locked, once the leftovers are gone.
  Future<HeldFilesFolder> make() async {
    Directory? making;
    RandomAccessFile? owner;
    try {
      await sweepLeftovers();
      making = await _parent.createTemp(_makingPrefix);
      owner = await File(_inside(making.path, _ownerName))
          .open(mode: FileMode.write);
      await _beforeOwned?.call();
      await owner.lock(FileLock.exclusive);
      final suffix = _nameOf(making).substring(_makingPrefix.length);
      final directory = await making.rename(
        _inside(_parent.path, '$prefix$suffix'),
      );
      _live.add(directory.path);
      return HeldFilesFolder._(directory, owner);
    } on Object {
      try {
        await owner?.close();
        await making?.delete(recursive: true);
      } on Object {
        // Gone already: nothing of a file was in it.
      }
      rethrow;
    }
  }

  /// Sweeps once a run: begun by the host as it starts, and finished before
  /// [make] makes a folder.
  Future<void> sweepLeftovers() => _swept ??= _sweep();

  /// Deletes each folder of this [prefix] that has its lock file and whose
  /// lock no live process holds. A link is no folder of ours, wherever it
  /// points, and another user's folder cannot be opened.
  Future<int> _sweep() async {
    var removed = 0;
    List<FileSystemEntity> entries;
    try {
      entries = await _parent.list(followLinks: false).toList();
    } on Object {
      return 0;
    }
    for (final entry in entries) {
      if (entry is! Directory ||
          !_nameOf(entry).startsWith(prefix) ||
          _live.contains(entry.path)) {
        continue;
      }
      final owner = _inside(entry.path, _ownerName);
      RandomAccessFile? handle;
      try {
        if (await FileSystemEntity.type(owner, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        handle = await File(owner).open(mode: FileMode.append);
        await handle.lock(FileLock.exclusive);
      } on Object {
        // Held by a live run, or not one of ours as it stands: left alone.
        await handle?.close();
        continue;
      }
      await handle.close();
      try {
        await _remove(entry);
        removed++;
      } on Object {
        // Gone already, or still in use: the next run tries again.
      }
    }
    return removed;
  }

  /// Deletes [folder], its lock file last: without that no sweep takes it for
  /// one of ours, so files a delete cut short leaves behind would stay.
  static Future<void> _remove(Directory folder) async {
    for (final entry in await folder.list(followLinks: false).toList()) {
      if (_nameOf(entry) == _ownerName) continue;
      try {
        await entry.delete(recursive: true);
      } on Object {
        // The others go all the same; what is left is looked for below.
      }
    }
    final left = await folder.list(followLinks: false).toList();
    if (left.any((entry) => _nameOf(entry) != _ownerName)) {
      throw FileSystemException('Not emptied', folder.path);
    }
    await folder.delete(recursive: true);
  }

  static String _nameOf(FileSystemEntity entry) =>
      entry.uri.pathSegments.where((s) => s.isNotEmpty).last;

  static String _inside(String folder, String name) =>
      '$folder${Platform.pathSeparator}$name';
}

/// A folder [HeldFilesFolders.make] made, this process's while it is held.
final class HeldFilesFolder {
  HeldFilesFolder._(this.directory, this._owner);

  final Directory directory;

  /// Locked while this process holds the folder.
  final RandomAccessFile _owner;

  /// No longer holds the folder, gone or not.
  Future<void> letGo() {
    HeldFilesFolders._live.remove(directory.path);
    return _owner.close();
  }

  /// Deletes the folder with everything in it.
  Future<void> delete() async {
    await letGo();
    await HeldFilesFolders._remove(directory);
  }
}
