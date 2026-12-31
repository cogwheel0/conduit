import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/testing/fake_librechat_server.dart';

const _root = '00000000-0000-0000-0000-000000000000';

/// LibreChat's generation routes, scripted: each start is recorded and
/// answered from [startAnswers] (else "started"), and each subscription gets
/// a stream the test writes frames into.
final class ScriptedLibreChat {
  ScriptedLibreChat(this.fake) {
    fake
      ..on('POST', '/api/agents/chat/([^/]+)', (request, match) {
        final body = Map<String, dynamic>.from(request.data as Map);
        starts.add(body);
        if (startAnswers.isNotEmpty) return startAnswers.removeAt(0)(body);
        final id = body['conversationId'] as String? ?? newConversationId;
        return FakeLibreChatResponse.json({
          'streamId': id,
          'conversationId': id,
          'generationCreatedAt': 42,
          'status': 'started',
        });
      })
      ..on('POST', '/api/agents/chat/abort', (request, match) async {
        aborts.add(Map<String, dynamic>.from(request.data as Map));
        _abortSeen.add(null);
        await abortHold?.future;
        emit({
          'final': true,
          'aborted': true,
          'responseMessage': {
            'messageId': lastResponseId,
            'content': [
              {'type': 'text', 'text': 'Stopped here'},
            ],
          },
        });
        end();
        return FakeLibreChatResponse.json({'success': true});
      })
      ..on(
        'GET',
        '/api/agents/chat/status/(.+)',
        (request, match) => FakeLibreChatResponse.json({'active': false}),
      )
      ..on('GET', '/api/agents/chat/stream/(.+)', (request, match) {
        final controller = StreamController<Uint8List>();
        streams.add(controller);
        _streamOpened.add(null);
        return FakeLibreChatResponse(
          200,
          contentType: 'text/event-stream',
          stream: controller.stream,
        );
      })
      ..on(
        'GET',
        '/api/endpoints',
        (request, match) => FakeLibreChatResponse.json({
          'Ollama': {
            'order': 1,
            'type': 'custom',
            'modelDisplayLabel': 'Ollama',
          },
        }),
      )
      ..on(
        'GET',
        '/api/models',
        (request, match) => FakeLibreChatResponse.json({
          'Ollama': ['llama3.2'],
        }),
      )
      ..on(
        'GET',
        '/api/agents',
        (request, match) =>
            FakeLibreChatResponse.json({'data': <Object>[], 'has_more': false}),
      );
  }

  final FakeLibreChatServer fake;
  final List<Map<String, dynamic>> starts = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> aborts = <Map<String, dynamic>>[];

  /// Holds the server's answer to an abort, and its aborted frame, until it
  /// completes.
  Completer<void>? abortHold;

  final _streamOpened = StreamController<void>.broadcast(sync: true);
  final _abortSeen = StreamController<void>.broadcast(sync: true);

  /// The next reply stream the server opens.
  Future<void> get nextStream => _streamOpened.stream.first;

  /// The next abort the server is asked for.
  Future<void> get nextAbort => _abortSeen.stream.first;
  final List<StreamController<Uint8List>> streams =
      <StreamController<Uint8List>>[];
  final List<FakeLibreChatResponse Function(Map<String, dynamic>)>
  startAnswers = <FakeLibreChatResponse Function(Map<String, dynamic>)>[];
  String newConversationId = 'conv-new';
  String lastResponseId = 'a-srv';

  void emit(Map<String, dynamic> json) => emitOn(streams.last, json);

  /// Sends [json] on [stream] alone, one of several following a reply.
  void emitOn(StreamController<Uint8List> stream, Map<String, dynamic> json) =>
      stream.add(
        Uint8List.fromList(
          utf8.encode('event: message\ndata: ${jsonEncode(json)}\n\n'),
        ),
      );

  void end() {
    if (!streams.last.isClosed) unawaited(streams.last.close());
  }

  void created(String userId, String text, {String parent = _root}) => emit({
    'created': true,
    'message': {
      'messageId': userId,
      'parentMessageId': parent,
      'text': text,
      'isCreatedByUser': true,
    },
  });

  void text(String responseId, String chunk, {String step = 'step-text'}) {
    lastResponseId = responseId;
    emit({
      'event': 'on_run_step',
      'data': {
        'id': step,
        'runId': responseId,
        'index': 0,
        'stepDetails': {'type': 'message_creation'},
      },
    });
    emit({
      'event': 'on_message_delta',
      'data': {
        'id': step,
        'delta': {
          'content': [
            {'type': 'text', 'text': chunk},
          ],
        },
      },
    });
  }

  void finish(String responseId, String full) {
    emit({
      'final': true,
      'responseMessage': {
        'messageId': responseId,
        'content': [
          {'type': 'text', 'text': full},
        ],
      },
    });
    end();
  }
}
