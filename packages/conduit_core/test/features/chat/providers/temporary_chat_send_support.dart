part of 'temporary_chat_send_test.dart';

/// What a send waits for before it goes out.
enum _Wait { settings, model, file }

/// A server that answers every chat at once, but for what [held] names, which
/// it answers once [answer] completes.
final class _Server implements HttpClientAdapter {
  _Wait? held;
  final asked = Completer<void>();
  final answer = Completer<void>();
  final created = <Object?>[];
  final completions = <Map<String, dynamic>>[];
  bool refusesSettings = false;

  /// Run as the settings are read.
  void Function()? onSettings;
  final completed = Completer<void>();

  /// Holds the account's folders as [held] holds an answer.
  bool holdsFolders = false;

  /// What an answer streams from, when it does not come at once.
  StreamController<Uint8List>? streams;

  Future<void> hold(_Wait wait) async {
    if (held == wait) await _wait();
  }

  Future<void> _wait() async {
    if (!asked.isCompleted) asked.complete();
    await answer.future;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = const <String, dynamic>{};
    var status = 200;
    switch (options.path) {
      case '/api/v1/users/user/settings':
        await hold(_Wait.settings);
        onSettings?.call();
        if (refusesSettings) status = 500;
        body = const <String, dynamic>{'ui': <String, dynamic>{}};
      case final path when path.startsWith('/api/v1/files/file-1'):
        await hold(_Wait.file);
        body = const <String, dynamic>{'id': 'file-1', 'filename': 'tides.txt'};
      case '/api/config':
        body = const <String, dynamic>{
          'status': true,
          'version': '0.14.3',
          'features': <String, dynamic>{},
        };
      case '/api/v1/chats/new':
        created.add(options.data);
        body = <String, dynamic>{
          'id': 'server-chat',
          'title': 'New Chat',
          'chat': <String, dynamic>{},
          'created_at': 1782000000,
          'updated_at': 1782000000,
        };
      case '/api/chat/completions':
        completions.add(
          jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>,
        );
        if (!completed.isCompleted) completed.complete();
        if (streams case final streams?) {
          return ResponseBody(
            streams.stream,
            200,
            headers: {
              Headers.contentTypeHeader: ['text/event-stream'],
            },
          );
        }
        body = const <String, dynamic>{
          'choices': [
            {
              'message': {'content': 'Two herons.'},
            },
          ],
        };
      default:
        status = 404;
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

const _model = Model(id: 'model-1', name: 'Model 1');

/// The account's models, which the server may hold back.
final class _Models extends Models {
  _Models(this.server, this.model);
  final _Server server;
  final Model model;

  @override
  Future<List<Model>> build() async {
    await server.hold(_Wait.model);
    return [model];
  }
}

final class _Folders extends Folders {
  _Folders(this.server);
  final _Server server;

  @override
  Future<List<Folder>> build() async {
    final folders = super.build();
    if (server.holdsFolders) await server._wait();
    return folders;
  }
}

final class _Selected extends SelectedModel {
  _Selected(this.model);
  final Model model;

  @override
  Model? build() => model;
}

/// Whether the account may keep chats, which it is told late.
final class _Rights extends Notifier<bool> {
  _Rights(this.enforced);
  final bool enforced;

  @override
  bool build() => enforced;

  void enforce(bool on) => state = on;
}

/// The signed-in account's client, another's after [change].
final class _Client extends Notifier<ApiService> {
  _Client(this.server);
  final _Server server;

  @override
  ApiService build() => _api('first');

  void change() => state = _api('second');

  ApiService _api(String id) {
    final api = ApiService(
      serverConfig: ServerConfig(
        id: id,
        name: 'Server',
        url: 'https://$id.example.test',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    return api;
  }
}

/// A connected socket, whose session a reconnect changes.
final class _Socket extends SocketService {
  _Socket(ServerConfig server) : super(serverConfig: server);
  String session = 'socket-a';

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => session;

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}
