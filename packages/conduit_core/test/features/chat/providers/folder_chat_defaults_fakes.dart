part of 'folder_chat_defaults_test.dart';

const _previous = Model(id: 'previous', name: 'Previous chat model');
const _fallback = Model(id: 'fallback', name: 'User default');
const _modelA = Model(id: 'm-a', name: 'Model A');
const _modelB = Model(id: 'm-b', name: 'Model B');

const _offered = [_modelA, _modelB, _fallback];

enum _Wait {
  savedPick('a saved model is about to be picked', ['m-b']),
  retiredSaved('the user default replaces retired saved models', ['retired']),
  serverDefault('the server default is being resolved', null),
  defaultResolution('the user default is being resolved', null),
  // The cache says Model A; the held answer, Model B.
  folderDetail("the folder's own defaults are being read", ['m-a']);

  const _Wait(this.label, this.saved);

  final String label;
  final List<Object?>? saved;
}

class _GatedModels extends Models {
  _GatedModels(this.gate);

  Completer<List<Model>> gate;

  @override
  Future<List<Model>> build() async {
    return _read = await gate.future;
  }

  List<Model>? _read;

  /// Whether a list that came counts as the server's own.
  static var fromServer = false;

  @override
  bool get openWebUiHasAnswered => fromServer && _read != null;

  @override
  List<Model>? get allModels => openWebUiHasAnswered ? _read : null;

  @override
  Future<List<Model>?> serverModelsJustRead() async =>
      fromServer ? allModels : await super.serverModelsJustRead();
}

class _Selected extends SelectedModel {
  @override
  Model? build() => _previous;
}

class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void rotate() => state = Object();
}

class _Account extends SettledActiveAccountId {
  @override
  String? build() => null;

  void use(String id) => state = id;
}

final _epochProvider = NotifierProvider<_Epoch, Object>(_Epoch.new);

class _Token extends Notifier<String?> {
  @override
  String? build() => 'token';

  void settle(String? token) => state = token;
}

final _tokenProvider = NotifierProvider<_Token, String?>(_Token.new);

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

/// No request of a test leaves the machine: one the fake does not answer fails.
class _NoNetwork implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => throw StateError('not answered here: ${options.path}');

  @override
  void close({bool force = false}) {}
}

/// The server's folder-by-id answers. A folder it has no answer for is a
/// failed request (offline), and [hold] keeps every answer back until
/// [release].
class _ServerApi extends ApiService {
  _ServerApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Server A',
          url: 'https://server-a.example.test',
        ),
        workerManager: WorkerManager(),
      ) {
    dio.httpClientAdapter = _NoNetwork();
  }

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async => offers;

  /// Its models, the hidden ones too.
  List<Model> offers = _offered;

  final defaultAsked = Completer<void>();
  final defaultAnswer = Completer<String?>();
  int defaultAsks = 0;

  /// Whether only the first question is ever answered.
  bool answersOnce = false;

  @override
  Future<String?> getDefaultModel({List<Model>? listed}) {
    if (!defaultAsked.isCompleted) defaultAsked.complete();
    return ++defaultAsks > 1 && answersOnce
        ? Completer<String?>().future
        : defaultAnswer.future;
  }

  final answers = <String, Map<String, dynamic>>{};
  Completer<void>? _gate;

  void hold() => _gate = Completer<void>();

  void release() => _gate!.complete();

  @override
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await _gate?.future;
    final answer = answers[id];
    if (answer != null) return answer;
    throw DioException(
      requestOptions: RequestOptions(path: '/api/v1/folders/$id'),
      type: DioExceptionType.connectionError,
    );
  }
}

/// The project data the server holds for [id], as `GET /folders/{id}` answers.
Map<String, dynamic> _detail(String id, {Object? modelIds}) => {
  'id': id,
  'name': id,
  'created_at': 1,
  'updated_at': 3,
  'data': {'system_prompt': 'Folder prompt', 'model_ids': modelIds},
};

/// A listed folder. The server's real list is [lean] and has no `data` at all.
Map<String, dynamic> _folder(
  String id, {
  List<Object?>? modelIds,
  bool lean = false,
}) => {
  'id': id,
  'name': id,
  'created_at': 1,
  'updated_at': 2,
  if (lean) ...{
    'meta': null,
    'is_expanded': false,
    'unread_count': 0,
  } else
    'data': {
      'system_prompt': 'Folder prompt',
      'files': [
        {'type': 'collection', 'id': 'kb-1', 'name': 'Docs'},
      ],
      'model_ids': ?modelIds,
    },
};

final _callProvider = FutureProvider(
  (ref) => resolveVoiceCallEligibility(ref, newChat: true),
);

final _hastyCall = FutureProvider(
  (ref) => resolveVoiceCallEligibility(ref, readinessTimeout: Duration.zero),
);

typedef _Since = void Function(ProviderContainer);
typedef _Start = Future<void> Function(
  ProviderContainer c,
  void Function() showChat,
);

