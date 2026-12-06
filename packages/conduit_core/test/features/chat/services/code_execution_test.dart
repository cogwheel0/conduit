import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/services/code_execution.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show withChatStorageProvenance;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// `/api/config` as Open WebUI 0.13.4 publishes it: the flag under
/// `features`, the engine under `code`, both only for a signed-in account
/// with the `user` or `admin` role.
Map<String, dynamic> _config({
  bool signedIn = true,
  Object? enabled = true,
  String? engine = 'jupyter',
}) => <String, dynamic>{
  'status': true,
  'name': 'Open WebUI',
  'version': '0.13.4',
  'features': <String, dynamic>{
    'auth': true,
    if (signedIn) 'enable_code_execution': ?enabled,
  },
  if (signedIn)
    'code': <String, dynamic>{'engine': ?engine, 'interpreter_engine': 'none'},
};

/// An Open WebUI server: its config, and the execute route answering
/// [execute].
class _Server implements HttpClientAdapter {
  Map<String, dynamic> config = _config();
  Map<String, dynamic> execute = const <String, dynamic>{};
  final executed = <({String? authorization, Object? body})>[];

  ResponseBody _json(Object body, {int status = 200}) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          Headers.contentTypeHeader: ['application/json; charset=utf-8'],
        },
      );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    switch (options.path) {
      case '/api/config':
        return _json(config);
      case '/api/v1/utils/code/execute':
        executed.add((
          authorization: options.headers['Authorization'] as String?,
          body: options.data,
        ));
        return _json(execute);
    }
    return _json(const <String, dynamic>{}, status: 404);
  }

  @override
  void close({bool force = false}) {}
}

ApiService _api(_Server server, {String token = 'token-a'}) {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'server-1',
      name: 'server-1',
      url: 'https://example.com',
    ),
    workerManager: WorkerManager(),
    authToken: token,
  );
  api.dio.httpClientAdapter = server;
  addTearDown(api.dispose);
  return api;
}

String _png(int size) => base64.encode(List<int>.filled(size, 7));

Conversation _chat({
  Map<String, dynamic> metadata = const <String, dynamic>{},
  List<ChatMessage> messages = const <ChatMessage>[],
}) => Conversation(
  id: 'chat-1',
  title: 'Synthetic chat',
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
  messages: messages,
  metadata: metadata,
);

ChatMessage _answer(String? transport) => ChatMessage(
  id: 'answer-1',
  role: 'assistant',
  content: 'print(1)',
  timestamp: DateTime.utc(2026),
  metadata: <String, dynamic>{'transport': ?transport},
);

