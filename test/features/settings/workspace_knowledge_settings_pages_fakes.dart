part of 'workspace_knowledge_settings_pages_test.dart';

final class _Knowledge extends WorkspaceKnowledge {
  _Knowledge([this.items = const []]);

  final List<WorkspaceKnowledgeSummary> items;
  final created = <WorkspaceKnowledgeForm>[];
  final updated = <WorkspaceKnowledgeForm>[];
  final resetIds = <String>[];
  final deleted = <String>[];
  final views = <String>[];
  final sources = <String>[];
  final accessSaves = <List<WorkspaceAccessGrantInput>>[];
  Completer<void>? saveGate;

  /// What the server keeps of an access list sent: by default all of it, as
  /// Open WebUI does for grants the account may give.
  List<WorkspaceAccessGrantInput> Function(
    List<WorkspaceAccessGrantInput> grants,
  )
  keepAccess = (grants) => grants;

  @override
  Future<WorkspaceKnowledgeDetail> updateAccess(
    String id,
    List<WorkspaceAccessGrantInput> grants,
  ) async {
    accessSaves.add(grants);
    return WorkspaceKnowledgeDetail(
      summary: _summary(
        accessGrants: [
          for (final grant in keepAccess(grants))
            WorkspaceAccessGrant(
              principalType: grant.principalType,
              principalId: grant.principalId,
              permission: grant.permission,
            ),
        ],
      ),
    );
  }

  @override
  Future<WorkspaceCollectionState<WorkspaceKnowledgeSummary>> build() async =>
      WorkspaceCollectionState(items: items, total: items.length);

  @override
  Future<WorkspaceKnowledgeDetail> create(WorkspaceKnowledgeForm form) async {
    created.add(form);
    await saveGate?.future;
    // As Open WebUI answers a create: without what the account may do.
    return WorkspaceKnowledgeDetail(
      summary: WorkspaceKnowledgeSummary(
        id: 'kb-new',
        name: form.name,
        userId: 'owner',
      ),
    );
  }

  @override
  Future<WorkspaceKnowledgeDetail> updateItem(
    String id,
    WorkspaceKnowledgeForm form,
  ) async {
    updated.add(form);
    return WorkspaceKnowledgeDetail(summary: _summary());
  }

  @override
  Future<WorkspaceKnowledgeDetail> reset(
    String id, {
    bool includeDirectories = true,
  }) async {
    resetIds.add(id);
    return WorkspaceKnowledgeDetail(summary: _summary());
  }

  @override
  Future<void> delete(String id) async => deleted.add(id);

  @override
  Future<List<int>> export(String id) async => [1, 2, 3];

  @override
  Future<void> setView(String view) async => views.add(view);

  @override
  Future<void> setSource(String source) async => sources.add(source);

  @override
  Future<void> refresh() async {}
}

/// A base's files: [folders] and [files] at the top level, and the
/// contents of each folder by id.
final class _Files extends WorkspaceKnowledgeFiles {
  _Files({
    this.folders = const [_folder],
    this.files = const [_file],
    this.inside = const {},
    this.more = false,
  });

  /// Whether the server holds more files than the first page.
  final bool more;
  int loadedMore = 0;

  /// Thrown by the first read while set.
  Object? buildError;

  final List<WorkspaceKnowledgeDirectory> folders;
  final List<WorkspaceKnowledgeFile> files;
  final Map<String, List<WorkspaceKnowledgeFile>> inside;
  final opened = <String>[];
  final uploaded = <List<String>>[];
  final detached = <(String, bool)>[];
  final made = <String>[];

  /// The folder the browser was in as each folder was made.
  final madeIn = <String>[];
  final reindexed = <String>[];
  final renamed = <(String, String)>[];
  final moved = <(String, String?)>[];
  final attached = <String>[];
  final texts = <(String, String)>[];
  Object? failure;

  WorkspaceKnowledgeBrowserState _at(String directoryId) {
    final listed = directoryId.isEmpty
        ? files
        : inside[directoryId] ?? const <WorkspaceKnowledgeFile>[];
    return WorkspaceKnowledgeBrowserState(
      directoryId: directoryId,
      directories: directoryId.isEmpty ? folders : const [],
      files: listed,
      breadcrumbs: directoryId.isEmpty ? const [] : const [_folder],
      total: more ? listed.length + 1 : listed.length,
    );
  }

  @override
  Future<WorkspaceKnowledgeBrowserState> build(String knowledgeId) async {
    final error = buildError;
    if (error != null) throw error;
    return _at('');
  }

  @override
  Object? moreFailure;

