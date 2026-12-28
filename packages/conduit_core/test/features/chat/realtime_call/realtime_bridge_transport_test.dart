import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_commands.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final class _Socket implements WebSocketChannel {
  final incoming = StreamController<dynamic>();
  final sent = <Map<String, Object?>>[];
  Uri? uri;
  Map<String, String>? headers;
  var closed = false;

  WebSocketChannel connect(
    Uri uri,
    Map<String, String> headers, {
    HttpClient? httpClient,
  }) {
    this.uri = uri;
    this.headers = headers;
    return this;
  }

  void receive(Map<String, Object?> frame) => incoming.add(jsonEncode(frame));

  @override
  Stream<dynamic> get stream => incoming.stream;

  @override
  late final WebSocketSink sink = _Sink(this);

  Object? refused;

  @override
  Future<void> get ready => switch (refused) {
    final error? => Future.error(error),
    null => Future.value(),
  };

  @override
  String? get protocol => null;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Sink implements WebSocketSink {
  _Sink(this._socket);

  final _Socket _socket;

  @override
  void add(Object? data) =>
      _socket.sent.add(jsonDecode(data! as String) as Map<String, Object?>);

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    _socket.closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  group('Open WebUI bridge', () {
    OpenWebUiRealtimeBridge bridge(
      _Socket socket, {
      String? chatId,
      String modelId = 'llama3',
      String? terminalId,
    }) => OpenWebUiRealtimeBridge(
      server: const ServerConfig(
        id: 'server',
        name: 'Home',
        url: 'https://owui.example/sub/',
        customHeaders: {
          'CF-Access-Client-Id': 'id',
          'X-Gate': 'gate-4711-tide',
          'Host': 'evil',
        },
      ),
      token: 'jwt',
      modelId: modelId,
      strings: CoreStrings.of('de'),
      chatId: chatId,
      terminalId: terminalId,
      connect: socket.connect,
    );

    test('signs in with the session token in its first frame', () async {
      final socket = _Socket();
      final ready = bridge(socket).open();
      await _settle();

      check(socket.uri.toString())
          .equals('wss://owui.example/sub/api/v1/audio/realtime');
      check(socket.headers!).containsKey('CF-Access-Client-Id');
      check(socket.headers!.containsKey('Host')).isFalse();
      // A chat the server does not have yet is not named.
      check(socket.sent.single)
          .deepEquals({'type': 'auth', 'token': 'jwt', 'model_id': 'llama3'});

      socket.receive({
        'type': 'bridge.ready',
        'model': 'gpt-realtime',
        'voice': 'marin',
        'sample_rate': 24000,
      });
      check(await ready).equals((model: 'gpt-realtime', voice: 'marin'));
    });

    test('a coding agent is called on its terminal (0.13.1)', () async {
      final socket = _Socket();
      final ready = bridge(
        socket,
        chatId: 'chat-1',
        modelId: 'agent:t1:codex:gpt-5.1',
        terminalId: 't1',
      ).open();
      await _settle();
      check(socket.sent.single).deepEquals({
        'type': 'auth',
        'token': 'jwt',
        'model_id': 'agent:t1:codex:gpt-5.1',
        'chat_id': 'chat-1',
        'terminal_id': 't1',
      });
      socket.receive({
        'type': 'bridge.ready',
        'model': 'm',
        'voice': 'v',
        'sample_rate': 24000,
      });
      await ready;
    });

    test('a bridge closed before it opens connects nothing', () async {
      final socket = _Socket();
      final transport = bridge(socket);
      await transport.close();

      await check(transport.open()).throws<RealtimeBridgeException>();
      check(socket.uri).isNull();
    });

    test('names a saved chat, and passes events through', () async {
      final socket = _Socket();
      final transport = bridge(socket, chatId: 'chat-1');
      final ready = transport.open();
      await _settle();
      check(socket.sent.single['chat_id']).equals('chat-1');
      socket.receive({
        'type': 'bridge.ready',
        'model': 'm',
        'voice': 'v',
        'sample_rate': 24000,
      });
      await ready;

      final events = <Map<String, Object?>>[];
      transport.events.listen(events.add);
      socket.receive({'type': 'bridge.pong'});
      socket.receive({'type': 'input_audio_buffer.speech_started'});
      // One command refused ends no call.
      socket.receive({
        'type': 'bridge.error',
        'message': 'Invalid audio truncation request',
        'fatal': false,
      });
      transport.send(BridgeCommands.ping);
      await _settle();

      check(socket.closed).isFalse();
      check(events.map((event) => event['type']))
          .deepEquals(['bridge.pong', 'input_audio_buffer.speech_started']);
      check(socket.sent.last).deepEquals(BridgeCommands.ping);
    });

    test("the server's refusal ends the call in the app's language, with what "
        'it said', () async {
      final socket = _Socket();
      final transport = bridge(socket);
      final ready = transport.open();
      await _settle();
      socket.receive({
        'type': 'bridge.error',
        // With a header of the account's own.
        'message': 'Call permission denied for gate-4711-tide',
      });

      await check(ready).throws<RealtimeBridgeException>();
      final german = CoreStrings.of('de');
      check(await transport.closed).equals(
        '${german.voiceCallFailed}\n'
        '${german.answerErrorServerSays('Home', 'Call permission denied for [REDACTED]')}',
      );
      check(transport.endKind).equals(ChatVoiceModeError.message);
      check(socket.closed).isTrue();
    });

    test('audio at another rate is refused', () async {
      final socket = _Socket();
      final ready = bridge(socket).open();
      await _settle();
      socket.receive({
        'type': 'bridge.ready',
        'model': 'm',
        'voice': 'v',
        'sample_rate': 16000,
      });

      await check(ready).throws<RealtimeBridgeException>();
    });
  });

  group('Direct bridge', () {
    final profile = DirectConnectionProfile(
      id: 'voice',
      name: 'OpenAI',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://api.openai.com/v1',
      apiKey: 'sk-test',
    );

    DirectRealtimeBridge bridge(_Socket socket) => DirectRealtimeBridge(
      profile: profile,
      model: 'gpt-realtime',
      voice: 'marin',
      transcriptionModel: 'whisper-1',
      connect: socket.connect,
    );

    Future<DirectRealtimeBridge> ready(_Socket socket) async {
      final transport = bridge(socket);
      final opened = transport.open();
      await _settle();
      socket.receive({'type': 'session.created'});
      await _settle();
      socket.receive({'type': 'session.updated'});
      await opened;
      return transport;
    }

    test('configures the voice before the call starts', () async {
      final socket = _Socket();
      final transport = bridge(socket);
      final opened = transport.open();
      await _settle();

      check(socket.uri.toString())
          .equals('wss://api.openai.com/v1/realtime?model=gpt-realtime');
      check(socket.headers)
          .isNotNull()
          .deepEquals({'Authorization': 'Bearer sk-test'});
      check(socket.sent).isEmpty();

      socket.receive({'type': 'session.created'});
      await _settle();
      check(socket.sent.single['type']).equals('session.update');

      socket.receive({'type': 'session.updated'});
      check(await opened).equals((model: 'gpt-realtime', voice: 'marin'));
    });

    test('rejected settings end the call before it starts', () async {
      final socket = _Socket();
      final transport = bridge(socket);
      final opened = transport.open();
      await _settle();
      socket.receive({'type': 'session.created'});
      await _settle();
      socket.receive({
        'type': 'error',
        'error': {'code': 'invalid_value', 'message': 'secret prompt text'},
      });

      await check(opened).throws<RealtimeBridgeException>();
      check(await transport.closed)
          .isNotNull()
          .not((it) => it.contains('secret'));
      check(transport.endKind).equals(ChatVoiceModeError.callRefused);
    });

    test('a socket that does not open says why', () async {
      for (final (error, kind) in [
        for (final (status, kind) in [
          for (final redirect in [301, 302, 307, 308])
            (redirect, ChatVoiceModeError.callCutOff),
          (400, ChatVoiceModeError.callRefused),
          (401, ChatVoiceModeError.callRefused),
          (402, ChatVoiceModeError.callRefused),
          (404, ChatVoiceModeError.callRefused),
          (408, ChatVoiceModeError.timeout),
          (429, ChatVoiceModeError.callCutOff),
          (502, ChatVoiceModeError.callCutOff),
          (504, ChatVoiceModeError.timeout),
        ])
          (WebSocketException('no', status), kind),
        (TimeoutException('no'), ChatVoiceModeError.timeout),
        (const SocketException('no'), ChatVoiceModeError.callCutOff),
      ]) {
        final transport = bridge(
          _Socket()..refused = WebSocketChannelException.from(error),
        );
        await check(transport.open()).throws<RealtimeBridgeException>(
          (it) => it.has((e) => e.kind, 'kind').equals(kind),
        );
        check(because: '$error', transport.endKind).equals(kind);
      }
    });

    test('passes only call events, and answers pings itself', () async {
      final socket = _Socket();
      final transport = await ready(socket);
      final events = <Map<String, Object?>>[];
      transport.events.listen(events.add);

      socket.receive({'type': 'session.updated'});
      socket.receive({'type': 'rate_limits.updated'});
      socket.receive({
        'type': 'error',
        'error': {'code': 'response_cancel_not_active'},
      });
      socket.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'item-1',
        'transcript': 'Hello',
      });
      await _settle();
      final sentBefore = socket.sent.length;
      transport.send(BridgeCommands.ping);
      await _settle();

      check(events.map((event) => event['type'])).deepEquals([
        'conversation.item.input_audio_transcription.completed',
        'bridge.pong',
      ]);
      check(socket.sent.length).equals(sentBefore);
    });

    test('takes words nobody answers out of the voice history', () async {
      final socket = _Socket();
      final transport = await ready(socket);
      final events = <Map<String, Object?>>[];
      transport.events.listen(events.add);
      final sentBefore = socket.sent.length;

      socket.receive({
        'type': 'conversation.item.input_audio_transcription.failed',
        'item_id': 'noise-1',
      });
      await _settle();

      check(socket.sent.sublist(sentBefore)).deepEquals([
        {'type': 'conversation.item.delete', 'item_id': 'noise-1'},
      ]);
      // The call still learns the words could not be made out.
      check(events.single['type'])
          .equals('conversation.item.input_audio_transcription.failed');
    });

    test('translates commands, and a bad one ends the call', () async {
      final socket = _Socket();
      final transport = await ready(socket);
      socket.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'item-1',
        'transcript': 'Hello',
      });
      await _settle();

      transport.send(BridgeCommands.respondToInput('item-1'));
      check(socket.sent.last).deepEquals({
        'type': 'response.create',
        'response': {
          'metadata': {'input_item_id': 'item-1'},
        },
      });

      transport.send(BridgeCommands.respondToInput('item-1'));
      check(await transport.closed).equals('Unknown or already answered input');
    });

    test('a provider error after the start ends the call quietly', () async {
      final socket = _Socket();
      final transport = await ready(socket);
      socket.receive({
        'type': 'error',
        'error': {'code': 'server_error', 'message': 'key sk-live-123'},
      });

      check(await transport.closed)
          .equals('The voice provider rejected a request.');
      check(transport.endKind).equals(ChatVoiceModeError.callCutOff);
    });
  });
}
