import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:conduit_core/conduit_core.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/utils/debug_logger.dart';

const shareStagingDirectoryName = 'conduit-shared-intents';

/// Where the native chat page copies what its pickers picked
/// (`StagedPicks.directoryName` in `ios/ConduitScreens`).
const nativePickStagingDirectoryName = 'conduit-native-picks';

/// Where [takePickedFile] puts what the system's pickers picked.
const _pickedFilesDirectoryName = 'conduit-picked-files';

/// Where files lie that a draft may name, in the app's own storage
/// ([ShareStagingPort.keptRoot]).
const keptFilesDirectoryName = 'conduit-unsent-files';
const _ownedTemporaryStagingDirectories = {
  keptFilesDirectoryName,
  shareStagingDirectoryName,
  _pickedFilesDirectoryName,
  'conduit-native-paste',
  'conduit-app-intents',
  nativePickStagingDirectoryName,
};

/// Staging roots used by pre-upgrade builds. Recognized only when deleting so
/// files staged before the rename can still be reclaimed; new staging and
/// ownership classification never treat them as active roots.
const _legacyOwnedTemporaryStagingDirectories = {
  'shared-incoming',
  'shared-intents',
};

const _deletableTemporaryStagingDirectories = {
  ..._ownedTemporaryStagingDirectories,
  ..._legacyOwnedTemporaryStagingDirectories,
};
final _uuidPrefixedFileName = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}-',
);
final _convertedUploadDirectoryName = RegExp(r'^conduit_img_[A-Za-z0-9_-]+$');
const _convertedUploadFileName = 'converted.jpg';
const _uuid = Uuid();

typedef StagingFileDelete = Future<void> Function(File file);
typedef StagingDirectoryDelete = Future<void> Function(Directory directory);
typedef StagingFileDeletePreAdmission = Future<void> Function(File file);
typedef StagingFileDeleteAdmission = bool Function(File file);
typedef TerminalAttachmentCleanup = Future<bool> Function(String filePath);
typedef NativeShareStagingRootResolver = Future<Directory?> Function();
typedef IncomingSharedFileStageResult = ({File file, bool copied});

/// Opaque, one-use authority to unlink one exact plugin-emitted source.
final class IncomingSharedSourceDeletionLease {
  IncomingSharedSourceDeletionLease._({
    required this.sourcePath,
    required this.trustedRoot,
    required this.resolvedSourcePath,
    required this.snapshot,
  });

  final String sourcePath;
  final Directory trustedRoot;
  final String resolvedSourcePath;
  final FileStat snapshot;
  bool _consumed = false;
}

enum ShareStagingFileCleanupResult { notOwned, removed, failed }

/// Whether a path is definitely owned by Conduit's staging pipeline.
///
/// [indeterminate] is deliberately distinct from [notOwned]. In particular,
/// an iOS App Group lookup can fail while the referenced file is still owned;
/// terminal queue rows must survive that uncertainty so cleanup can retry.
enum ShareStagingPathOwnership { notOwned, owned, indeterminate }

typedef _ShareStagingPathResolution = ({
  ShareStagingPathOwnership ownership,
  String? path,
});

/// Whether [filePath] is an app-owned, regular staging file directly inside
/// one of Conduit's exact temporary staging roots.
///
/// This deliberately resolves symbolic links. A UUID-looking name or a
/// matching directory component elsewhere on disk is not proof of ownership.
Future<bool> isShareStagingPath(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  return await _resolveOwnedStagingFile(
        filePath,
        additionalTrustedRoots: additionalTrustedRoots,
        nativeStagingRootResolver: nativeStagingRootResolver,
      ) !=
      null;
}

Future<ShareStagingPathOwnership> classifyShareStagingPath(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  final resolution = await _resolveOwnedStagingFileWithStatus(
    filePath,
    additionalTrustedRoots: additionalTrustedRoots,
    nativeStagingRootResolver: nativeStagingRootResolver,
  );
  return resolution.ownership;
}

Future<bool> isAppIntentStagingPath(String filePath) async {
  return await resolveAppIntentStagingFile(filePath) != null;
}

Future<File?> resolveAppIntentStagingFile(String filePath) async {
  final resolved = await _resolveOwnedStagingFile(
    filePath,
    allowedDirectoryNames: const {'conduit-app-intents'},
  );
  return resolved == null ? null : File(resolved);
}

