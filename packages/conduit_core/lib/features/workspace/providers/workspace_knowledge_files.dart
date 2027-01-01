import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/changes_on_their_way.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/chat/providers/knowledge_cache_provider.dart';
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';

part 'workspace_knowledge_changes.dart';
part 'workspace_knowledge_files.g.dart';

/// A file picked for upload: its name, size in bytes (-1 when the platform
/// cannot tell before reading it), and a way to read it once it is its
/// turn.
typedef WorkspaceUploadSource = ({
  String name,
  int size,
  Future<List<int>> Function() read,
});

/// Progress of the file currently being uploaded into a knowledge base.
@immutable
class WorkspaceUploadProgress {
  const WorkspaceUploadProgress({required this.filename, this.fraction});

  final String filename;

  /// 0..1 send progress, or null when the total size is unknown.
  final double? fraction;
}

/// State for the knowledge file browser: the current directory scope, its
/// child directories/files, breadcrumbs, in-flight ingestion (pending) files,
/// and transient loading/upload flags. Errors are surfaced (never swallowed to
/// an empty list) so the browser can distinguish empty from failed.
@immutable
class WorkspaceKnowledgeBrowserState {
  const WorkspaceKnowledgeBrowserState({
    this.directoryId = '',
    this.breadcrumbs = const [],
    this.directories = const [],
    this.files = const [],
    this.pending = const [],
    this.total = 0,
    this.page = 1,
    this.isLoading = false,
    this.isLoadingMore = false,
    this.isBusy = false,
    this.error,
    this.upload,
  });

  /// Empty string is the root scope (files with no directory).
  final String directoryId;
  final List<WorkspaceKnowledgeDirectory> breadcrumbs;
  final List<WorkspaceKnowledgeDirectory> directories;
  final List<WorkspaceKnowledgeFile> files;
  final List<WorkspacePendingFile> pending;
  final int total;
  final int page;
  final bool isLoading;
  final bool isLoadingMore;
  final bool isBusy;
  final Object? error;
  final WorkspaceUploadProgress? upload;

  bool get isRoot => directoryId.isEmpty;
  bool get hasMore => files.length < total;
  bool get isEmpty =>
      !isLoading &&
      !hasMore &&
      error == null &&
      files.isEmpty &&
      directories.isEmpty &&
      pending.isEmpty;

  /// Ids still being ingested (linked in the background) or failed.
  Set<String> get pendingIds => pending.map((f) => f.id).toSet();

  /// Pending files whose ingestion reported an error/failed state.
  List<WorkspacePendingFile> get failedPending => pending
      .where(
        (f) => (f.status ?? '').toLowerCase() == 'failed' || f.error != null,
      )
      .toList(growable: false);

  /// This state with what [read] lists.
  WorkspaceKnowledgeBrowserState _listing(
    WorkspaceKnowledgeBrowserState read,
  ) => copyWith(
    breadcrumbs: read.breadcrumbs,
    directories: read.directories,
    files: read.files,
    pending: read.pending,
    total: read.total,
  );

  WorkspaceKnowledgeBrowserState copyWith({
    String? directoryId,
    List<WorkspaceKnowledgeDirectory>? breadcrumbs,
    List<WorkspaceKnowledgeDirectory>? directories,
    List<WorkspaceKnowledgeFile>? files,
    List<WorkspacePendingFile>? pending,
    int? total,
    int? page,
    bool? isLoading,
    bool? isLoadingMore,
    bool? isBusy,
    Object? error,
    bool clearError = false,
    WorkspaceUploadProgress? upload,
    bool clearUpload = false,
  }) {
    return WorkspaceKnowledgeBrowserState(
      directoryId: directoryId ?? this.directoryId,
      breadcrumbs: breadcrumbs ?? this.breadcrumbs,
      directories: directories ?? this.directories,
      files: files ?? this.files,
      pending: pending ?? this.pending,
      total: total ?? this.total,
      page: page ?? this.page,
      isLoading: isLoading ?? this.isLoading,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      isBusy: isBusy ?? this.isBusy,
      error: clearError ? null : error ?? this.error,
      upload: clearUpload ? null : upload ?? this.upload,
    );
  }
}

