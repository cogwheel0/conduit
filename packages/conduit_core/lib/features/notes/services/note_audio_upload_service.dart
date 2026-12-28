import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/database/daos/outbox_https_only.dart'
    show kHttpsOnlyError;
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show failedForHttps;
import 'package:conduit_core/ports/paths_port.dart';
import 'package:conduit_core/utils/debug_logger.dart';

const _manifestVersion = 1;
const _storeDirectoryName = 'note_audio_uploads';
const _manifestFileName = 'manifest.json';
const _rebindJournalPrefix = '.rebind-';
const _rebindJournalVersion = 1;

enum NoteAudioUploadStatus { pending, uploading, attaching, failed }

/// The MIME type a note recording is uploaded and shared with, from its file
/// name: `.m4a` (what the app's recorder writes) plus the other formats a
/// note can hold.
String noteAudioContentType(String fileName) {
  return switch (path.extension(fileName).toLowerCase()) {
    '.wav' => 'audio/wav',
    '.mp3' => 'audio/mpeg',
    '.aac' => 'audio/aac',
    '.ogg' || '.oga' => 'audio/ogg',
    '.flac' => 'audio/flac',
    '.webm' => 'audio/webm',
    _ => 'audio/mp4',
  };
}

@immutable
class PendingNoteAudioUpload {
  const PendingNoteAudioUpload({
    required this.id,
    required this.serverScope,
    required this.accountScope,
    required this.noteId,
    required this.localPath,
    required this.fileName,
    required this.fileSize,
    required this.status,
    required this.createdAt,
    this.lastError,
    this.serverFileId,
    this.sourceCacheFileName,
    this.pageId,
  });

  final String id;
  final String serverScope;
  final String accountScope;
  final String noteId;
  final String localPath;
  final String fileName;
  final int fileSize;
  final NoteAudioUploadStatus status;
  final DateTime createdAt;
  final String? lastError;
  final String? serverFileId;
  final String? sourceCacheFileName;

  /// The note page the recording was made on (Open WebUI 0.12.5+), to attach
  /// it there however long the upload takes; null for the main page.
  final String? pageId;

  PendingNoteAudioUpload transition(
    NoteAudioUploadStatus nextStatus, {
    String? lastError,
    String? serverFileId,
  }) {
    return PendingNoteAudioUpload(
      id: id,
      serverScope: serverScope,
      accountScope: accountScope,
      noteId: noteId,
      localPath: localPath,
      fileName: fileName,
      fileSize: fileSize,
      status: nextStatus,
      createdAt: createdAt,
      // A retrying/uploading transition intentionally clears a stale failure.
      lastError: lastError,
      serverFileId: serverFileId ?? this.serverFileId,
      sourceCacheFileName: sourceCacheFileName,
      pageId: pageId,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': _manifestVersion,
    'id': id,
    'serverScope': serverScope,
    'accountScope': accountScope,
    'noteId': noteId,
    'localFileName': path.basename(localPath),
    'fileName': fileName,
    'fileSize': fileSize,
    'status': status.name,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'lastError': lastError,
    'serverFileId': serverFileId,
    // Only a basename is persisted. Recovery resolves it against the app's
    // cache directory, so an absolute device path never enters the manifest.
    'sourceCacheFileName': sourceCacheFileName,
    'pageId': ?pageId,
  };

  /// Whether it was made in one of the accounts [serverIds].
  bool isOfAny(Iterable<String> serverIds) =>
      serverIds.any((id) => NoteAudioUploadStore._scope(id) == serverScope);

  static PendingNoteAudioUpload fromJson(
    Map<String, dynamic> json, {
    required Directory itemDirectory,
  }) {
    if (json['version'] != _manifestVersion) {
      throw const FormatException('Unsupported note audio manifest version');
    }

    final id = json['id'] as String?;
    final serverScope = json['serverScope'] as String?;
    final accountScope = json['accountScope'] as String?;
    final noteId = json['noteId'] as String?;
    final localFileName = json['localFileName'] as String?;
    final fileName = json['fileName'] as String?;
    final fileSize = (json['fileSize'] as num?)?.toInt();
    final statusName = json['status'] as String?;
    final sourceCacheFileName = json['sourceCacheFileName'] as String?;
    final createdAt = DateTime.tryParse(json['createdAt'] as String? ?? '');
    if (id == null ||
        serverScope == null ||
        accountScope == null ||
        noteId == null ||
        localFileName == null ||
        fileName == null ||
        fileSize == null ||
        statusName == null ||
        createdAt == null ||
        path.basename(localFileName) != localFileName ||
        !RegExp(r'^recording\.[a-z0-9]{1,8}$').hasMatch(localFileName) ||
        (sourceCacheFileName != null &&
            (path.basename(sourceCacheFileName) != sourceCacheFileName ||
                !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$')
                    .hasMatch(sourceCacheFileName)))) {
      throw const FormatException('Invalid note audio manifest');
    }

    final status = NoteAudioUploadStatus.values.firstWhere(
      (candidate) => candidate.name == statusName,
      orElse: () => NoteAudioUploadStatus.failed,
    );
    return PendingNoteAudioUpload(
      id: id,
      serverScope: serverScope,
      accountScope: accountScope,
      noteId: noteId,
      localPath: path.join(itemDirectory.path, localFileName),
      fileName: fileName,
      fileSize: fileSize,
      status: status,
      createdAt: createdAt.toLocal(),
      lastError: json['lastError'] as String?,
      serverFileId: json['serverFileId'] as String?,
      sourceCacheFileName: sourceCacheFileName,
      pageId: json['pageId'] is String ? json['pageId'] as String : null,
    );
  }
}

/// Where this host keeps the recordings that wait for their note, for the check
/// for notes deleted elsewhere. Null on a host that records nothing.
final noteAudioUploadStoreProvider = Provider<NoteAudioUploadStore?>(
  (ref) => null,
);

/// The account [NoteAudioUploadStore] files the recordings of user [userId]
/// under; null while that isn't known.
String? noteAudioAccountId(String? userId) {
  final id = userId?.trim() ?? '';
  return id.isEmpty ? null : 'user:$id';
}

typedef NoteAudioUploadCallback = Future<String> Function(
  PendingNoteAudioUpload item,
  File file,
);
typedef NoteAudioAttachCallback = Future<void> Function(
  PendingNoteAudioUpload item,
  String fileId,
);
typedef NoteAudioUploadChanged = void Function(PendingNoteAudioUpload? item);

/// Durable, account-scoped storage for note recordings awaiting upload.
///
/// Each recording owns a small sidecar manifest in application-support storage.
/// The manifest is written before the recorder's cache file is removed, and the
/// returned server file id is written before note attachment begins. These two
/// ordering guarantees make both network failure and process death recoverable.
class NoteAudioUploadStore {
  /// The two directories come from the host (path_provider):
  /// [applicationSupportDirectory] holds the
  /// durable copies and manifests, [temporaryDirectory] is where the recorder
  /// leaves its cache file, which recovery looks in by basename.
  NoteAudioUploadStore({
    required Future<Directory> Function() applicationSupportDirectory,
    required Future<Directory> Function() temporaryDirectory,
    String Function()? idGenerator,
  }) : _applicationSupportDirectory = applicationSupportDirectory,
       _temporaryDirectory = temporaryDirectory,
       _idGenerator = idGenerator ?? const Uuid().v4;