Future<File> stageIncomingSharedFile(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  final result = await stageIncomingSharedFileWithResult(
    filePath,
    additionalTrustedRoots: additionalTrustedRoots,
    nativeStagingRootResolver: nativeStagingRootResolver,
  );
  return result.file;
}

/// Stages an incoming file and reports whether this call created a new copy.
///
/// Transactional callers can defer [deletePluginSourceAfterCopy] until after
/// publishing ownership of every staged attachment. That keeps the original
/// retryable if a later file in the same payload fails to stage.
Future<IncomingSharedFileStageResult> stageIncomingSharedFileWithResult(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  bool deletePluginSourceAfterCopy = true,
}) async {
  final normalized = path.normalize(filePath);
  final resolution = await _resolveOwnedStagingFileWithStatus(
    normalized,
    additionalTrustedRoots: additionalTrustedRoots,
    nativeStagingRootResolver: nativeStagingRootResolver,
  );
  switch (resolution.ownership) {
    case ShareStagingPathOwnership.owned:
      return (file: File(resolution.path!), copied: false);
    case ShareStagingPathOwnership.indeterminate:
      throw const FileSystemException(
        'Share staging ownership could not be determined',
      );
    case ShareStagingPathOwnership.notOwned:
      break;
  }

  final source = File(normalized);
  final stagingDirectory = await _ensureOwnedTemporaryStagingDirectory(
    shareStagingDirectoryName,
  );

  final destination = File(
    path.join(
      stagingDirectory.path,
      '${_uuid.v4()}-${_safeStagingFileName(path.basename(normalized))}',
    ),
  );
  try {
    await source.copy(destination.path);
  } catch (error, stackTrace) {
    // `File.copy` may leave a partial destination. Transactional callers do
    // not receive the path when it throws, so clean it up here.
    try {
      if (await destination.exists()) {
        await destination.delete();
      }
    } catch (cleanupError) {
      DebugLogger.warning(
        'partial-share-stage-cleanup-failed',
        scope: 'share/cleanup',
        data: {'errorType': cleanupError.runtimeType.toString()},
      );
    }
    Error.throwWithStackTrace(error, stackTrace);
  }
  if (deletePluginSourceAfterCopy) {
    await _deletePluginCacheRootFileIfSafe(normalized);
  }
  return (file: destination, copied: true);
}

/// How long a picked or shared file that nothing deleted is kept, as after a
/// crash.
const _stagedFileAge = Duration(days: 7);

/// Gives a file from one of the system's pickers a path of its own, deleted
/// with its attachment. A picker may hand out one path twice, and an upload is
/// known by its path. The picker's copy in one of the app's own temporary
/// directories is moved, which costs nothing for a large video; any other file
/// is copied by the system, and stays.
///
/// It lies in the app's own storage, where a draft can name it; where there is
/// none, or no room, in a temporary folder.
Future<File> takePickedFile(String filePath) async {
  if (await _keptFilesDirectory() case final kept?) {
    try {
      return await _takeInto(kept, filePath);
    } on FileSystemException {
      // The temporary folder may be on another volume.
    }
  }
  return _takeInto(
    await _ensureOwnedTemporaryStagingDirectory(_pickedFilesDirectoryName),
    filePath,
  );
}

Future<Directory?> _keptFilesDirectory() async {
  try {
    final root = await ShareStagingPort.hostDefault.keptRoot();
    return root == null
        ? null
        : await _ensureOwnedTemporaryStagingDirectory(
            keptFilesDirectoryName,
            under: root,
          );
  } on Exception catch (error) {
    // The platform may fail to say where that is, too: it is as without one.
    DebugLogger.warning(
      'kept-files-unavailable',
      scope: 'attachments/cleanup',
      data: {'errorType': error.runtimeType.toString()},
    );
    return null;
  }
}

/// The name of [filePath] in the app's own storage, if it lies there.
Future<String?> keptFileName(String filePath) async {
  final kept = await _keptFilesDirectory();
  return kept != null &&
          await _resolveRegularFileDirectlyUnderRoot(filePath, kept) != null
      ? path.basename(filePath)
      : null;
}

/// The file [name] in the app's own storage, whether or not it is there still.
Future<File?> keptFile(String name) async {
  final kept = await _keptFilesDirectory();
  return kept == null ? null : File(path.join(kept.path, path.basename(name)));
}