/// Owns the file browser for a single knowledge base. Every mutation runs
/// through the shared stale-session guard and reconciles the chat-facing
/// knowledge consumers (knowledge bases list, knowledge cache, user files) plus
/// the workspace collection + detail providers.
@Riverpod(keepAlive: true)
class WorkspaceKnowledgeFiles extends _$WorkspaceKnowledgeFiles {
  /// The newest request for a list, and the newest for the files of a folder.
  int _asked = 0;
  int _askedFiles = 0;

  /// The read of a folder on its way, the newest.
  Future<void>? _reading;

  final _changes =
      ChangesOnTheirWay<WorkspaceKnowledgeBrowserState, _KnowledgeChange>();

  /// Whom they are of.
  WorkspaceSessionIdentity? _changesOf;

  @override
  Future<WorkspaceKnowledgeBrowserState> build(String knowledgeId) async {
    final session = WorkspaceSessionIdentity.watch(ref);
    if (!(_changesOf?.isCurrent(ref) ?? true)) {
      _changes.forget();
      _reading = null;
    }
    _changesOf = session;
    final asked = _askedFiles = ++_asked;
    final page = await session.api.getWorkspaceKnowledgeFiles(
      knowledgeId,
      directoryId: '',
    );
    final pending = await _loadPending(session.api);
    session.ensureCurrent(ref);
    return _changes.read(
      '',
      WorkspaceKnowledgeBrowserState(
        breadcrumbs: page.breadcrumbs,
        directories: page.directories,
        files: page.items,
        pending: pending,
        total: page.total,
      ),
      asked,
    );
  }

  Future<List<WorkspacePendingFile>> _loadPending(ApiService api) async {
    try {
      return await api.getWorkspaceKnowledgePendingFiles(knowledgeId);
    } catch (_) {
      // Pending status is advisory; never fail the whole browser on it.
      return const [];
    }
  }

  WorkspaceKnowledgeBrowserState get _current =>
      state.asData?.value ?? const WorkspaceKnowledgeBrowserState();

  /// What the folder open holds without the changes still on their way.
  WorkspaceKnowledgeBrowserState get settled {
    final settled = _changes.last(_current.directoryId);
    return settled == null ? _current : _current._listing(settled);
  }

  /// Whether what is listed is of folder [directoryId]. Where that couldn't be read,
  /// it can be of the one before.
  bool knows(String directoryId) => _changes.last(directoryId) != null;

  /// Navigate into a child directory.
  Future<void> openDirectory(String directoryId) =>
      _fetch(directoryId: directoryId, append: false);

  /// Jump to a breadcrumb ancestor, or to root when [directoryId] is empty.
  Future<void> openBreadcrumb(String directoryId) =>
      _fetch(directoryId: directoryId, append: false);

  Future<void> refresh() =>
      _fetch(directoryId: _current.directoryId, append: false);

  /// The next page goes behind the list as the server has it: a read on its way is
  /// waited for, and a list from before a change is read again first.
  Future<void> loadMore() async {
    if (_current.isLoadingMore || !_current.hasMore) return;
    final session = WorkspaceSessionIdentity.read(ref);
    final folder = _current.directoryId;
    state = AsyncData(_current.copyWith(isLoadingMore: true));
    while (_reading != null || _changes.outdated(folder)) {
      await (_reading ?? refresh());
      if (!session.isCurrent(ref) || _current.directoryId != folder) return;
    }
    if (_current.hasMore) await _fetch(directoryId: folder, append: true);
  }

  Future<void> _fetch({required String directoryId, required bool append}) {
    final current = _current;
    // What is known of the folder stays up while it is read again.
    final known = _changes.last(directoryId);
    final shown = known == null
        ? current
        : current._listing(_changes.shown(directoryId, known));
    state = AsyncData(
      shown.copyWith(
        directoryId: directoryId,
        isLoading: !append && known == null,
        isLoadingMore: append,
        clearError: true,
      ),
    );
    return _read(directoryId: directoryId, append: append);
  }