  /// A store over a host's [PathsPort]: durable copies in application
  /// support, the recorder's file in the cache directory.
  factory NoteAudioUploadStore.withPaths(
    PathsPort paths, {
    String Function()? idGenerator,
  }) => NoteAudioUploadStore(
    applicationSupportDirectory: paths.applicationSupport,
    temporaryDirectory: paths.cache,
    idGenerator: idGenerator,
  );

  final Future<Directory> Function() _applicationSupportDirectory;
  final Future<Directory> Function() _temporaryDirectory;
  final String Function() _idGenerator;
  static final Set<String> _activeStageDirectories = <String>{};
  static final Map<String, Future<void>> _itemOperationTails =
      <String, Future<void>>{};

  Future<PendingNoteAudioUpload> stage({
    required File source,
    required String serverId,
    String accountId = '',
    required String noteId,
    required String fileName,
    String? pageId,
  }) async {
    if (!await source.exists()) {
      throw StateError('Recorded audio file is missing');
    }

    final id = _safeId(_idGenerator());
    final serverScope = _scope(serverId);
    final accountScope = _scope(accountId);
    final noteDirectory = await _noteDirectory(
      serverScope: serverScope,
      accountScope: accountScope,
      noteId: noteId,
    );
    final itemDirectory = Directory(path.join(noteDirectory.path, id));
    await itemDirectory.create(recursive: true);
    final activeStageKey = path.normalize(itemDirectory.path);

    final extension = _safeExtension(fileName);
    final durableFile = File(
      path.join(itemDirectory.path, 'recording$extension'),
    );
    final stagingFile = File(
      path.join(itemDirectory.path, '.staging$extension'),
    );
    final sourceSize = await source.length();
    final item = PendingNoteAudioUpload(
      id: id,
      serverScope: serverScope,
      accountScope: accountScope,
      noteId: noteId,
      localPath: durableFile.path,
      fileName: fileName,
      fileSize: sourceSize,
      status: NoteAudioUploadStatus.pending,
      createdAt: DateTime.now(),
      sourceCacheFileName: path.basename(source.path),
      pageId: pageId,
    );
    _activeStageDirectories.add(activeStageKey);
    var stageCompleted = false;
    var sourceMoved = false;
    try {
      // Journal the owning note before copying. An account-wide recovery scan
      // can therefore attribute and surface a process-interrupted stage.
      if (!await save(item)) {
        throw const FileSystemException(
          'Recorded audio staging directory disappeared',
        );
      }
      try {
        // Cache and application-support directories normally share a volume on
        // iOS/Android, making this an atomic relocation with no partial-copy
        // window. Cross-volume/test environments fall back to a recoverable
        // copy while the journal still points at the cache basename.
        await source.rename(stagingFile.path);
        sourceMoved = true;
      } on FileSystemException {
        await source.copy(stagingFile.path);
      }
      final durableSize = await stagingFile.length();
      if (sourceSize != durableSize) {
        throw const FileSystemException('Recorded audio copy was incomplete');
      }
      // Rename is atomic within this directory. Recovery only recognizes the
      // final `recording.*` name, so it can never surface a partial copy.
      await stagingFile.rename(durableFile.path);
      stageCompleted = true;

      // The application-support copy and its manifest are durable now. Losing
      // the cache source after this point cannot lose the recording.
      if (!sourceMoved) {
        try {
          await source.delete();
        } catch (error, stackTrace) {
          DebugLogger.error(
            'note-audio-source-cleanup-failed',
            scope: 'notes/audio',
            error: error,
            stackTrace: stackTrace,
            data: {'id': id},
          );
        }
      }
      return item;
    } catch (_) {
      if (!stageCompleted) {
        var sourceAvailable = !sourceMoved;
        if (sourceMoved && await stagingFile.exists()) {
          try {
            await stagingFile.rename(source.path);
            sourceAvailable = true;
          } catch (restoreError, restoreStackTrace) {
            // Keep the journaled staging directory when restoration fails;
            // recovery can still finish it on the next app start.
            DebugLogger.error(
              'note-audio-source-restore-failed',
              scope: 'notes/audio',
              error: restoreError,
              stackTrace: restoreStackTrace,
              data: {'id': id},
            );
          }
        }
        try {
          if (sourceAvailable) await itemDirectory.delete(recursive: true);
        } catch (cleanupError, cleanupStackTrace) {
          DebugLogger.error(
            'note-audio-stage-cleanup-failed',
            scope: 'notes/audio',
            error: cleanupError,
            stackTrace: cleanupStackTrace,
            data: {'id': id},
          );
        }
      }
      rethrow;
    } finally {
      _activeStageDirectories.remove(activeStageKey);
    }
  }