/// Copies [filePath] into the app's own storage. Null where that can't be done:
/// nothing of it is kept then.
Future<String?> keepCopyOf(String filePath) async {
  final kept = await _keptFilesDirectory();
  if (kept == null) return null;
  final target = _ownPathIn(kept, filePath);
  try {
    await _copyWhole(File(filePath), target);
    return path.basename(target);
  } on FileSystemException {
    return null;
  }
}

/// Writes [bytes], a file called [name], into the app's own storage, and gives
/// the name of that copy, told before the first byte with [begins]. Null where
/// none is kept. What fails leaves nothing.
Future<String?> keepBytes(
  String name,
  Stream<List<int>> bytes, {
  void Function(String kept)? begins,
}) async {
  final kept = await _keptFilesDirectory();
  if (kept == null) return null;
  final target = File(_ownPathIn(kept, name));
  begins?.call(path.basename(target.path));
  try {
    // A request's bytes are a Stream<Uint8List>, which a file's sink refuses.
    await bytes.cast<List<int>>().pipe(target.openWrite());
  } on Object {
    if (await target.exists()) await target.delete();
    rethrow;
  }
  return path.basename(target.path);
}

final _onTheirWay = <String>{};

/// Runs [store], which writes files with [keepBytes], telling each as it begins, and
/// then stores what names them. No sweep takes one of them before that.
Future<void> storeKeptFiles(
  Future<void> Function(void Function(String kept) begins) store,
) async {
  final names = <String>{};
  try {
    await store((kept) {
      names.add(kept);
      _onTheirWay.add(kept);
    });
  } finally {
    _onTheirWay.removeAll(names);
  }
}

String _ownPathIn(Directory directory, String filePath) => path.join(
  directory.path,
  '${_uuid.v4()}-${_safeStagingFileName(path.basename(filePath))}',
);

Future<File> _copyWhole(File source, String target) async {
  try {
    return await source.copy(target);
  } on FileSystemException {
    final partial = File(target);
    if (await partial.exists()) await partial.delete();
    rethrow;
  }
}

Future<File> _takeInto(Directory directory, String filePath) async {
  final source = File(path.normalize(path.absolute(filePath)));
  final target = _ownPathIn(directory, source.path);
  final hostCache = await ShareStagingPort.hostDefault.cacheRoot();
  final cache = await hostCache?.resolveSymbolicLinks();
  final resolved = await source.resolveSymbolicLinks();
  final inCache = cache != null && path.isWithin(cache, resolved);
  final temp = await Directory.systemTemp.resolveSymbolicLinks();
  if (inCache || path.isWithin(temp, resolved)) {
    try {
      final moved = await source.rename(target);
      if (inCache) await _deletePickersFolder(resolved, cache);
      return moved;
    } on FileSystemException {
      // Copied below.
    }
  }
  return _copyWhole(source, target);
}

/// Deletes the folder in [cache] that a picker made for the one file at
/// [picked], unless something else is in it.
Future<void> _deletePickersFolder(String picked, String cache) async {
  final folder = path.dirname(picked);
  if (path.equals(folder, cache)) return;
  try {
    await Directory(folder).delete();
  } on FileSystemException {
    // Not empty.
  }
}

