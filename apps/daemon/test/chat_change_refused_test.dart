@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';

import '../../../packages/conduit_services/test/support/fake_owui_auth_server.dart';
import 'support/null_sink.dart';
import 'support/runtime.dart';

const String _token = 'cJkVQ1mEo3nT7pZs9YbXwF2gH5LdRaUvNi0KqMtBxCe';
final String _masterKey = base64.encode(List<int>.filled(32, 7));

/// An answer edited in a chat that was deleted on its server, as a window
/// does it: over the daemon's own socket, through the outbox, to a server
/// that answers 401.
///
/// One daemon for the file: `CoreRuntime` keeps process-wide state.
void main() {
  test('a window that subscribes to refused changes is told that the chat it '
      'edited is gone from the server', () async {
    final folder = await Directory.systemTemp.createTemp('conduitd_refused');
    addTearDown(() => folder.delete(recursive: true));
    final config = BootstrapConfig(
      sessionToken: _token,
      masterKey: _masterKey,
      userDataDir: folder.path,
    );
    final directories = DaemonDirectories.create(folder.path);
    final server = DaemonServer(
      config: config,
      directories: directories,
      daemonVersion: '0.0.0-test',
      log: DaemonLog(level: 'error', sink: NullSink()),
    );
    addTearDown(server.stop);
    final port = await server.start();
    server.attachCore(
      await startTestRuntime(folder, config: config, directories: directories),
    );
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    // Chats are served by a server that has models.
    owui.models = const <String>['kiln-model'];
    // No sync cycle runs meanwhile: one that finds the chat gone first takes it
    // out here with its edit, and this is not about that.
    final lists = owui.chats.holdChatLists = Completer<void>();
    addTearDown(lists.complete);
    const chatId = 'chat-7';
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze test');
    (owui.chats.stored[chatId]!['chat'] as Map)['history'] = <String, dynamic>{
      'currentId': 'glaze-a',
      'messages': <String, dynamic>{
        'glaze-q': <String, dynamic>{
          'id': 'glaze-q',
          'parentId': null,
          'childrenIds': <String>['glaze-a'],
          'role': 'user',
          'content': 'How long should the glaze dry?',
          'timestamp': 1764000000,
        },
        'glaze-a': <String, dynamic>{
          'id': 'glaze-a',
          'parentId': 'glaze-q',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': 'A day.',
          'model': 'kiln-model',
          'done': true,
          'timestamp': 1764000001,
        },
      },
    };

    final socket = IOWebSocketChannel.connect(
      Uri.parse('ws://127.0.0.1:$port${ConduitHttpRoutes.rpc}'),
      protocols: buildSubprotocols(_token),
      headers: <String, dynamic>{'Origin': kConduitAppOrigin},
    );
    await socket.ready;
    final window = json_rpc.Peer(socket.cast<String>());
    final refused = <Map<String, dynamic>>[];
    final told = Completer<void>();
    registerEventSink(
      window,
      onEvent: (event) {
        if (event.event != ConduitEvents.chatsChangeRefused) return;
        refused.add(event.payload);
        if (!told.isCompleted) told.complete();
      },
    );
    unawaited(window.listen());
    addTearDown(window.close);
    await callTyped<HandshakeResponse>(
      window,
      ConduitMethods.systemHandshake,
      params: HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.headless,
        locale: 'en',
      ).toJson(),
      decodeResult: HandshakeResponse.fromJson,
    );
    Future<void> follow(List<String> events) => window.sendRequest(
      ConduitMethods.eventsSubscribe,
      EventSubscription(events: events).toJson(),
    );
    await follow([ConduitEvents.chatsChanged]);
    await window.sendRequest(
      ConduitMethods.accountsAdd,
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ).toJson(),
    );
    await window.sendRequest(
      ConduitMethods.authLoginWithPassword,
      const PasswordLogin(
        username: 'ada@example.com',
        password: 'pw-ada',
      ).toJson(),
    );
    Future<Object?> read() => window.sendRequest(
      ConduitMethods.chatsGet,
      const ChatRef(id: chatId).toJson(),
    );
    expect(jsonEncode(await read()), contains('A day.'));

    // The daemon offers a refusal to the windows as it records it.
    final recorded = Completer<void>();
    addTearDown(
      server.events.tap((event, _, _) {
        if (event != ConduitEvents.chatsChangeRefused) return;
        if (!recorded.isCompleted) recorded.complete();
      }),
    );
    owui.chats.stored.remove(chatId);
    await window.sendRequest(
      ConduitMethods.messagesEditAnswer,
      const EditAnswer(
        chatId: chatId,
        messageId: 'glaze-a',
        text: 'Two days, somewhere cool.',
      ).toJson(),
    );

    // The edit is kept here, and a window that never asked for refusals
    // hears of none; the first that does is told.
    expect(jsonEncode(await read()), contains('Two days, somewhere cool.'));
    // The answer to the edit may be sent before the refusal is in.
    await recorded.future;
    expect(refused, isEmpty);
    await follow([ConduitEvents.chatsChangeRefused]);
    await told.future;
    expect(refused, [
      const ChatChangeRefused(
        refusal: ChatRefusalKind.gone,
        title: 'Glaze test',
        settingsOf: chatId,
      ).toJson(),
    ]);
  });
}