  Future<void> _read({
    required String directoryId,
    bool append = false,
    bool quiet = false,
  }) {
    final read = _readPage(
      directoryId: directoryId,
      append: append,
      quiet: quiet,
    );
    late final Future<void> reading;
    reading = read.then((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_reading, reading)) _reading = null;
    });
    _reading = reading;
    return read;
  }

  Future<void> _readPage({
    required String directoryId,
    required bool append,
    required bool quiet,
  }) async {
    final current = _current;
    final asked = _askedFiles = ++_asked;
    final nextPage = append ? current.page + 1 : 1;
    final session = WorkspaceSessionIdentity.read(ref);
    try {
      final page = await session.api.getWorkspaceKnowledgeFiles(
        knowledgeId,
        directoryId: directoryId,
        page: nextPage,
      );
      final pending = append
          ? current.pending
          : await _loadPending(session.api);
      if (asked != _askedFiles || !session.isCurrent(ref)) return;
      if (append && _changes.outdated(directoryId)) {
        // That change reads the folder again.
        state = AsyncData(_current.copyWith(isLoadingMore: false));
        return;
      }
      final before = _changes.last(directoryId) ?? current;
      final shown = _changes.read(
        directoryId,
        WorkspaceKnowledgeBrowserState(
          directoryId: directoryId,
          breadcrumbs: page.breadcrumbs,
          directories: page.directories,
          files: append ? [...before.files, ...page.items] : page.items,
          pending: append ? before.pending : pending,
          total: page.total,
        ),
        asked,
      );
      state = AsyncData(
        _current
            ._listing(shown)
            .copyWith(
              page: nextPage,
              isLoading: false,
              isLoadingMore: false,
              clearError: true,
            ),
      );
    } catch (error, stackTrace) {
      if (asked != _askedFiles || !session.isCurrent(ref)) return;
      if (quiet) return _warnUnread(error);
      state = AsyncData(
        _current.copyWith(
          directoryId: directoryId,
          isLoading: false,
          isLoadingMore: false,
          error: error,
        ),
      );
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Reloads only the ingestion (pending) list. When nothing remains pending,
  /// also refreshes the file list so newly-processed files appear.
  Future<void> refreshPending() async {
    final session = WorkspaceSessionIdentity.read(ref);
    final hadPending = _current.pending.isNotEmpty;
    final pending = await _loadPending(session.api);
    if (!session.isCurrent(ref)) return;
    // Into the browser as it is now: a folder opened meanwhile stays open. Its files
    // were not read: what was changed of them since stays known.
    final folder = _current.directoryId;
    final last = _changes.last(folder);
    state = AsyncData(
      last == null
          ? _current.copyWith(pending: pending)
          : _current._listing(
              _changes.read(folder, last.copyWith(pending: pending), 0),
            ),
    );
    if (hadPending && pending.isEmpty) {
      await refresh();
    }
  }

  // --- File mutations -------------------------------------------------------

  /// Uploads raw bytes to `/files/` then attaches the resulting file into the
  /// current directory. Surfaces send progress via [WorkspaceUploadProgress].
  Future<void> uploadBytes(String filename, List<int> bytes) async {
    final destination = _destination;
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      await session.api.validateWorkspaceKnowledgeUpload(
        knowledgeId,
        count: 1,
        largestFileSize: bytes.length,
      );
      session.ensureCurrent(ref);
      state = AsyncData(
        _current.copyWith(
          upload: WorkspaceUploadProgress(filename: filename, fraction: 0),
        ),
      );
      final fileId = await session.api.uploadFileBytes(
        filename,
        bytes,
        onProgress: (sent, total) {
          if (!session.isCurrent(ref)) return;
          final fraction = total > 0 ? sent / total : null;
          state = AsyncData(
            _current.copyWith(
              upload: WorkspaceUploadProgress(
                filename: filename,
                fraction: fraction,
              ),
            ),
          );
        },
      );
      session.ensureCurrent(ref);
      await _refuseUnprocessed(
        session,
        await _waitForProcessing(session, [fileId]),
      );
      await _attachUploaded(session.api, [fileId], destination);
      session.ensureCurrent(ref);
    });
  }

  /// Creates a plain-text file from [content] and attaches it.
  Future<void> addTextFile(String filename, String content) async {
    final destination = _destination;
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      final name = filename.toLowerCase().endsWith('.txt')
          ? filename
          : '$filename.txt';
      final bytes = utf8.encode(content);
      await session.api.validateWorkspaceKnowledgeUpload(
        knowledgeId,
        count: 1,
        largestFileSize: bytes.length,
      );
      session.ensureCurrent(ref);
      final fileId = await session.api.uploadFileBytes(name, bytes);
      session.ensureCurrent(ref);
      await _refuseUnprocessed(
        session,
        await _waitForProcessing(session, [fileId]),
      );
      await _attachUploaded(session.api, [fileId], destination);
      session.ensureCurrent(ref);
    });
  }

  /// Attaches a file that already exists on the server into the current dir.
  /// Nothing is uploaded, so the server's own check on linking decides: it
  /// lets a full base take a file it already holds.
  Future<void> attachExisting(String fileId) async {
    final destination = _destination;
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      try {
        await _attach(session.api, fileId, destination);
      } on DioException catch (error) {
        // The file is the user's own; it stays where it was.
        throw _limitRefusal(error) ?? error;
      }
      session.ensureCurrent(ref);
    });
  }

  /// Uploads [files] and links them into the current directory in one
  /// request.
  ///
  /// Open WebUI 0.13 is asked first whether they fit the knowledge base's
  /// limits, by their count and the largest [WorkspaceUploadSource.size], so
  /// a refused upload sends nothing. When a size is unknown (-1), only the
  /// count is asked about; the server still checks each file's size when it
  /// is linked. Files uploaded before a later failure, or that the server
  /// still refuses to link, are deleted again rather than left among the
  /// user's files.
  Future<void> uploadMany(List<WorkspaceUploadSource> picked) async {
    // An empty file is not uploaded, so it does not count against a limit.
    final files = [
      for (final file in picked)
        if (file.size != 0) file,
    ];
    if (files.isEmpty) return;
    final sizeUnknown = files.any((file) => file.size < 0);
    final destination = _destination;
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      await session.api.validateWorkspaceKnowledgeUpload(
        knowledgeId,
        count: files.length,
        largestFileSize: sizeUnknown
            ? null
            : files.fold<int>(
                0,
                (largest, file) => file.size > largest ? file.size : largest,
              ),
      );
      session.ensureCurrent(ref);
      final uploaded = <String>[];
      final names = <String, String>{};
      try {
        for (final file in files) {
          final bytes = await file.read();
          if (bytes.isEmpty) continue;
          session.ensureCurrent(ref);
          // Which file is on its way, and how far, as a single upload says.
          state = AsyncData(
            _current.copyWith(
              upload: WorkspaceUploadProgress(filename: file.name, fraction: 0),
            ),
          );
          final id = await session.api.uploadFileBytes(
            file.name,
            bytes,
            onProgress: (sent, total) {
              if (!session.isCurrent(ref)) return;
              state = AsyncData(
                _current.copyWith(
                  upload: WorkspaceUploadProgress(
                    filename: file.name,
                    fraction: total > 0 ? sent / total : null,
                  ),
                ),
              );
            },
          );
          uploaded.add(id);
          names[id] = file.name;
          session.ensureCurrent(ref);
        }
      } catch (_) {
        await _discardUploads(session.api, uploaded);
        rethrow;
      }
      if (uploaded.isEmpty) return;
      // Files the server could not process are deleted and left out: first,
      // so a link that fails cannot leave them among the user's files. The
      // rest go in, and the user hears why the others did not.
      final failed = await _waitForProcessing(session, uploaded);
      await _attachProcessed(session, uploaded, failed, destination);
      if (failed.isNotEmpty) {
        throw _unprocessed(session.api, failed, names: names);
      }
    });
  }

  /// Links [fileIds], uploaded a moment ago for this base by a host that
  /// sends the bytes on its own route (the desktop's daemon), into the
  /// current directory, as [uploadMany] does after its uploads: the base's
  /// limits are asked about first (by count, and [largestFileSize] when
  /// known), the server's processing is awaited, and uploads that cannot go
  /// in are deleted again rather than left among the user's files.
  Future<void> attachUploaded(
    List<String> fileIds, {
    int? largestFileSize,
  }) async {
    if (fileIds.isEmpty) return;
    final destination = _destination;
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      try {
        await session.api.validateWorkspaceKnowledgeUpload(
          knowledgeId,
          count: fileIds.length,
          largestFileSize: largestFileSize,
        );
        session.ensureCurrent(ref);
      } catch (_) {
        await _discardUploads(session.api, fileIds);
        rethrow;
      }
      final failed = await _waitForProcessing(session, fileIds);
      await _attachProcessed(session, fileIds, failed, destination);
      if (failed.isNotEmpty) {
        throw _unprocessed(session.api, failed);
      }
    });
  }

  /// Deletes the uploads in [failed], then links the rest of [fileIds] into
  /// [destination]: while [session] is still the signed-in one. Changed
  /// meanwhile, the rest are deleted too, and nothing is linked.
  Future<void> _attachProcessed(
    WorkspaceSessionIdentity session,
    List<String> fileIds,
    Map<String, String?> failed,
    String? destination,
  ) async {
    await _discardUploads(session.api, failed.keys.toList());
    final processed = [
      for (final id in fileIds)
        if (!failed.containsKey(id)) id,
    ];
    if (processed.isEmpty) return;
    if (!session.isCurrent(ref)) {
      await _discardUploads(session.api, processed);
      throw const WorkspaceSessionChanged();
    }
    await _attachUploaded(session.api, processed, destination);
    session.ensureCurrent(ref);
  }

  /// Waits until the server has processed [fileIds], which it does in the
  /// background after each upload, so they can be linked; see
  /// [ApiService.waitForFileProcessing]. Returns the uploads it could not
  /// process, with its reason for each that it gave one for. The uploads are deleted again if the
  /// wait fails or the session changes meanwhile.
  Future<Map<String, String?>> _waitForProcessing(
    WorkspaceSessionIdentity session,
    List<String> fileIds,
  ) async {
    final failed = <String, String?>{};
    try {
      for (final id in fileIds) {
        final error = await session.api.waitForFileProcessing(
          id,
          keepWaiting: () => session.isCurrent(ref),
        );
        session.ensureCurrent(ref);
        if (error != null) failed[id] = error.reason;
      }
    } catch (_) {
      await _discardUploads(session.api, fileIds);
      rethrow;
    }
    return failed;
  }

  /// Deletes the uploads in [failed], which the server could not process,
  /// and throws its reasons.
  Future<void> _refuseUnprocessed(
    WorkspaceSessionIdentity session,
    Map<String, String?> failed,
  ) async {
    if (failed.isEmpty) return;
    await _discardUploads(session.api, failed.keys.toList());
    throw _unprocessed(session.api, failed);
  }

  /// That the uploads in [failed] were not processed, each named from [names]
  /// when there is a list of them. Only the server's own reasons are told as
  /// what it said.
  static KnowledgeUploadRefused _unprocessed(
    ApiService api,
    Map<String, String?> failed, {
    Map<String, String>? names,
  }) {
    String told(MapEntry<String, String?> file) {
      final reason = file.value ?? 'The file could not be processed.';
      return names == null ? reason : '${names[file.key] ?? file.key}: $reason';
    }

    return KnowledgeUploadRefused(
      failed.entries.map(told).join('\n'),
      said: api.said(failed.values.nonNulls.toSet().join('\n')),
    );
  }

  /// The folder files go into: the one open as the change began, null for
  /// the root. Read once, so opening another folder while an upload is
  /// processed does not move where it lands.
  String? get _destination => _current.isRoot ? null : _current.directoryId;

  /// Links freshly uploaded [fileIds] into folder [directoryId] (null for
  /// the root). When the server refuses them, as for the knowledge base's
  /// limits, they are deleted so they do not linger among the user's files,
  /// and the server's reason is thrown as [KnowledgeUploadRefused].
  Future<void> _attachUploaded(
    ApiService api,
    List<String> fileIds,
    String? directoryId,
  ) async {
    try {
      if (fileIds.length == 1) {
        await _attach(api, fileIds.single, directoryId);
      } else {
        final added = await api.attachWorkspaceKnowledgeFiles(
          knowledgeId,
          fileIds
              .map((id) => (fileId: id, directoryId: directoryId))
              .toList(growable: false),
        );
        // Files the server could not process were not added; the rest were.
        final warning = added?.warning;
        if (warning != null) {
          final linked = {for (final file in added!.files) file.id};
          await _discardUploads(api, [
            for (final id in fileIds)
              if (!linked.contains(id)) id,
          ]);
          throw KnowledgeUploadRefused(warning, said: api.said(warning));
        }
      }
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 400 || status == 413) {
        await _discardUploads(api, fileIds);
      }
      throw _limitRefusal(error) ?? error;
    }
  }

  Future<void> _discardUploads(ApiService api, List<String> fileIds) async {
    for (final id in fileIds) {
      try {
        await api.deleteFile(id);
      } catch (_) {}
    }
  }

  /// The server's reason for refusing files, as [KnowledgeUploadRefused].
  static KnowledgeUploadRefused? _limitRefusal(DioException error) {
    final status = error.response?.statusCode;
    if (status != 400 && status != 413) return null;
    final data = error.response?.data;
    final detail = data is Map ? data['detail'] : null;
    return detail is String && detail.trim().isNotEmpty
        ? KnowledgeUploadRefused(detail.trim(), said: serverSaid(error))
        : null;
  }

  /// Attaches a single [fileId] into folder [directoryId] via the JSON
  /// `/file/add` route (upload-then-link flow, the verified v0.10.2 contract).
  Future<void> _attach(
    ApiService api,
    String fileId,
    String? directoryId,
  ) async {
    await api.attachWorkspaceKnowledgeFile(
      knowledgeId,
      fileId,
      directoryId: directoryId,
    );
  }

  Future<void> reindex(String fileId) async {
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      await session.api.reindexWorkspaceKnowledgeFile(knowledgeId, fileId);
      session.ensureCurrent(ref);
    });
  }

  /// Renames a file by updating the underlying file's filename metadata.
  Future<void> rename(String fileId, String filename) => _change(
    _KnowledgeChange.renameFile(fileId, filename),
    (api) => api.renameFile(fileId, filename),
  );

  /// Moves a file to [directoryId] (empty string / null = root).
  Future<void> move(String fileId, String? directoryId) {
    final target = directoryId ?? '';
    WorkspaceKnowledgeFile? of(WorkspaceKnowledgeBrowserState listed) =>
        listed.files.where((file) => file.id == fileId).firstOrNull;
    var file = of(_current);
    return _change(
      _KnowledgeChange.moveFile(fileId, () => file, target),
      (api) => api.moveWorkspaceKnowledgeFile(
        knowledgeId,
        fileId,
        directoryId: target.isEmpty ? null : target,
      ),
      // Not with a name that was refused. Where it isn't listed any more, the folder
      // shows it once it is read again.
      refusedBefore: () => file = of(settled),
    );
  }

  /// Detaches a file from the knowledge base. When [deleteUnderlying] is true
  /// the underlying stored file is deleted too (owner/admin only, gated by the
  /// caller and re-enforced server-side).
  Future<void> detach(String fileId, {required bool deleteUnderlying}) =>
      _change(
        _KnowledgeChange.removeFile(fileId),
        (api) => api.removeWorkspaceKnowledgeFile(
          knowledgeId,
          fileId,
          deleteFile: deleteUnderlying,
        ),
      );

  // --- Directory mutations --------------------------------------------------

  Future<void> createDirectory(String name) async {
    final parent = _destination;
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      final change = _KnowledgeChange.newFolder();
      var made = false;
      try {
        await _changes.begin(change);
        session.ensureCurrent(ref);
        await session.api.createWorkspaceKnowledgeDirectory(
          knowledgeId,
          name: name,
          parentId: parent,
        );
        made = true;
      } finally {
        _changes.end(change, made: made, at: _asked);
      }
      session.ensureCurrent(ref);
    });
  }

  Future<void> updateDirectory(String directoryId, String name) => _change(
    _KnowledgeChange.renameFolder(
      directoryId,
      name,
      taken: _current.directories.any(
        (folder) => folder.id != directoryId && folder.name == name,
      ),
    ),
    (api) => api.updateWorkspaceKnowledgeDirectory(
      knowledgeId,
      directoryId,
      name: name,
    ),
  );

  Future<void> deleteDirectory(String directoryId) => _change(
    _KnowledgeChange.removeFolder(directoryId),
    (api) => api.deleteWorkspaceKnowledgeDirectory(knowledgeId, directoryId),
  );

  // --- Sync -----------------------------------------------------------------

  /// Computes a sync diff for a locally-supplied manifest. Read-only; provided
  /// for parity with the server sync API and covered by unit tests.
  Future<WorkspaceSyncDiff> syncDiff(
    List<Map<String, dynamic>> manifest,
  ) async {
    final session = WorkspaceSessionIdentity.read(ref);
    final diff = await session.api.diffWorkspaceKnowledge(
      knowledgeId,
      manifest,
    );
    session.ensureCurrent(ref);
    return diff;
  }

  /// Removes the given orphaned file/directory ids from the knowledge base.
  Future<void> syncCleanup({
    required List<String> fileIds,
    List<String> directoryIds = const [],
  }) async {
    if (fileIds.isEmpty && directoryIds.isEmpty) return;
    await _run(() async {
      final session = WorkspaceSessionIdentity.read(ref);
      await session.api.cleanupWorkspaceKnowledgeSync(
        knowledgeId,
        fileIds: fileIds,
        directoryIds: directoryIds,
      );
      session.ensureCurrent(ref);
    });
  }

  /// Convenience cleanup that removes files whose ingestion failed.
  Future<void> cleanupFailed() async {
    final failed = _current.failedPending.map((f) => f.id).toList();
    await syncCleanup(fileIds: failed);
  }

  // --- Plumbing -------------------------------------------------------------

  /// Shows [change] at once and [send]s it, after those before it that are of the same
  /// file or folder. Refused, or without an answer, it is taken off what is shown and
  /// its error thrown; the others stay. [refusedBefore] is told where one of those it
  /// waited for failed.
  Future<void> _change(
    _KnowledgeChange change,
    Future<void> Function(ApiService api) send, {
    void Function()? refusedBefore,
  }) async {
    final session = WorkspaceSessionIdentity.read(ref);
    final inTurn = _changes.begin(change);
    _show();
    var made = false;
    try {
      final allMade = await inTurn;
      session.ensureCurrent(ref);
      if (!allMade && refusedBefore != null) {
        refusedBefore();
        _show();
      }
      await send(session.api);
      made = true;
    } finally {
      _changes.end(change, made: made, at: _asked);
      if (session.isCurrent(ref)) _show();
    }
    session.ensureCurrent(ref);
    await _readQuietly(session);
    session.ensureCurrent(ref);
    _reconcile();
  }

  /// Shows the changes as they are now, where the folder open was read.
  void _show() {
    final current = state.asData?.value;
    final last = current == null ? null : _changes.last(current.directoryId);
    if (current == null || last == null) return;
    state = AsyncData(
      current._listing(_changes.shown(current.directoryId, last)),
    );
  }

  /// Reads the folder open again after a change, which shows already, whether or not it
  /// can be read now. A read on its way goes first.
  Future<void> _readQuietly(WorkspaceSessionIdentity session) async {
    while (_reading != null) {
      await _reading;
    }
    if (!session.isCurrent(ref)) return;
    await _read(directoryId: _current.directoryId, quiet: true);
  }

  /// Runs [action] with a busy flag, then refreshes the current directory and
  /// reconciles every chat/workspace consumer that shares this knowledge base.
  Future<void> _run(Future<void> Function() action) async {
    final current = _current;
    state = AsyncData(current.copyWith(isBusy: true, clearError: true));
    final session = WorkspaceSessionIdentity.read(ref);
    try {
      await action();
      session.ensureCurrent(ref);
      state = AsyncData(_current.copyWith(clearUpload: true));
      // The server took the change: a folder that cannot be read after it
      // keeps that in its own state, and the change is not told as failed.
      try {
        await refresh();
      } catch (error) {
        _warnUnread(error);
      }
      session.ensureCurrent(ref);
      state = AsyncData(_current.copyWith(isBusy: false));
      _reconcile();
    } on KnowledgeUploadRefused {
      // The server said why; the caller shows it, and the browser is not
      // broken. Some files of a batch may have gone in, so the list reloads.
      if (session.isCurrent(ref)) {
        state = AsyncData(_current.copyWith(isBusy: false, clearUpload: true));
        try {
          await refresh();
          _reconcile();
        } catch (_) {}
      }
      rethrow;
    } catch (error, stackTrace) {
      if (session.isCurrent(ref)) {
        state = AsyncData(
          _current.copyWith(isBusy: false, error: error, clearUpload: true),
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  static void _warnUnread(Object error) => DebugLogger.warning(
    'post-write refresh failed',
    scope: 'workspace/knowledge',
    data: {'error': '${error.runtimeType}'},
  );

  /// Refreshes chat-facing knowledge consumers so uploads/detaches/deletes are
  /// visible everywhere the base is used.
  void _reconcile() {
    ref.invalidate(workspaceKnowledgeDetailProvider(knowledgeId));
    ref.invalidate(knowledgeBasesProvider);
    ref.read(knowledgeCacheProvider.notifier).clearCache();
    ref.invalidate(userFilesProvider);
    // Refresh the owning collection so file counts / updated timestamps track.
    final knowledge = ref.read(workspaceKnowledgeProvider.notifier);
    // Fire and forget, and it re-throws a failed fetch (offline, a 5xx)
    // after recording it in its own state: nothing may be left to escape.
    unawaited(
      knowledge.refresh().catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'collection-refresh-failed',
          scope: 'workspace/knowledge',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }
}
