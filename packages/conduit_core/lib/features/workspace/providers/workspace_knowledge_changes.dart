part of 'workspace_knowledge_files.dart';

/// Any folder's name: one may be free only once another folder's change was made.
const _folderNames = '/folders';

/// A change of a base's files or folders that its server has not answered yet. It is
/// of the whole base: a file moved leaves one folder and is in another.
final class _KnowledgeChange
    extends ChangeOnItsWay<WorkspaceKnowledgeBrowserState> {
  _KnowledgeChange(this._of, this._applied, {this.taken = false});

  /// The server lists files by when they last changed, which a rename is.
  factory _KnowledgeChange.renameFile(String id, String name) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return _KnowledgeChange({id}, (shown) {
      final file = shown.files.where((file) => file.id == id).firstOrNull;
      return shown.copyWith(
        files: file == null
            ? null
            : [
                _changed(file, filename: name, updatedAt: now),
                for (final other in shown.files)
                  if (other.id != id) other,
              ],
        pending: [
          for (final file in shown.pending)
            file.id != id
                ? file
                : WorkspacePendingFile(
                    id: id,
                    status: file.status,
                    error: file.error,
                    raw: {...file.raw, 'filename': name},
                  ),
        ],
      );
    });
  }

  /// What [moved] answers into folder [to], empty for the root.
  factory _KnowledgeChange.moveFile(
    String id,
    WorkspaceKnowledgeFile? Function() moved,
    String to,
  ) => _KnowledgeChange({id, if (to.isNotEmpty) to}, (shown) {
    if (shown.directoryId != to) return _without(shown, id);
    final file = moved();
    if (file == null || shown.files.any((other) => other.id == id)) {
      return shown;
    }
    final next = shown.files.indexWhere(
      (other) => other.updatedAt < file.updatedAt,
    );
    // Behind what was read of the folder: the next page brings it.
    if (next < 0 && shown.hasMore) return shown;
    return shown.copyWith(
      files: [...shown.files]
        ..insert(
          next < 0 ? shown.files.length : next,
          _changed(file, directoryId: to),
        ),
      total: shown.total + 1,
    );
  });

  factory _KnowledgeChange.removeFile(String id) =>
      _KnowledgeChange({id}, (shown) {
        final left = _without(shown, id);
        return left.copyWith(
          pending: [
            for (final file in left.pending)
              if (file.id != id) file,
          ],
        );
      });

  factory _KnowledgeChange.renameFolder(
    String id,
    String name, {
    required bool taken,
  }) => _KnowledgeChange({id, _folderNames}, taken: taken, (shown) {
    if (taken) return shown;
    WorkspaceKnowledgeDirectory named(WorkspaceKnowledgeDirectory folder) =>
        folder.id != id
        ? folder
        : WorkspaceKnowledgeDirectory(
            id: id,
            knowledgeId: folder.knowledgeId,
            name: name,
            userId: folder.userId,
            parentId: folder.parentId,
            createdAt: folder.createdAt,
            updatedAt: folder.updatedAt,
          );
    return shown.copyWith(
      breadcrumbs: [...shown.breadcrumbs.map(named)],
      directories: [...shown.directories.map(named)]
        ..sort((a, b) => a.name.compareTo(b.name)),
    );
  });

  /// Its files come up into the folder it was in, which only the server can list.
  factory _KnowledgeChange.removeFolder(String id) => _KnowledgeChange(
    {id, _folderNames},
    (shown) => shown.copyWith(
      directories: [
        for (final folder in shown.directories)
          if (folder.id != id) folder,
      ],
    ),
  );

  /// Not shown before it is made: it has no id.
  factory _KnowledgeChange.newFolder() =>
      _KnowledgeChange({_folderNames}, (shown) => shown);

  /// The files and folders it is of.
  final Set<String> _of;
  final WorkspaceKnowledgeBrowserState Function(
    WorkspaceKnowledgeBrowserState shown,
  )
  _applied;

  @override
  final bool taken;

  @override
  bool concerns(Object place) => true;

  @override
  bool waitsFor(_KnowledgeChange earlier) => _of.any(earlier._of.contains);

  @override
  WorkspaceKnowledgeBrowserState appliedTo(
    WorkspaceKnowledgeBrowserState shown,
  ) => _applied(shown);

  static WorkspaceKnowledgeBrowserState _without(
    WorkspaceKnowledgeBrowserState shown,
    String id,
  ) {
    final left = [
      for (final file in shown.files)
        if (file.id != id) file,
    ];
    return shown.copyWith(
      files: left,
      total: shown.total - (shown.files.length - left.length),
    );
  }

  static WorkspaceKnowledgeFile _changed(
    WorkspaceKnowledgeFile file, {
    String? filename,
    String? directoryId,
    int? updatedAt,
  }) => WorkspaceKnowledgeFile(
    id: file.id,
    filename: filename ?? file.filename,
    contentType: file.contentType,
    directoryId: directoryId ?? file.directoryId,
    meta: file.meta,
    data: file.data,
    size: file.size,
    createdAt: file.createdAt,
    updatedAt: updatedAt ?? file.updatedAt,
  );
}