  /// [known] is what the caller has of them already ([_readOrRecover]).
  Future<List<PendingNoteAudioUpload>> loadForNote({
    required String serverId,
    String accountId = '',
    required String noteId,
    Iterable<PendingNoteAudioUpload> known = const [],
  }) async {
    final serverScope = _scope(serverId);
    final accountScope = _scope(accountId);
    final noteDirectory = await _noteDirectory(
      serverScope: serverScope,
      accountScope: accountScope,
      noteId: noteId,
    );
    await _recoverRebindJournals(
      noteDirectory.parent,
      serverScope: serverScope,
      accountScope: accountScope,
    );
    if (!await noteDirectory.exists()) return <PendingNoteAudioUpload>[];

    final items = <PendingNoteAudioUpload>[];
    await for (final entity in noteDirectory.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final item = await _withItemLock(
        entity,
        () async => await entity.exists()
            ? _readOrRecover(
                entity,
                serverScope: serverScope,
                accountScope: accountScope,
                noteId: noteId,
                known: known
                    .where((it) => it.id == path.basename(entity.path))
                    .firstOrNull,
              )
            : null,
      );
      if (item != null) items.add(item);
    }
    items.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return items;
  }

  /// Whether a recording of the account is filed under one of [noteIds], one
  /// just being stored too. Goes by the folders alone: a manifest that can't be
  /// read hides no recording. Throws while that can't be told, as a folder
  /// can't be read, or a move to another note was cut off and can't be ended.
  Future<bool> anyFiledUnder(
    Iterable<String> noteIds, {
    required String serverId,
    required String accountId,
  }) async {
    final serverScope = _scope(serverId);
    final accountScope = _scope(accountId);
    final account = await _accountDirectory(
      serverScope: serverScope,
      accountScope: accountScope,
    );
    if (!await account.exists()) return false;
    await _recoverRebindJournals(
      account,
      serverScope: serverScope,
      accountScope: accountScope,
    );
    final folders = {for (final id in noteIds) _scope(id)};
    var found = false;
    await for (final entity in account.list(followLinks: false)) {
      final name = path.basename(entity.path);
      // One not yet written down in full moved nothing.
      if (entity is File &&
          name.startsWith(_rebindJournalPrefix) &&
          name.endsWith('.json')) {
        throw const FileSystemException('A recording is still to be moved');
      }
      if (entity is! Directory || !folders.contains(name)) continue;
      found |= await entity
          .list(followLinks: false)
          .any((item) => item is Directory);
    }
    return found;
  }

  /// Reloads one caller-owned item from its durable manifest.
  ///
  /// Editors may retain an older in-memory snapshot after another editor has
  /// uploaded or removed the same recording. Processing must therefore begin
  /// from disk, and a missing item directory means that the operation already
  /// completed rather than that the stale snapshot should be saved again.
  Future<PendingNoteAudioUpload?> loadCurrent(
    PendingNoteAudioUpload item,
  ) async {
    final itemDirectory = File(item.localPath).parent;
    await _validateItemDirectory(item, itemDirectory);
    return _withItemLock(
      itemDirectory,
      () async => await itemDirectory.exists()
          ? _readOrRecover(
              itemDirectory,
              serverScope: item.serverScope,
              accountScope: item.accountScope,
              noteId: item.noteId,
              known: item,
            )
          : null,
    );
  }

  /// Moves a durable recording to a replacement note without changing its
  /// upload identity or retry state.
  ///
  /// This is used when an editor recovers unsaved work after the server deleted
  /// its original note. Keeping the recording under the deleted note id would
  /// make it undiscoverable after the recovered editor is closed.
  Future<PendingNoteAudioUpload?> rebindToNote(
    PendingNoteAudioUpload item, {
    required String noteId,
  }) async {
    if (item.noteId == noteId) return loadCurrent(item);

    final sourceDirectory = File(item.localPath).parent;
    await _validateItemDirectory(item, sourceDirectory);
    final destinationNoteDirectory = await _noteDirectory(
      serverScope: item.serverScope,
      accountScope: item.accountScope,
      noteId: noteId,
    );
    final destinationDirectory = Directory(
      path.join(destinationNoteDirectory.path, _safeId(item.id)),
    );
    final accountDirectory = destinationNoteDirectory.parent;
    await _recoverRebindJournals(
      accountDirectory,
      serverScope: item.serverScope,
      accountScope: item.accountScope,
    );

    return _withItemLocks(
      <Directory>[sourceDirectory, destinationDirectory],
      () async {
        // A retry may arrive after the directory was already moved but before
        // the caller received the rebound item. Treat that as success.
        if (!await sourceDirectory.exists()) {
          if (!await destinationDirectory.exists()) return null;
          return _readOrRecover(
            destinationDirectory,
            serverScope: item.serverScope,
            accountScope: item.accountScope,
            noteId: noteId,
            known: item,
          );
        }

        final current = await _readOrRecover(
          sourceDirectory,
          serverScope: item.serverScope,
          accountScope: item.accountScope,
          noteId: item.noteId,
          known: item,
        );
        if (current == null) return null;
        if (await destinationDirectory.exists()) {
          return _readOrRecover(
            destinationDirectory,
            serverScope: item.serverScope,
            accountScope: item.accountScope,
            noteId: noteId,
            known: item,
          );
        }

        await destinationNoteDirectory.create(recursive: true);
        final rebound = PendingNoteAudioUpload(
          id: current.id,
          serverScope: current.serverScope,
          accountScope: current.accountScope,
          noteId: noteId,
          localPath: path.join(
            destinationDirectory.path,
            path.basename(current.localPath),
          ),
          fileName: current.fileName,
          fileSize: current.fileSize,
          status: current.status,
          createdAt: current.createdAt,
          lastError: current.lastError,
          serverFileId: current.serverFileId,
          sourceCacheFileName: current.sourceCacheFileName,
          // The page it was made on: the replacement may have it too, and one
          // that does not takes the recording on its main page.
          pageId: current.pageId,
        );
        final journal = File(
          path.join(
            accountDirectory.path,
            '$_rebindJournalPrefix${_safeId(current.id)}.json',
          ),
        );
        await _writeRebindJournal(
          journal,
          sourceNoteId: current.noteId,
          rebound: rebound,
        );
        await sourceDirectory.rename(destinationDirectory.path);
        try {
          if (!await _saveUnlocked(rebound, destinationDirectory)) {
            throw const FileSystemException(
              'Rebound note audio directory disappeared',
            );
          }
        } catch (_) {
          // The old manifest still identifies the old note until the atomic
          // manifest save succeeds, so moving the directory back restores a
          // valid, discoverable job when persistence fails.
          if (await destinationDirectory.exists() &&
              !await sourceDirectory.exists()) {
            await destinationDirectory.rename(sourceDirectory.path);
          }
          // Keep the flushed intent journal after rollback. A later account or
          // note scan can retry the move and associate the recording with the
          // replacement note even if this editor closes immediately.
          rethrow;
        }
        if (await journal.exists()) await journal.delete();

        final oldNoteDirectory = sourceDirectory.parent;
        try {
          if (await oldNoteDirectory.exists() &&
              await oldNoteDirectory.list(followLinks: false).isEmpty) {
            await oldNoteDirectory.delete();
          }
        } catch (error, stackTrace) {
          DebugLogger.error(
            'note-audio-rebind-cleanup-failed',
            scope: 'notes/audio',
            error: error,
            stackTrace: stackTrace,
            data: {'id': item.id},
          );
        }
        return rebound;
      },
    );
  }

