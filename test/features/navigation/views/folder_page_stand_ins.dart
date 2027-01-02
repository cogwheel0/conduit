part of 'folder_page_test.dart';

class _TestKnowledge extends WorkspaceKnowledge {
  @override
  Future<WorkspaceCollectionState<WorkspaceKnowledgeSummary>> build() async =>
      const WorkspaceCollectionState(
        items: [
          WorkspaceKnowledgeSummary(id: 'kb-1', name: 'Docs', userId: 'owner'),
        ],
        total: 1,
      );
}

/// The Workspace screen's list as someone left it: searched and filtered, so
/// it holds one match and says there is nothing more.
class _FilteredKnowledge extends WorkspaceKnowledge {
  @override
  Future<WorkspaceCollectionState<WorkspaceKnowledgeSummary>> build() async =>
      const WorkspaceCollectionState(
        query: 'alpha',
        view: 'created',
        items: [
          WorkspaceKnowledgeSummary(id: 'kb-2', name: 'Alpha', userId: 'owner'),
        ],
        total: 1,
      );
}

class _TestUserFiles extends UserFiles {
  _TestUserFiles(this.files);

  final List<FileInfo> files;

  @override
  Future<List<FileInfo>> build() async {
    final api = ref.read(apiServiceProvider);
    if (api is _ProjectApi) {
      api.fileReads++;
      if (api.filesAway) throw StateError('offline');
    }
    return files;
  }
}

class _QuietAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    '{}',
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

/// Save says that the server is away, and the sheet stays for another try.
Future<void> _saveWhileAway(
  WidgetTester tester,
  _FakeFolderApiService api,
) async {
  api.away = true;
  await tester.ensureVisible(find.text('Save'));
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
  expect(find.textContaining('Unable to connect to server'), findsOneWidget);
  api.away = false;
  await tester.pump(const Duration(seconds: 10));
  await tester.pumpAndSettle();
}

class _FakeFolderApiService extends Fake implements ApiService {
  bool away = false;
  Completer<void>? held;
  String? lastUpdatedName;
  Map<String, dynamic>? lastUpdatedMeta;
  Map<String, dynamic>? lastUpdatedData;

  Map<String, dynamic> _folder = <String, dynamic>{
    'id': 'work',
    'name': 'Server Work',
    'meta': <String, dynamic>{'icon': 'briefcase'},
    'data': <String, dynamic>{'system_prompt': 'Be helpful'},
    'items': <String, dynamic>{'chats': <String>[]},
  };

  @override
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    Object? authSnapshot,
  }) async {
    if (id != 'work') {
      return null;
    }
    return Map<String, dynamic>.from(_folder);
  }

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    Object? authSnapshot,
  }) async => <String, dynamic>{};

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    String? parentId,
  }) async {
    await held?.future;
    if (away) throw const OpenWebUiNotConnectedException();
    lastUpdatedName = name;
    lastUpdatedMeta = meta == null ? null : Map<String, dynamic>.from(meta);
    lastUpdatedData = data == null ? null : Map<String, dynamic>.from(data);

    final updatedFolder = Map<String, dynamic>.from(_folder);
    if (name != null) {
      updatedFolder['name'] = name;
    }
    if (meta != null) {
      updatedFolder['meta'] = Map<String, dynamic>.from(meta);
    }
    if (data != null) {
      updatedFolder['data'] = Map<String, dynamic>.from(data);
    }
    if (parentId != null) {
      updatedFolder['parent_id'] = parentId;
    }
    _folder = updatedFolder;

    return Map<String, dynamic>.from(_folder);
  }
}