/// Deletes the files that pickers and the share sheet brought, and an earlier
/// run left behind, or an earlier version of the app, which deleted none that
/// Android had shared and left the pickers' own copies.
///
/// In the app's own storage every file from before [runBegan] goes, and one of
/// this run that a draft has [named]; elsewhere one after a week. One [inUse]
/// stays. Those that a stored upload or draft still names stay,
/// however old: [storedNames] gives their names, asked only when there is
/// something to delete, and where it fails nothing goes.
Future<void> sweepStagedFiles({
  required Future<Set<String>> Function() storedNames,
  required DateTime runBegan,
  Set<String> named = const {},
  bool Function(String filePath)? inUse,
  DateTime? now,
}) async {
  bool needed(String filePath) =>
      _onTheirWay.contains(path.basename(filePath)) ||
      (inUse?.call(filePath) ?? false);
  final before = (now ?? DateTime.now()).subtract(_stagedFileAge);
  final temp = Directory.systemTemp.path;
  try {
    final cache = (await ShareStagingPort.hostDefault.cacheRoot())?.path;
    // As the plugin names it: a folder in it for each pick.
    final picker = cache == null ? null : path.join(cache, 'file_picker');
    final kept = (await _keptFilesDirectory())?.path;
    final old = [
      for (final folder in [
        ?kept,
        path.join(temp, _pickedFilesDirectoryName),
        path.join(temp, shareStagingDirectoryName),
        if (cache != null) path.join(cache, shareStagingDirectoryName),
        ?picker,
      ])
        if (await FileSystemEntity.type(folder, followLinks: false) ==
            FileSystemEntityType.directory)
          await for (final entry in Directory(folder)
              .list(recursive: true, followLinks: false))
            if (entry is File &&
                (folder == kept && named.contains(path.basename(entry.path)) ||
                    (await entry.stat()).changed.isBefore(
                      folder == kept ? runBegan : before,
                    )) &&
                !needed(entry.path))
              entry,
    ];
    if (old.isEmpty) return;
    final stored = await storedNames();
    for (final file in old) {
      // One can be wanted again since it was listed.
      if (stored.contains(path.basename(file.path)) || needed(file.path)) {
        continue;
      }
      await file.delete();
      if (picker != null && path.isWithin(picker, file.path)) {
        await _deletePickersFolder(file.path, picker);
      }
    }
  } catch (error) {
    DebugLogger.warning(
      'staged-files-not-swept',
      scope: 'attachments/cleanup',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// Issues a one-use deletion lease after resolving a regular direct child of a
/// root that the caller has already established as plugin-owned.
Future<IncomingSharedSourceDeletionLease?>
createIncomingSharedSourceDeletionLease(
  String pluginEmittedSourcePath, {
  required Directory trustedPluginRoot,
}) async {
  final normalized = path.normalize(path.absolute(pluginEmittedSourcePath));
  final resolved = await _resolveRegularFileDirectlyUnderRoot(
    normalized,
    trustedPluginRoot,
  );
  if (resolved == null) return null;
  final snapshot = await File(resolved).stat();
  if (snapshot.type != FileSystemEntityType.file) return null;
  return IncomingSharedSourceDeletionLease._(
    sourcePath: normalized,
    trustedRoot: trustedPluginRoot,
    resolvedSourcePath: resolved,
    snapshot: snapshot,
  );
}

/// Deletes only through an unconsumed, exact-source plugin ownership lease.
/// Passing a path (the legacy generic call shape) deliberately remains a no-op.
Future<bool> deleteIncomingSharedSourceIfSafe(
  Object sourceAuthority, {
  StagingFileDelete? deleteFile,
}) async {
  if (sourceAuthority is! IncomingSharedSourceDeletionLease ||
      sourceAuthority._consumed) {
    return false;
  }
  sourceAuthority._consumed = true;
  final sourcePath = sourceAuthority.sourcePath;
  try {
    final type = await FileSystemEntity.type(sourcePath, followLinks: false);
    if (type == FileSystemEntityType.notFound) return true;
    if (type != FileSystemEntityType.file) return false;
    final resolved = await _resolveRegularFileDirectlyUnderRoot(
      sourcePath,
      sourceAuthority.trustedRoot,
    );
    if (resolved == null ||
        !path.equals(resolved, sourceAuthority.resolvedSourcePath)) {
      return false;
    }

    final current = await File(sourcePath).stat();
    if (!_sameIncomingSourceSnapshot(current, sourceAuthority.snapshot)) {
      return false;
    }
    final file = File(sourcePath);
    if (deleteFile != null) {
      await deleteFile(file);
    } else {
      // No await between this final non-link/snapshot admission and unlink.
      final finalType = FileSystemEntity.typeSync(
        sourcePath,
        followLinks: false,
      );
      final finalStat = file.statSync();
      if (finalType != FileSystemEntityType.file ||
          !_sameIncomingSourceSnapshot(finalStat, sourceAuthority.snapshot)) {
        return false;
      }
      file.deleteSync();
    }
  } catch (_) {
    // Recheck for platform APIs that throw after completing the unlink.
  }
  try {
    return await FileSystemEntity.type(sourcePath, followLinks: false) ==
        FileSystemEntityType.notFound;
  } on FileSystemException {
    return false;
  }
}

bool _sameIncomingSourceSnapshot(FileStat first, FileStat second) {
  return first.type == second.type &&
      first.size == second.size &&
      first.mode == second.mode &&
      first.modified == second.modified &&
      first.changed == second.changed;
}

Future<void> deleteShareStagingFile(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  StagingFileDeletePreAdmission? beforeDeleteAdmission,
  StagingFileDeleteAdmission? canDelete,
}) async {
  await deleteShareStagingFileWithResult(
    filePath,
    additionalTrustedRoots: additionalTrustedRoots,
    nativeStagingRootResolver: nativeStagingRootResolver,
    beforeDeleteAdmission: beforeDeleteAdmission,
    canDelete: canDelete,
  );
}

/// Deletes an owned staging file and reports whether its durable reference can
/// safely be discarded.
///
/// Deletion errors are followed by an on-disk recheck: a platform API may throw
/// after completing the unlink, while a file that remains must keep its queue
/// row so cleanup can be retried on a later launch.
Future<ShareStagingFileCleanupResult> deleteShareStagingFileWithResult(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  StagingFileDelete? deleteFile,
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  StagingFileDeletePreAdmission? beforeDeleteAdmission,
  StagingFileDeleteAdmission? canDelete,
}) async {
  // Deletion additionally recognizes legacy pre-upgrade staging roots so files
  // staged by older builds can still be reclaimed. Staging/classification keep
  // using only the active owned roots.
  final resolution = await _resolveOwnedStagingFileWithStatus(
    filePath,
    allowedDirectoryNames: _deletableTemporaryStagingDirectories,
    additionalTrustedRoots: additionalTrustedRoots,
    nativeStagingRootResolver: nativeStagingRootResolver,
  );
  switch (resolution.ownership) {
    case ShareStagingPathOwnership.notOwned:
      return ShareStagingFileCleanupResult.notOwned;
    case ShareStagingPathOwnership.indeterminate:
      DebugLogger.warning(
        'staging-file-ownership-resolution-incomplete',
        scope: 'share/cleanup',
      );
      return ShareStagingFileCleanupResult.failed;
    case ShareStagingPathOwnership.owned:
      break;
  }
  final ownedPath = resolution.path!;

  Object? deleteError;
  try {
    final type = await FileSystemEntity.type(ownedPath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return ShareStagingFileCleanupResult.removed;
    }
    if (type != FileSystemEntityType.file) {
      return ShareStagingFileCleanupResult.failed;
    }

    final ownedFile = File(ownedPath);
    if (beforeDeleteAdmission != null) {
      await beforeDeleteAdmission(ownedFile);
    }
    if (canDelete != null && !canDelete(ownedFile)) {
      // A newer generation now owns this exact pathname. The retired caller's
      // durable reference is safe to discard even though the replacement file
      // deliberately remains on disk.
      return ShareStagingFileCleanupResult.removed;
    }
    if (deleteFile != null) {
      await deleteFile(ownedFile);
    } else {
      // No await is permitted between the final generation admission above
      // and the pathname unlink: an async dispatch could otherwise run after
      // a replacement generation re-stages different bytes at the same path.
      ownedFile.deleteSync();
    }
  } catch (error) {
    deleteError = error;
  }

  final FileSystemEntityType remainingType;
  try {
    remainingType = await FileSystemEntity.type(ownedPath, followLinks: false);
  } on FileSystemException catch (error) {
    DebugLogger.warning(
      'staged-file-delete-recheck-failed',
      scope: 'share/cleanup',
      data: {'errorType': error.runtimeType.toString()},
    );
    return ShareStagingFileCleanupResult.failed;
  }
  if (remainingType == FileSystemEntityType.notFound) {
    return ShareStagingFileCleanupResult.removed;
  }

  DebugLogger.warning(
    'staged-file-delete-incomplete',
    scope: 'share/cleanup',
    data: {
      if (deleteError != null) 'errorType': deleteError.runtimeType.toString(),
    },
  );
  return ShareStagingFileCleanupResult.failed;
}

/// Cleans a terminal attachment path owned by Conduit's upload pipeline.
///
/// Besides the UUID staging roots, image conversion creates a dedicated
/// `conduit_img_*/converted.jpg` directory. Restored terminal queue rows can
/// point directly at that conversion file, so the directory must be removed
/// before the durable row is pruned. Unrelated paths are never deleted and are
/// safe for the queue to forget.
Future<bool> cleanupTerminalAttachmentFile(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  StagingFileDelete? deleteFile,
  StagingDirectoryDelete? deleteDirectory,
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  StagingFileDeletePreAdmission? beforeDeleteAdmission,
  StagingFileDeleteAdmission? canDelete,
}) async {
  final stagingResult = await deleteShareStagingFileWithResult(
    filePath,
    additionalTrustedRoots: additionalTrustedRoots,
    deleteFile: deleteFile,
    nativeStagingRootResolver: nativeStagingRootResolver,
    beforeDeleteAdmission: beforeDeleteAdmission,
    canDelete: canDelete,
  );
  switch (stagingResult) {
    case ShareStagingFileCleanupResult.removed:
      return true;
    case ShareStagingFileCleanupResult.failed:
      return false;
    case ShareStagingFileCleanupResult.notOwned:
      return _deleteConvertedUploadDirectory(
        filePath,
        deleteFile: deleteFile,
        deleteDirectory: deleteDirectory,
        beforeDeleteAdmission: beforeDeleteAdmission,
        canDelete: canDelete,
      );
  }
}