  /// Loads every recording owned by an account on a server.
  ///
  /// This account-level scan is needed when a note was recorded under a
  /// temporary `local:` id which was remapped to its server id while the app
  /// was closed. Callers still resolve and filter [PendingNoteAudioUpload.noteId]
  /// before displaying or retrying an item.
  Future<List<PendingNoteAudioUpload>> loadForAccount({
    required String serverId,
    String accountId = '',
  }) async {
    final serverScope = _scope(serverId);
    final accountScope = _scope(accountId);
    final accountDirectory = await _accountDirectory(
      serverScope: serverScope,
      accountScope: accountScope,
    );
    if (!await accountDirectory.exists()) {
      return <PendingNoteAudioUpload>[];
    }
    await _recoverRebindJournals(
      accountDirectory,
      serverScope: serverScope,
      accountScope: accountScope,
    );

    final items = <PendingNoteAudioUpload>[];
    await for (final noteEntity in accountDirectory.list(followLinks: false)) {
      if (noteEntity is! Directory) continue;
      final expectedNoteScope = path.basename(noteEntity.path);
      await for (final itemEntity in noteEntity.list(followLinks: false)) {
        if (itemEntity is! Directory) continue;
        final item = await _withItemLock(
          itemEntity,
          () async => await itemEntity.exists()
              ? _readAccountItem(
                  itemEntity,
                  serverScope: serverScope,
                  accountScope: accountScope,
                  expectedNoteScope: expectedNoteScope,
                )
              : null,
        );
        if (item != null) items.add(item);
      }
    }
    items.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return items;
  }

  /// Saves [item] only while its durable directory still exists.
  ///
  /// Returning false is a completion signal: another editor already attached
  /// and removed this upload, so a stale writer must not recreate a ghost job.
  Future<bool> save(PendingNoteAudioUpload item) async {
    final itemDirectory = File(item.localPath).parent;
    await _validateItemDirectory(item, itemDirectory);
    return _withItemLock(
      itemDirectory,
      () => _saveUnlocked(item, itemDirectory),
    );
  }

  Future<bool> _saveUnlocked(
    PendingNoteAudioUpload item,
    Directory itemDirectory,
  ) async {
    if (!await itemDirectory.exists()) return false;

    final manifest = File(path.join(itemDirectory.path, _manifestFileName));
    final temporary = File('${manifest.path}.tmp');
    await temporary.writeAsString(jsonEncode(item.toJson()), flush: true);
    await temporary.rename(manifest.path);
    return true;
  }

  Future<void> _writeRebindJournal(
    File journal, {
    required String sourceNoteId,
    required PendingNoteAudioUpload rebound,
  }) async {
    final temporary = File('${journal.path}.tmp');
    await temporary.writeAsString(
      jsonEncode(<String, dynamic>{
        'version': _rebindJournalVersion,
        'sourceNoteId': sourceNoteId,
        'item': rebound.toJson(),
      }),
      flush: true,
    );
    await temporary.rename(journal.path);
  }