void main() {
  group('the server decides Run', () {
    Future<BackendConfig> read(Map<String, dynamic> body) async {
      final server = _Server()..config = body;
      return (await _api(server).getBackendConfig())!;
    }

    test('a server running Jupyter offers it', () async {
      final config = await read(_config());

      check(config.codeExecutionEngine).equals('jupyter');
      check(config.runsCodeOnServer).isTrue();
    });

    test('an unset flag counts as on, as the web client reads it', () async {
      check((await read(_config(enabled: null))).runsCodeOnServer).isTrue();
    });

    test('code execution turned off is no Run', () async {
      check((await read(_config(enabled: false))).runsCodeOnServer).isFalse();
    });

    test('the browser engine is no Run: nothing runs here', () async {
      check((await read(_config(engine: 'pyodide'))).runsCodeOnServer)
          .isFalse();
    });

    test('an account the server tells nothing (pending) has no Run', () async {
      check((await read(_config(signedIn: false))).runsCodeOnServer).isFalse();
    });

    test('a config read from another server is not this one\'s', () async {
      final config = (await read(_config())).copyWith(serverId: 'server-2');

      check(codeExecutionAvailableFor(config: config, serverId: 'server-1'))
          .isFalse();
      check(codeExecutionAvailableFor(config: config, serverId: 'server-2'))
          .isTrue();
    });
  });

  group('which chats offer Run', () {
    test('an Open WebUI chat does', () {
      check(
        chatRunsCode(
          withChatStorageProvenance(_chat(), ChatStorageKind.openWebUi),
        ),
      ).isTrue();
    });

    test('a Direct or LibreChat chat does not', () {
      for (final storage in [
        ChatStorageKind.directLocal,
        ChatStorageKind.libreChat,
      ]) {
        check(
          because: storage.name,
          chatRunsCode(withChatStorageProvenance(_chat(), storage)),
        ).isFalse();
      }
    });

    test('a temporary chat answered by Direct or Hermes does not', () {
      check(chatRunsCode(_chat(messages: [_answer(null)]), temporary: true))
          .isTrue();
      for (final transport in ['direct', 'hermesRun']) {
        check(
          because: transport,
          chatRunsCode(_chat(messages: [_answer(transport)]), temporary: true),
        ).isFalse();
      }
    });
  });

  group('a run', () {
    test('sends the code and reads the output as the web client splits '
        'it', () async {
      final picture = _png(12);
      final drawn = _png(20);
      final server = _Server()
        ..execute = <String, dynamic>{
          'stdout': 'one\ndata:image/png;base64,$picture\ntwo',
          'stderr': '\x1B[0;31mValueError\x1B[0m: synthetic',
          'result': 'data:image/png;base64,$drawn\n42',
        };
      final api = _api(server);

      final output = await runCodeOnServer(
        api,
        'print(1)',
        auth: api.captureAuthSnapshot(),
      );

      check(server.executed.single.body).isA<Map<dynamic, dynamic>>()
        ..['code'].equals('print(1)')
        ..length.equals(1);
      check(output.stdout).equals('one\ntwo');
      check(output.stderr).equals('ValueError: synthetic');
      check(output.result).equals('42');
      check(output.images).deepEquals([picture, drawn]);
      check(output.truncated).isFalse();
    });

    test('goes out with the sign-in it began under, or not at all', () async {
      final server = _Server()..execute = <String, dynamic>{'stdout': 'x'};
      final api = _api(server);
      final began = api.captureAuthSnapshot();
      await runCodeOnServer(api, 'a = 1', auth: began);
      check(server.executed.single.authorization).equals('Bearer token-a');

      api.updateAuthToken('token-b');

      await check(runCodeOnServer(api, 'a = 1', auth: began))
          .throws<DioException>();
      check(server.executed).length.equals(1);
    });
  });

  group('output is bounded', () {
    test('text past the limit is cut and says so', () {
      final output = CodeRunOutput.fromServer(<String, dynamic>{
        'stdout': 'x' * (kCodeRunTextLimit + 5),
      });

      check(output.stdout.length).equals(kCodeRunTextLimit);
      check(output.truncated).isTrue();
    });

    test('a cut never ends in half a character', () {
      // The limit falls between the two halves of the emoji's UTF-16 pair.
      final output = CodeRunOutput.fromServer(<String, dynamic>{
        'stdout': '${'x' * (kCodeRunTextLimit - 1)}\u{1F525} and more',
      });

      final last = output.stdout.codeUnitAt(output.stdout.length - 1);
      check(last >= 0xD800 && last <= 0xDBFF).isFalse();
      check(output.stdout.length).equals(kCodeRunTextLimit - 1);
      check(output.truncated).isTrue();
    });

    test('pictures past the count are left out and it says so', () {
      final lines = List.generate(
        kCodeRunImageLimit + 1,
        (i) => 'data:image/png;base64,${_png(4 + i)}',
      ).join('\n');
      final output = CodeRunOutput.fromServer(<String, dynamic>{
        'result': lines,
      });

      check(output.images.length).equals(kCodeRunImageLimit);
      check(output.result).isEmpty();
      check(output.truncated).isTrue();
    });

    test('a picture of exactly the byte limit is kept, one byte more is '
        'not', () {
      CodeRunOutput run(int size) => CodeRunOutput.fromServer(<String, dynamic>{
        'result': 'data:image/png;base64,${_png(size)}',
      });

      final fits = run(kCodeRunImageBytesLimit);
      check(fits.images.length).equals(1);
      check(fits.truncated).isFalse();
      final over = run(kCodeRunImageBytesLimit + 1);
      check(over.images).isEmpty();
      check(over.truncated).isTrue();
    });

    test('a line that is not a picture is dropped, not shown as text', () {
      final output = CodeRunOutput.fromServer(<String, dynamic>{
        'stdout': 'data:image/png;base64,not base64!\nok',
      });

      check(output.images).isEmpty();
      check(output.stdout).equals('ok');
    });
  });
}
