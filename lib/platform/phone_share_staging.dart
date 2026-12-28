import 'dart:io';

import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show keptFilesDirectoryName;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

/// The phone's [ShareStagingPort].
///
/// On iOS it asks the share-receiver channel where the extension's container is. The
/// validation is deliberately kept here with the channel: a path that comes
/// from outside the app is checked for shape and existence before anything
/// treats it as a directory to adopt files from.
class PhoneShareStaging implements ShareStagingPort {
  PhoneShareStaging({required this.stagingDirectoryName});

  static const MethodChannel _channel = MethodChannel(
    'conduit/share_receiver_text',
  );

  /// The directory name the native side is expected to hand back.
  final String stagingDirectoryName;

  Directory? _cached;

  @override
  Future<Directory?> cacheRoot() => getTemporaryDirectory();

  @override
  Future<Directory?> keptRoot() async {
    Directory? root;
    try {
      return root = await (_kept ??= _keptRoot());
    } finally {
      // It failed: asked again for the next file.
      if (root == null) _kept = null;
    }
  }

  Future<Directory?>? _kept;

  /// These files stay on this device: Android leaves them out of a transfer by
  /// `data_extraction_rules.xml`, and an iPhone out of its backup by a mark on
  /// their folder. Without that mark none are kept.
  static Future<Directory?> _keptRoot() async {
    final root = await getApplicationSupportDirectory();
    if (!Platform.isIOS) return root;
    try {
      final marked = await _channel.invokeMethod<bool>('leaveOutOfBackup', {
        'path': path.join(root.path, keptFilesDirectoryName),
      });
      return marked == true ? root : null;
    } on Exception {
      return null;
    }
  }

  @override
  Future<Directory?> nativeStagingRoot() async {
    if (!Platform.isIOS) return null;
    final cached = _cached;
    if (cached != null) return cached;

    final rawPath = await _channel.invokeMethod<String>(
      'shareStagingDirectoryPath',
    );
    if (rawPath == null || rawPath.trim().isEmpty) {
      throw const FileSystemException('Native share staging root unavailable');
    }
    final normalized = path.normalize(path.absolute(rawPath));
    if (path.basename(normalized) != stagingDirectoryName) {
      throw const FileSystemException('Native share staging root is invalid');
    }
    final root = Directory(normalized);
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FileSystemException(
        'Native share staging root is not usable',
      );
    }
    _cached = root;
    return root;
  }
}