  Future<void> _recoverRebindJournals(
    Directory accountDirectory, {
    required String serverScope,
    required String accountScope,
  }) async {
    if (!await accountDirectory.exists()) return;
    final journals = <File>[];
    await for (final entity in accountDirectory.list(followLinks: false)) {
      if (entity is File) {
        final name = path.basename(entity.path);
        if (name.startsWith(_rebindJournalPrefix) && name.endsWith('.json')) {
          journals.add(entity);
        }
      }
    }

    for (final journal in journals) {
      try {
        final decoded = jsonDecode(await journal.readAsString());
        if (decoded is! Map<String, dynamic> ||
            decoded['version'] != _rebindJournalVersion ||
            decoded['sourceNoteId'] is! String ||
            decoded['item'] is! Map<String, dynamic>) {
          throw const FormatException('Invalid note audio rebind journal');
        }
        final sourceNoteId = decoded['sourceNoteId'] as String;
        final itemJson = decoded['item'] as Map<String, dynamic>;
        final noteId = itemJson['noteId'] as String?;
        final id = itemJson['id'] as String?;
        if (noteId == null || id == null) {
          throw const FormatException('Incomplete note audio rebind journal');
        }
        final sourceDirectory = Directory(
          path.join(accountDirectory.path, _scope(sourceNoteId), _safeId(id)),
        );
        final destinationDirectory = Directory(
          path.join(accountDirectory.path, _scope(noteId), _safeId(id)),
        );
        final rebound = PendingNoteAudioUpload.fromJson(
          itemJson,
          itemDirectory: destinationDirectory,
        );
        if (rebound.serverScope != serverScope ||
            rebound.accountScope != accountScope) {
          throw const FormatException('Mismatched note audio rebind scope');
        }

        await _withItemLocks(
          <Directory>[sourceDirectory, destinationDirectory],
          () async {
            if (!await journal.exists()) return;
            if (!await destinationDirectory.exists()) {
              if (!await sourceDirectory.exists()) {
                await journal.delete();
                return;
              }
              await destinationDirectory.parent.create(recursive: true);
              await sourceDirectory.rename(destinationDirectory.path);
            }

            final existing = await _readValidManifest(
              destinationDirectory,
              serverScope: serverScope,
              accountScope: accountScope,
              noteId: noteId,
            );
            if (existing == null &&
                !await _saveUnlocked(rebound, destinationDirectory)) {
              throw const FileSystemException(
                'Rebound note audio directory disappeared during recovery',
              );
            }
            if (await sourceDirectory.exists()) {
              await sourceDirectory.delete(recursive: true);
            }
            await journal.delete();
          },
        );
      } catch (error, stackTrace) {
        DebugLogger.error(
          'note-audio-rebind-recovery-failed',
          scope: 'notes/audio',
          error: error,
          stackTrace: stackTrace,
          data: {'journal': path.basename(journal.path)},
        );
      }
    }
  }