/// Resolves an upload-conversion artifact only when it is the exact regular
/// `converted.jpg` file inside a resolved, direct `conduit_img_*` child of the
/// system temporary directory. Links and lookalike directory trees are
/// rejected.
Future<File?> resolveConvertedUploadFile(String filePath) async {
  final normalized = path.normalize(path.absolute(filePath));
  if (path.basename(normalized) != _convertedUploadFileName) return null;

  final parentPath = path.dirname(normalized);
  if (!_convertedUploadDirectoryName.hasMatch(path.basename(parentPath))) {
    return null;
  }
  final systemTempPath = path.normalize(
    path.absolute(Directory.systemTemp.path),
  );
  if (!path.equals(path.dirname(parentPath), systemTempPath)) return null;

  final resolved = await _resolveRegularFileDirectlyUnderRoot(
    normalized,
    Directory(parentPath),
    requireRootDirectlyUnder: Directory.systemTemp,
  );
  if (resolved == null || path.basename(resolved) != _convertedUploadFileName) {
    return null;
  }
  return File(resolved);
}

Future<bool> _deleteConvertedUploadDirectory(
  String filePath, {
  StagingFileDelete? deleteFile,
  StagingDirectoryDelete? deleteDirectory,
  StagingFileDeletePreAdmission? beforeDeleteAdmission,
  StagingFileDeleteAdmission? canDelete,
}) async {
  final normalized = path.normalize(path.absolute(filePath));
  if (path.basename(normalized) != _convertedUploadFileName) return true;

  final parentPath = path.dirname(normalized);
  if (!_convertedUploadDirectoryName.hasMatch(path.basename(parentPath))) {
    return true;
  }
  final systemTempPath = path.normalize(
    path.absolute(Directory.systemTemp.path),
  );
  if (!path.equals(path.dirname(parentPath), systemTempPath)) return true;

  try {
    final resolvedSystemTemp = path.normalize(
      await Directory.systemTemp.resolveSymbolicLinks(),
    );
    final parentType = await FileSystemEntity.type(
      parentPath,
      followLinks: false,
    );
    if (parentType == FileSystemEntityType.notFound) return true;
    if (parentType != FileSystemEntityType.directory) return false;

    final parent = Directory(parentPath);
    final resolvedParent = path.normalize(await parent.resolveSymbolicLinks());
    if (!path.equals(path.dirname(resolvedParent), resolvedSystemTemp) ||
        !_convertedUploadDirectoryName.hasMatch(
          path.basename(resolvedParent),
        )) {
      return false;
    }

    final candidate = File(normalized);
    final candidateType = await FileSystemEntity.type(
      normalized,
      followLinks: false,
    );
    if (candidateType != FileSystemEntityType.notFound &&
        candidateType != FileSystemEntityType.file) {
      return false;
    }
    if (candidateType == FileSystemEntityType.file) {
      final resolvedCandidate = path.normalize(
        await candidate.resolveSymbolicLinks(),
      );
      if (!path.equals(path.dirname(resolvedCandidate), resolvedParent)) {
        return false;
      }
      if (beforeDeleteAdmission != null) {
        await beforeDeleteAdmission(candidate);
      }
      if (canDelete != null && !canDelete(candidate)) return true;
      try {
        if (deleteFile != null) {
          await deleteFile(candidate);
        } else {
          candidate.deleteSync();
        }
      } catch (_) {
        // Recheck below: some platform implementations throw after unlinking.
      }
      if (await FileSystemEntity.type(normalized, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return false;
      }
    }

    try {
      if (beforeDeleteAdmission != null) {
        await beforeDeleteAdmission(candidate);
      }
      if (canDelete != null && !canDelete(candidate)) return true;
      if (deleteDirectory != null) {
        await deleteDirectory(parent);
      } else {
        parent.deleteSync();
      }
    } catch (_) {
      // Recheck below for the same throw-after-delete behavior.
    }
    final removed =
        await FileSystemEntity.type(parentPath, followLinks: false) ==
        FileSystemEntityType.notFound;
    if (!removed) {
      DebugLogger.warning(
        'converted-upload-directory-delete-incomplete',
        scope: 'share/cleanup',
      );
    }
    return removed;
  } on FileSystemException catch (error) {
    DebugLogger.warning(
      'converted-upload-cleanup-failed',
      scope: 'share/cleanup',
      data: {'errorType': error.runtimeType.toString()},
    );
    return false;
  }
}

Future<void> deleteIgnoredShareSidecarFile(
  String filePath, {
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  final stagingResult = await deleteShareStagingFileWithResult(
    filePath,
    additionalTrustedRoots: additionalTrustedRoots,
    nativeStagingRootResolver: nativeStagingRootResolver,
  );
  switch (stagingResult) {
    case ShareStagingFileCleanupResult.removed:
    case ShareStagingFileCleanupResult.failed:
      return;
    case ShareStagingFileCleanupResult.notOwned:
      break;
  }

  // Unknown sidecars may be caller-owned. Retain them unless the exact Conduit
  // staging check above proved ownership.
}

String _safeStagingFileName(String fileName) {
  final trimmed = fileName.trim();
  final safeName = trimmed.isEmpty ? 'shared-file' : trimmed;
  return safeName.replaceAll(RegExp(r'[/\\:?%*|"<>]|[\x00-\x1F]'), '-');
}

Future<void> _deletePluginCacheRootFileIfSafe(String filePath) async {
  try {
    final removed = await deleteIncomingSharedSourceIfSafe(filePath);
    if (!removed) {
      DebugLogger.log(
        'ShareReceiver: plugin cache file cleanup deferred',
        scope: 'share/cleanup',
      );
    }
  } catch (error) {
    DebugLogger.log(
      'ShareReceiver: failed to delete plugin cache file',
      scope: 'share/cleanup',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

Future<String?> _resolveOwnedStagingFile(
  String filePath, {
  Set<String> allowedDirectoryNames = _ownedTemporaryStagingDirectories,
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  final resolution = await _resolveOwnedStagingFileWithStatus(
    filePath,
    allowedDirectoryNames: allowedDirectoryNames,
    additionalTrustedRoots: additionalTrustedRoots,
    nativeStagingRootResolver: nativeStagingRootResolver,
  );
  return resolution.ownership == ShareStagingPathOwnership.owned
      ? resolution.path
      : null;
}

Future<_ShareStagingPathResolution> _resolveOwnedStagingFileWithStatus(
  String filePath, {
  Set<String> allowedDirectoryNames = _ownedTemporaryStagingDirectories,
  Iterable<Directory> additionalTrustedRoots = const <Directory>[],
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  final baseName = path.basename(path.normalize(filePath));
  if (!_uuidPrefixedFileName.hasMatch(baseName)) {
    return (ownership: ShareStagingPathOwnership.notOwned, path: null);
  }

  var resolutionIndeterminate = false;
  var nativeResolutionFailed = false;
  final temporaryRoots = [Directory.systemTemp];
  try {
    if (await ShareStagingPort.hostDefault.cacheRoot() case final cache?) {
      temporaryRoots.add(cache);
    }
    if (await ShareStagingPort.hostDefault.keptRoot() case final kept?) {
      temporaryRoots.add(kept);
    }
  } catch (_) {
    nativeResolutionFailed = true;
  }
  for (final temporaryRoot in temporaryRoots) {
    for (final directoryName in allowedDirectoryNames) {
      final resolution = await _resolveRegularFileDirectlyUnderRootWithStatus(
        filePath,
        Directory(path.join(temporaryRoot.path, directoryName)),
        requireRootDirectlyUnder: temporaryRoot,
      );
      if (resolution.ownership == ShareStagingPathOwnership.owned) {
        return resolution;
      }
      if (resolution.ownership == ShareStagingPathOwnership.indeterminate) {
        resolutionIndeterminate = true;
      }
    }
  }

  if (allowedDirectoryNames.contains(shareStagingDirectoryName)) {
    try {
      final nativeRoot =
          await (nativeStagingRootResolver ?? _nativeShareStagingRoot)();
      if (nativeRoot != null) {
        final resolution = await _resolveRegularFileDirectlyUnderRootWithStatus(
          filePath,
          nativeRoot,
        );
        if (resolution.ownership == ShareStagingPathOwnership.owned) {
          return resolution;
        }
        if (resolution.ownership == ShareStagingPathOwnership.indeterminate) {
          resolutionIndeterminate = true;
        }
      }
    } catch (_) {
      nativeResolutionFailed = true;
    }
  }

  for (final root in additionalTrustedRoots) {
    final rootName = path.basename(path.normalize(root.path));
    if (!allowedDirectoryNames.contains(rootName)) continue;
    final resolution = await _resolveRegularFileDirectlyUnderRootWithStatus(
      filePath,
      root,
    );
    if (resolution.ownership == ShareStagingPathOwnership.owned) {
      return resolution;
    }
    if (resolution.ownership == ShareStagingPathOwnership.indeterminate) {
      resolutionIndeterminate = true;
    }
  }
  return (
    ownership: nativeResolutionFailed || resolutionIndeterminate
        ? ShareStagingPathOwnership.indeterminate
        : ShareStagingPathOwnership.notOwned,
    path: null,
  );
}

Future<Directory?> _nativeShareStagingRoot() =>
    ShareStagingPort.hostDefault.nativeStagingRoot();

Future<String?> _resolveRegularFileDirectlyUnderRoot(
  String filePath,
  Directory root, {
  Directory? requireRootDirectlyUnder,
}) async {
  final resolution = await _resolveRegularFileDirectlyUnderRootWithStatus(
    filePath,
    root,
    requireRootDirectlyUnder: requireRootDirectlyUnder,
  );
  return resolution.ownership == ShareStagingPathOwnership.owned
      ? resolution.path
      : null;
}

Future<_ShareStagingPathResolution>
_resolveRegularFileDirectlyUnderRootWithStatus(
  String filePath,
  Directory root, {
  Directory? requireRootDirectlyUnder,
}) async {
  try {
    final normalized = path.normalize(path.absolute(filePath));
    final candidateType = await FileSystemEntity.type(
      normalized,
      followLinks: false,
    );
    // Reject a link even if its target happens to live under the allowed root.
    if (candidateType != FileSystemEntityType.file) {
      return (ownership: ShareStagingPathOwnership.notOwned, path: null);
    }

    final rootType = await FileSystemEntity.type(root.path, followLinks: false);
    if (rootType != FileSystemEntityType.directory) {
      return (ownership: ShareStagingPathOwnership.notOwned, path: null);
    }

    final resolvedRoot = path.normalize(await root.resolveSymbolicLinks());
    if (requireRootDirectlyUnder != null) {
      final resolvedParent = path.normalize(
        await requireRootDirectlyUnder.resolveSymbolicLinks(),
      );
      if (!path.equals(path.dirname(resolvedRoot), resolvedParent)) {
        return (ownership: ShareStagingPathOwnership.notOwned, path: null);
      }
    }

    final resolvedCandidate = path.normalize(
      await File(normalized).resolveSymbolicLinks(),
    );
    if (!path.equals(path.dirname(resolvedCandidate), resolvedRoot)) {
      return (ownership: ShareStagingPathOwnership.notOwned, path: null);
    }
    return (
      ownership: ShareStagingPathOwnership.owned,
      path: resolvedCandidate,
    );
  } on FileSystemException {
    return (ownership: ShareStagingPathOwnership.indeterminate, path: null);
  }
}

Future<Directory> _ensureOwnedTemporaryStagingDirectory(
  String directoryName, {
  Directory? under,
}) async {
  final root = under ?? Directory.systemTemp;
  final directory = Directory(path.join(root.path, directoryName));
  final initialType = await FileSystemEntity.type(
    directory.path,
    followLinks: false,
  );
  if (initialType == FileSystemEntityType.link ||
      (initialType != FileSystemEntityType.notFound &&
          initialType != FileSystemEntityType.directory)) {
    throw const FileSystemException('Unsafe share staging directory');
  }
  if (initialType == FileSystemEntityType.notFound) {
    await directory.create();
  }

  final finalType = await FileSystemEntity.type(
    directory.path,
    followLinks: false,
  );
  if (finalType != FileSystemEntityType.directory) {
    throw const FileSystemException('Unsafe share staging directory');
  }

  final resolvedDirectory = path.normalize(
    await directory.resolveSymbolicLinks(),
  );
  final resolvedRoot = path.normalize(await root.resolveSymbolicLinks());
  if (!path.equals(path.dirname(resolvedDirectory), resolvedRoot) ||
      path.basename(resolvedDirectory) != directoryName) {
    throw const FileSystemException('Unsafe share staging directory');
  }
  return Directory(resolvedDirectory);
}