  @override
  Future<void> loadMore() async {
    loadedMore++;
    if (moreFailure case final failure?) throw failure;
  }

  @override
  Future<void> openDirectory(String directoryId) async {
    opened.add(directoryId);
    final error = openError;
    if (error != null) {
      // As the provider keeps the last folder's entries on a failed read.
      state = AsyncData(
        state.requireValue.copyWith(directoryId: directoryId, error: error),
      );
      throw error;
    }
    state = AsyncData(_at(directoryId));
  }

  /// Thrown by [openDirectory] while set.
  Object? openError;

  void _maybeFail() {
    final error = failure;
    if (error != null) throw error;
  }

  @override
  Future<void> uploadMany(List<WorkspaceUploadSource> picked) async {
    _maybeFail();
    uploaded.add([for (final file in picked) file.name]);
  }

  @override
  Future<void> detach(String fileId, {required bool deleteUnderlying}) async =>
      detached.add((fileId, deleteUnderlying));

  @override
  Future<void> createDirectory(String name) async {
    _maybeFail();
    made.add(name);
    madeIn.add(state.value?.directoryId ?? '');
  }

  @override
  Future<void> reindex(String fileId) async => reindexed.add(fileId);

  /// Holds the server's answer to a rename or a move, when a test sets it.
  Completer<void>? answer;

  @override
  Future<void> rename(String fileId, String filename) async {
    renamed.add((fileId, filename));
    await answer?.future;
    _maybeFail();
  }

  @override
  Future<void> updateDirectory(String directoryId, String name) =>
      rename(directoryId, name);

  @override
  Future<void> move(String fileId, String? directoryId) async {
    moved.add((fileId, directoryId));
    await answer?.future;
    _maybeFail();
  }

  @override
  Future<void> attachExisting(String fileId) async {
    _maybeFail();
    attached.add(fileId);
  }

  @override
  Future<void> addTextFile(String filename, String content) async {
    _maybeFail();
    texts.add((filename, content));
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<void> refreshPending() async {}
}

/// Who is signed in, when a test switches to another account.
/// A base's server with one file, which answers a list or a rename once its gate is
/// open.
final class _FilesServer implements HttpClientAdapter {
  String name = 'route.txt';
  Completer<void>? list;
  bool away = false;
  Completer<void>? rename;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = const <String, Object>{};
    if (options.path.endsWith('/files/pending')) {
      body = const <Object>[];
    } else if (options.path.endsWith('/files')) {
      await list?.future;
      if (away) throw const SocketException('offline');
      body = {
        'total': 1,
        'items': [
          {'id': 'file-1', 'filename': name},
        ],
      };
    } else if (options.path.endsWith('/rename')) {
      await rename?.future;
      name = '${(options.data as Map)['filename']}';
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _SignedIn extends Notifier<User?> {
  @override
  User? build() => null;

  void use(User user) => state = user;
}

final _signedInProvider = NotifierProvider<_SignedIn, User?>(_SignedIn.new);

final class _UserFiles extends UserFiles {
  _UserFiles(this.files, [this.error]);

  final List<FileInfo> files;

  /// What a read throws, while it says.
  final Object? Function()? error;

  @override
  Future<List<FileInfo>> build() async {
    // Another account's files cannot be read here.
    if (ref.watch(currentUserProvider2)?.id == 'user-2') {
      throw StateError('offline');
    }
    final failure = error?.call();
    if (failure != null) throw failure;
    return files;
  }
}

/// Settings as the pages see it: each question is answered with [answer].
final class _Surface extends SettingsSurface {
  _Surface(super.ref);

  final asked = <List<String>>[];
  String? answer;

  /// Holds each page update, when a test sets it.
  Completer<void>? gate;

  @override
  Future<bool> applyDetail(
    NativeSheetDetailConfig detail, {
    List<NativeSheetDetailConfig> detailSheets = const [],
  }) async {
    final applied = await super.applyDetail(detail, detailSheets: detailSheets);
    await gate?.future;
    return applied;
  }

  @override
  Future<String?> ask({
    required String title,
    String? message,
    required List<NativeSheetAlertAction> actions,
  }) async {
    asked.add([for (final action in actions) action.id]);
    return answer;
  }
}

final class _Export extends WorkspaceExportController {
  final shared = <String>[];

  @override
  Future<ShareResult> shareBytes({
    required String filename,
    required List<int> bytes,
    String? mimeType,
    String? subject,
    Rect? sharePositionOrigin,
  }) async {
    shared.add(filename);
    return const ShareResult('ok', ShareResultStatus.success);
  }
}