  Future<PendingNoteAudioUpload?> _readValidManifest(
    Directory itemDirectory, {
    required String serverScope,
    required String accountScope,
    required String noteId,
  }) async {
    try {
      final manifest = File(path.join(itemDirectory.path, _manifestFileName));
      final decoded = jsonDecode(await manifest.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final item = PendingNoteAudioUpload.fromJson(
        decoded,
        itemDirectory: itemDirectory,
      );
      if (item.serverScope != serverScope ||
          item.accountScope != accountScope ||
          item.noteId != noteId) {
        return null;
      }
      return item;
    } catch (_) {
      return null;
    }
  }

  /// Whether a recording waits here, of account [serverId] or of any.
  Future<bool> holds({String? serverId}) async =>
      !await _items(serverId: serverId).isEmpty;

  /// Deletes every recording of account [serverId], or all there are. They are
  /// put out of reach first, in one step: what can't be deleted now goes with
  /// [finishRemovals], and no account finds it again.
  Future<void> removeAll({String? serverId}) async {
    final directory = await _directoryOf(serverId);
    if (!await directory.exists()) return;
    final removed = await _removedDirectory();
    await removed.create(recursive: true);
    await _delete(
      await directory.rename(path.join(removed.path, const Uuid().v4())),
    );
  }

  /// Deletes what [removeAll] could not, also in an earlier run.
  Future<void> finishRemovals() async {
    final removed = await _removedDirectory();
    if (!await removed.exists()) return;
    await for (final entity in removed.list(followLinks: false)) {
      await _delete(entity);
    }
  }

  Future<Directory> _removedDirectory() async => Directory(
    path.join(
      (await _applicationSupportDirectory()).path,
      '${_storeDirectoryName}_removed',
    ),
  );

  static Future<void> _delete(FileSystemEntity entity) async {
    try {
      await entity.delete(recursive: true);
    } on FileSystemException catch (error) {
      DebugLogger.warning(
        'removed-recordings-not-deleted',
        scope: 'notes/audio',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// The recordings of every account whose own record says whose they are, as
  /// they lie there: nothing is recovered.
  Future<List<PendingNoteAudioUpload>> readable() async {
    final readable = <PendingNoteAudioUpload>[];
    await for (final item in _items()) {
      final note = item.parent;
      final account = note.parent;
      if (_activeStageDirectories.contains(path.normalize(item.path)) ||
          // On its way to another note.
          await account.list(followLinks: false).any((it) => it is File)) {
        continue;
      }
      try {
        final manifest = File(path.join(item.path, _manifestFileName));
        final recording = PendingNoteAudioUpload.fromJson(
          jsonDecode(await manifest.readAsString()) as Map<String, dynamic>,
          itemDirectory: item,
        );
        if (recording.id == path.basename(item.path) &&
            recording.serverScope == path.basename(account.parent.path) &&
            recording.accountScope == path.basename(account.path) &&
            _scope(recording.noteId) == path.basename(note.path)) {
          readable.add(recording);
        }
      } catch (_) {
        // Whose it is can't be told: it stays.
      }
    }
    return readable;
  }

  Future<Directory> _directoryOf(String? serverId) async => Directory(
    path.join(
      (await _applicationSupportDirectory()).path,
      _storeDirectoryName,
      serverId == null ? null : _scope(serverId),
    ),
  );

  Stream<Directory> _items({String? serverId}) async* {
    final root = await _directoryOf(serverId);
    if (!await root.exists()) return;
    var level = Stream.value(root);
    // The account, its user, the note and the recording.
    for (var depth = serverId == null ? 4 : 3; depth > 0; depth--) {
      level = level.asyncExpand(
        (directory) => directory
            .list(followLinks: false)
            .where((it) => it is Directory)
            .cast<Directory>(),
      );
    }
    yield* level;
  }

  Future<void> remove(PendingNoteAudioUpload item) async {
    final itemDirectory = File(item.localPath).parent;
    await _validateItemDirectory(item, itemDirectory);
    await _withItemLock(itemDirectory, () async {
      if (await itemDirectory.exists()) {
        await itemDirectory.delete(recursive: true);
      }
    });
  }

  /// The record in [itemDirectory]. What [known], an editor's own copy of it,
  /// says of its file and that file's place on the server is kept where the
  /// stored one can't be read, or lost it.
  Future<PendingNoteAudioUpload?> _readOrRecover(
    Directory itemDirectory, {
    required String serverScope,
    required String accountScope,
    required String noteId,
    PendingNoteAudioUpload? known,
  }) async {
    if (_activeStageDirectories.contains(path.normalize(itemDirectory.path))) {
      return null;
    }
    final manifest = File(path.join(itemDirectory.path, _manifestFileName));
    try {
      final decoded = jsonDecode(await manifest.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid note audio manifest root');
      }
      var item = PendingNoteAudioUpload.fromJson(
        decoded,
        itemDirectory: itemDirectory,
      );
      if (item.id != path.basename(itemDirectory.path) ||
          item.serverScope != serverScope ||
          item.accountScope != accountScope ||
          item.noteId != noteId) {
        throw const FormatException('Note audio manifest scope mismatch');
      }
      item = await _recoverInterruptedStage(item);
      final String? fileId = known?.serverFileId;
      if (item.serverFileId == null && fileId != null) {
        item = item.transition(
          item.status,
          lastError: item.lastError,
          serverFileId: fileId,
        );
      }
      if (!await File(item.localPath).exists()) {
        item = item.transition(
          NoteAudioUploadStatus.failed,
          lastError: 'The saved recording file is missing.',
        );
        if (!await _saveUnlocked(item, itemDirectory)) return null;
      }
      return item;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'note-audio-manifest-read-failed',
        scope: 'notes/audio',
        error: error,
        stackTrace: stackTrace,
        data: {'id': path.basename(itemDirectory.path)},
      );
      return _recoverItemDirectory(
        itemDirectory,
        serverScope: serverScope,
        accountScope: accountScope,
        noteId: noteId,
        known: known,
      );
    }
  }

  Future<PendingNoteAudioUpload?> _readAccountItem(
    Directory itemDirectory, {
    required String serverScope,
    required String accountScope,
    required String expectedNoteScope,
  }) async {
    if (_activeStageDirectories.contains(path.normalize(itemDirectory.path))) {
      return null;
    }
    final manifest = File(path.join(itemDirectory.path, _manifestFileName));
    try {
      final decoded = jsonDecode(await manifest.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid note audio manifest root');
      }
      var item = PendingNoteAudioUpload.fromJson(
        decoded,
        itemDirectory: itemDirectory,
      );
      if (item.id != path.basename(itemDirectory.path) ||
          item.serverScope != serverScope ||
          item.accountScope != accountScope ||
          _scope(item.noteId) != expectedNoteScope) {
        throw const FormatException('Note audio manifest scope mismatch');
      }
      item = await _recoverInterruptedStage(item);
      if (!await File(item.localPath).exists()) {
        item = item.transition(
          NoteAudioUploadStatus.failed,
          lastError: 'The saved recording file is missing.',
        );
        if (!await _saveUnlocked(item, itemDirectory)) return null;
      }
      return item;
    } catch (error, stackTrace) {
      // The note id itself lives inside the manifest, so a corrupt manifest
      // cannot be safely attributed during an account-wide scan. An exact
      // [loadForNote] can still recover its recording directory.
      DebugLogger.error(
        'note-audio-account-manifest-read-failed',
        scope: 'notes/audio',
        error: error,
        stackTrace: stackTrace,
        data: {'id': path.basename(itemDirectory.path)},
      );
      return null;
    }
  }

  Future<PendingNoteAudioUpload> _recoverInterruptedStage(
    PendingNoteAudioUpload item,
  ) async {
    final recording = File(item.localPath);
    if (await recording.exists()) return item;

    final extension = path.extension(item.localPath);
    final staging = File(
      path.join(recording.parent.path, '.staging$extension'),
    );
    var stagingComplete =
        await staging.exists() && await staging.length() == item.fileSize;
    File? copiedSource;
    if (!stagingComplete) {
      final sourceCacheFileName = item.sourceCacheFileName;
      if (sourceCacheFileName == null) return item;

      final temporaryDirectory = await _temporaryDirectory();
      final source = File(
        path.join(temporaryDirectory.path, sourceCacheFileName),
      );
      if (!await source.exists() || await source.length() != item.fileSize) {
        return item;
      }
      if (await staging.exists()) await staging.delete();
      try {
        await source.rename(staging.path);
      } on FileSystemException {
        await source.copy(staging.path);
        copiedSource = source;
      }
      stagingComplete =
          await staging.exists() && await staging.length() == item.fileSize;
      if (!stagingComplete) return item;
    }

    await staging.rename(recording.path);
    if (copiedSource != null) {
      try {
        await copiedSource.delete();
      } catch (error, stackTrace) {
        DebugLogger.error(
          'note-audio-recovered-source-cleanup-failed',
          scope: 'notes/audio',
          error: error,
          stackTrace: stackTrace,
          data: {'id': item.id},
        );
      }
    }
    final recovered = item.transition(
      NoteAudioUploadStatus.failed,
      lastError: 'The recording copy was interrupted and needs to be retried.',
    );
    await _saveUnlocked(recovered, recording.parent);
    return recovered;
  }

  Future<PendingNoteAudioUpload?> _recoverItemDirectory(
    Directory itemDirectory, {
    required String serverScope,
    required String accountScope,
    required String noteId,
    PendingNoteAudioUpload? known,
  }) async {
    File? recording;
    await for (final entity in itemDirectory.list(followLinks: false)) {
      if (entity is File &&
          path.basename(entity.path).startsWith('recording.')) {
        recording = entity;
        break;
      }
    }
    if (recording == null || !await recording.exists()) return null;

    final item = PendingNoteAudioUpload(
      id: path.basename(itemDirectory.path),
      serverScope: serverScope,
      accountScope: accountScope,
      noteId: noteId,
      localPath: recording.path,
      fileName:
          known?.fileName ?? 'recording${path.extension(recording.path)}',
      fileSize: await recording.length(),
      status: NoteAudioUploadStatus.failed,
      createdAt: known?.createdAt ?? await recording.lastModified(),
      lastError: 'The upload state was interrupted and needs to be retried.',
      serverFileId: known?.serverFileId,
      pageId: known?.pageId,
    );
    return await _saveUnlocked(item, itemDirectory) ? item : null;
  }

  Future<Directory> _noteDirectory({
    required String serverScope,
    required String accountScope,
    required String noteId,
  }) async {
    final accountDirectory = await _accountDirectory(
      serverScope: serverScope,
      accountScope: accountScope,
    );
    return Directory(path.join(accountDirectory.path, _scope(noteId)));
  }

  Future<Directory> _accountDirectory({
    required String serverScope,
    required String accountScope,
  }) async {
    final support = await _applicationSupportDirectory();
    return Directory(
      path.join(support.path, _storeDirectoryName, serverScope, accountScope),
    );
  }

  Future<void> _validateItemDirectory(
    PendingNoteAudioUpload item,
    Directory itemDirectory,
  ) async {
    final expectedNoteDirectory = await _noteDirectory(
      serverScope: item.serverScope,
      accountScope: item.accountScope,
      noteId: item.noteId,
    );
    final expected = path.normalize(
      path.join(expectedNoteDirectory.path, _safeId(item.id)),
    );
    if (path.normalize(itemDirectory.path) != expected ||
        path.normalize(File(item.localPath).parent.path) != expected) {
      throw StateError('Refusing to access note audio outside its scope');
    }
  }

  Future<T> _withItemLock<T>(
    Directory itemDirectory,
    Future<T> Function() operation,
  ) async {
    final key = path.normalize(path.absolute(itemDirectory.path));
    final previous = _itemOperationTails[key] ?? Future<void>.value();
    final release = Completer<void>();
    final tail = release.future;
    _itemOperationTails[key] = tail;

    await previous;
    try {
      return await operation();
    } finally {
      if (identical(_itemOperationTails[key], tail)) {
        _itemOperationTails.remove(key);
      }
      release.complete();
    }
  }

  Future<T> _withItemLocks<T>(
    Iterable<Directory> itemDirectories,
    Future<T> Function() operation,
  ) {
    final byPath = <String, Directory>{
      for (final directory in itemDirectories)
        path.normalize(path.absolute(directory.path)): directory,
    };
    final orderedPaths = byPath.keys.toList()..sort();

    Future<T> acquire(int index) {
      if (index == orderedPaths.length) return operation();
      return _withItemLock(
        byPath[orderedPaths[index]]!,
        () => acquire(index + 1),
      );
    }

    return acquire(0);
  }

  static String _scope(String value) =>
      sha256.convert(utf8.encode(value)).toString();

  static String _safeId(String value) {
    final safe = value.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    if (safe.isEmpty) {
      throw ArgumentError.value(value, 'id', 'Invalid note audio upload id');
    }
    return safe;
  }

  static String _safeExtension(String fileName) {
    final extension = path.extension(fileName).toLowerCase();
    return RegExp(r'^\.[a-z0-9]{1,8}$').hasMatch(extension)
        ? extension
        : '.m4a';
  }
}

/// Runs the two-phase upload/attach operation against durable store state.
class NoteAudioUploadCoordinator {
  NoteAudioUploadCoordinator({
    required NoteAudioUploadStore store,
    required NoteAudioUploadCallback upload,
    required NoteAudioAttachCallback attach,
    NoteAudioUploadChanged? onChanged,
  }) : _store = store,
       _upload = upload,
       _attach = attach,
       _onChanged = onChanged;

  final NoteAudioUploadStore _store;
  final NoteAudioUploadCallback _upload;
  final NoteAudioAttachCallback _attach;
  final NoteAudioUploadChanged? _onChanged;

  static final Map<String, Future<PendingNoteAudioUpload?>> _inFlight =
      <String, Future<PendingNoteAudioUpload?>>{};
  static final Map<String, Completer<void>> _removalReservations =
      <String, Completer<void>>{};
  static final Map<String, Completer<PendingNoteAudioUpload?>>
  _rebindReservations = <String, Completer<PendingNoteAudioUpload?>>{};

  /// Runs one rebind operation for [item], sharing its result with concurrent
  /// callers and guaranteeing reservation cleanup on every exit path.
  static Future<PendingNoteAudioUpload?> rebind(
    PendingNoteAudioUpload item,
    Future<PendingNoteAudioUpload?> Function() operation,
  ) async {
    final key = _keyFor(item);
    // Explicit removal wins over recovery: never move an item that another
    // editor has already reserved for deletion.
    if (_removalReservations.containsKey(key)) return null;
    final existingReservation = _rebindReservations[key];
    if (existingReservation != null) {
      return existingReservation.future;
    }
    final reservation = Completer<PendingNoteAudioUpload?>();
    _rebindReservations[key] = reservation;
    try {
      final existing = _inFlight[key];
      if (existing != null) await existing;
      final rebound = await operation();
      reservation.complete(rebound);
      return rebound;
    } catch (_) {
      if (!reservation.isCompleted) reservation.complete(null);
      rethrow;
    } finally {
      if (identical(_rebindReservations[key], reservation)) {
        _rebindReservations.remove(key);
      }
      if (!reservation.isCompleted) reservation.complete(null);
    }
  }

  /// Atomically reserves an item for deletion across every editor instance.
  /// Returns false while upload/attach work already owns the item.
  static bool tryReserveRemoval(PendingNoteAudioUpload item) {
    final key = _keyFor(item);
    if (_inFlight.containsKey(key) ||
        _removalReservations.containsKey(key) ||
        _rebindReservations.containsKey(key)) {
      return false;
    }
    _removalReservations[key] = Completer<void>();
    return true;
  }

  /// Until what holds [item] now ends, a try to upload it or a move, in
  /// whatever editor; null when nothing does.
  static Future<void>? heldUntil(PendingNoteAudioUpload item) {
    final key = _keyFor(item);
    final Future<void>? held =
        _inFlight[key] ??
        _rebindReservations[key]?.future ??
        _removalReservations[key]?.future;
    return held?.then<void>((_) {}, onError: (Object _) {});
  }

  /// Whether an attempt to upload [item] is under way, in whatever editor.
  static bool isTrying(PendingNoteAudioUpload item) =>
      _inFlight.containsKey(_keyFor(item));

  static void releaseRemoval(PendingNoteAudioUpload item) {
    final reservation = _removalReservations.remove(_keyFor(item));
    if (reservation != null && !reservation.isCompleted) {
      reservation.complete();
    }
  }

  /// Lets another editor wait for a reserved deletion instead of interpreting
  /// the coordinator's `null` completion sentinel as a successful attachment.
  static Future<void>? removalCompletion(PendingNoteAudioUpload item) =>
      _removalReservations[_keyFor(item)]?.future;

  static String _keyFor(PendingNoteAudioUpload item) => jsonEncode(<String>[
    item.serverScope,
    item.accountScope,
    item.noteId,
    item.id,
    path.normalize(item.localPath),
  ]);

  Future<PendingNoteAudioUpload?> process(PendingNoteAudioUpload item) {
    final key = _keyFor(item);
    final rebind = _rebindReservations[key]?.future;
    if (rebind != null) return _reloadAfterRebind(item, rebind);
    final removal = _removalReservations[key]?.future;
    if (removal != null) return _reloadAfterRemoval(item, removal);
    final existing = _inFlight[key];
    if (existing != null) return _continueAfter(existing);

    late final Future<PendingNoteAudioUpload?> tracked;
    tracked = _processCurrent(item).whenComplete(() {
      if (identical(_inFlight[key], tracked)) {
        _inFlight.remove(key);
      }
    });
    _inFlight[key] = tracked;
    return tracked;
  }

  Future<PendingNoteAudioUpload?> _reloadAfterRebind(
    PendingNoteAudioUpload item,
    Future<PendingNoteAudioUpload?> rebind,
  ) async {
    // A null result can also mean the owner failed before it could return the
    // rolled-back item. Confirm durable state before treating it as removed.
    final rebound = await rebind ?? await _store.loadCurrent(item);
    _notify(rebound);
    return rebound;
  }

  Future<PendingNoteAudioUpload?> _reloadAfterRemoval(
    PendingNoteAudioUpload item,
    Future<void> removal,
  ) async {
    await removal;
    final current = await _store.loadCurrent(item);
    _notify(current);
    return current;
  }

  Future<PendingNoteAudioUpload?> _continueAfter(
    Future<PendingNoteAudioUpload?> existing,
  ) async {
    final result = await existing;
    if (result == null || result.serverFileId == null) return result;

    // A replacement editor may have joined while the original owner was being
    // disposed during a local-id route remap. The upload itself is shared, but
    // let the current owner take over the idempotent attachment phase.
    return process(result);
  }

  Future<PendingNoteAudioUpload?> _processCurrent(
    PendingNoteAudioUpload staleItem,
  ) async {
    final current = await _store.loadCurrent(staleItem);
    if (current == null) {
      _notify(null);
      return null;
    }
    return _process(current);
  }

  Future<PendingNoteAudioUpload?> _process(PendingNoteAudioUpload item) async {
    var current = item;
    try {
      var fileId = current.serverFileId;
      if (fileId == null) {
        final uploadItem = current;
        current = current.transition(NoteAudioUploadStatus.uploading);
        await _persistAndNotify(current);

        final file = File(current.localPath);
        if (!await file.exists()) {
          throw StateError('Saved recording file is missing');
        }
        // Preserve the durable pre-attempt status for reconciliation. A
        // restored `uploading`/`failed` job may already exist on the server,
        // while a freshly staged `pending` job cannot.
        fileId = await _upload(uploadItem, file);

        // This write is the crash boundary: once it commits, subsequent retry
        // attaches the known server file instead of uploading a duplicate.
        current = current.transition(
          NoteAudioUploadStatus.attaching,
          serverFileId: fileId,
        );
        await _persistAndNotify(current);
      } else {
        current = current.transition(NoteAudioUploadStatus.attaching);
        await _persistAndNotify(current);
      }

      await _attach(current, fileId);
      await _store.remove(current);
      _notify(null);
      return null;
    } catch (error, stackTrace) {
      final safeError = failedForHttps(error)
          ? kHttpsOnlyError
          : current.serverFileId == null
          ? 'The recording could not be uploaded. Retry when the connection is available.'
          : 'The uploaded recording could not be attached to the note. Retry to finish saving it.';
      current = current.transition(
        NoteAudioUploadStatus.failed,
        lastError: safeError,
      );
      // Told first: where it can't be written, on a full disk say, the editor
      // still knows of a file the server has.
      _notify(current);
      if (!await _store.save(current)) {
        _notify(null);
        return null;
      }
      DebugLogger.error(
        'note-audio-upload-failed',
        scope: 'notes/audio',
        stackTrace: stackTrace,
        data: {
          'id': current.id,
          'hasFileId': current.serverFileId != null,
          'errorType': error.runtimeType.toString(),
        },
      );
      return current;
    }
  }

  Future<void> _persistAndNotify(PendingNoteAudioUpload item) async {
    if (!await _store.save(item)) {
      throw StateError('The note audio upload already completed');
    }
    _notify(item);
  }

  void _notify(PendingNoteAudioUpload? item) {
    try {
      _onChanged?.call(item);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'note-audio-upload-callback-failed',
        scope: 'notes/audio',
        error: error,
        stackTrace: stackTrace,
        data: {'id': item?.id},
      );
    }
  }
}
