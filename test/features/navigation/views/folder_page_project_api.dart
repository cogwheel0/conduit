part of 'folder_page_test.dart';

/// A real [ApiService], so the account the editor captures is a real one, with
/// the folder read answered locally and nothing else leaving the test.
class _ProjectApi extends ApiService {
  _ProjectApi(this.detail, this.fileStatus)
    : super(
        serverConfig: const ServerConfig(
          id: 'srv',
          name: 'Server',
          url: 'https://srv.example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'test-token',
      ) {
    dio.httpClientAdapter = _QuietAdapter();
  }

  final Map<String, dynamic>? detail;

  /// The status the server answers a file lookup with; 200 unless listed.
  final Map<String, int> fileStatus;
  final fileLookups = <String>[];
  int updateCalls = 0;

  /// Every knowledge base the server lists, in its order. A query keeps those
  /// whose name contains it, and pages are [knowledgePageSize] long.
  List<WorkspaceKnowledgeSummary> knowledge = const [];
  int knowledgePageSize = 2;
  final knowledgeRequests =
      <({String? query, String? view, String? source, int page})>[];

  /// Requests, keyed `query|page`, answered only once their completer
  /// completes; the answer is computed then, from [knowledge] as it is by
  /// that time.
  final knowledgeHolds = <String, Completer<void>>{};

  /// Requests, keyed `query|page`, that fail once.
  final knowledgeFailures = <String>{};

  /// The account's files, which [_TestUserFiles] reads.
  bool filesAway = false;
  int fileReads = 0;

  @override
  Future<WorkspacePagedResponse<WorkspaceKnowledgeSummary>>
  getWorkspaceKnowledge({
    String? query,
    String? viewOption,
    String? source,
    int page = 1,
  }) async {
    knowledgeRequests.add((
      query: query,
      view: viewOption,
      source: source,
      page: page,
    ));
    final key = '${query ?? ''}|$page';
    await knowledgeHolds[key]?.future;
    if (knowledgeFailures.remove(key)) throw StateError('knowledge $key');
    final needle = (query ?? '').trim().toLowerCase();
    final matching = [
      for (final item in knowledge)
        if (needle.isEmpty || item.name.toLowerCase().contains(needle)) item,
    ];
    return WorkspacePagedResponse(
      items: matching
          .skip((page - 1) * knowledgePageSize)
          .take(knowledgePageSize)
          .toList(),
      total: matching.length,
    );
  }

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    fileLookups.add(fileId);
    final status = fileStatus[fileId] ?? 200;
    if (status == 200) return <String, dynamic>{'id': fileId};
    final request = RequestOptions(path: '/api/v1/files/$fileId');
    throw DioException(
      requestOptions: request,
      response: Response<Object?>(
        requestOptions: request,
        statusCode: status,
        data: <String, dynamic>{'detail': 'File not found'},
      ),
    );
  }

  @override
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => detail;

  /// When set, the settings are answered only once this completes, and
  /// [settingsEntered] marks the wait: an admission suspended mid-flight.
  Completer<void>? holdSettings;
  final settingsEntered = Completer<void>();

  /// Admitting a turn reads the account's settings from the server.
  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async {
    final hold = holdSettings;
    if (hold != null) {
      if (!settingsEntered.isCompleted) settingsEntered.complete();
      await hold.future;
    }
    return const <String, dynamic>{};
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    updateCalls++;
    return null;
  }
}
