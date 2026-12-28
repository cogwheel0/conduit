import 'dart:io';

import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show keptFilesDirectoryName;
import 'package:path/path.dart' as p;

/// Lets the core keep the files of unsent messages under the user data
/// directory. The desktop has no share sheet and no picker of its own.
final class DaemonKeptFiles extends NoNativeShareStaging {
  DaemonKeptFiles(this._directories);

  final PathsPort _directories;
  Future<Directory?>? _marked;

  /// They stay on this computer: their folder is marked as left out of Time
  /// Machine's backups. Without that mark none are kept.
  @override
  Future<Directory?> keptRoot() async {
    final root = await (_marked ??= _mark());
    if (root == null) _marked = null;
    return root;
  }

  Future<Directory?> _mark() async {
    final root = await _directories.applicationSupport();
    if (!Platform.isMacOS) return root;
    final folder = Directory(p.join(root.path, keptFilesDirectoryName));
    try {
      await folder.create(recursive: true);
      final marked = await Process.run('/usr/bin/xattr', [
        '-wx',
        'com.apple.metadata:com_apple_backup_excludeItem',
        _backupd,
        folder.path,
      ]);
      return marked.exitCode == 0 ? root : null;
    } on IOException {
      return null;
    }
  }

  /// The property list that macOS itself writes for `isExcludedFromBackup`:
  /// the string `com.apple.backupd`, in hexadecimal. (`tmutil` would ask for
  /// Full Disk Access.)
  static const _backupd =
      '62706c69737430305f1011636f6d2e6170706c652e6261636b757064'
      '08000000000000010100000000000000010000000000000000000000000000001c';
}
