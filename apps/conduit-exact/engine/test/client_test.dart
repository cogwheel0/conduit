import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_engine/client.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:test/test.dart';

import '../../../../packages/conduit_services/test/support/scripted_openai.dart';

void main() {
  test(
    'a headless session attaches a document and streams without a Flutter view',
    () async {
      final directory = await Directory.systemTemp.createTemp('exact-test-');
      addTearDown(() => directory.delete(recursive: true));
      final provider = await ScriptedOpenAi.start();
      addTearDown(provider.close);
      final complete = Completer<void>();
      final frames = <Future<String>>[];
      late final EngineClient client;
      client = await EngineClient.start(
        path: directory.path,
        master: base64.encode(Uint8List(32)),
        sessionToken: 'synthetic-session',
        changed: (topic) async {
          if (topic == 'answer') {
            frames.add(client.request({'method': 'latest'}));
          }
          if (topic == 'thread' && !complete.isCompleted) complete.complete();
        },
      );
      addTearDown(client.dispose);
      Future<Map<String, dynamic>> call(
        String method, [
        Map<String, dynamic> params = const {},
      ]) async {
        final response = jsonDecode(
          await client.request({'method': method, 'params': params}),
        ) as Map;
        expect(response['error'], isNull, reason: method);
        return response['result'] as Map<String, dynamic>;
      }

      final handshake = await call('system.handshake', {
        'protocolVersion': kConduitProtocolVersion,
        'clientName': 'conduit-exact',
        'clientVersion': '1',
        'windowKind': 'main',
        'locale': 'en',
      });
      expect(handshake['capabilities']['notOffered'], contains('apple'));
      await call('direct.save', {
        'kind': 'openai',
        'name': 'Garden',
        'baseUrl': provider.baseUrl,
        'manualModelIds': ['scripted-model'],
      });
      await call('direct.setPreferred', {'preferred': true});
      final models = await call('models.list');
      final model = (models['models'] as List).first['id'] as String;
      final file = await File('${directory.path}/garden.txt')
          .writeAsString('Garden: fern');
      final refused = await client.request({
        'method': 'upload',
        'params': {
          'localFile': file.path,
          'route': ConduitHttpRoutes.directFiles,
          'headers': {
            'x-conduit-filename': 'garden.txt',
            'x-conduit-model': Uri.encodeComponent(model),
            'x-conduit-tray':
                'a.txt:1:file,b.txt:1:file,c.txt:1:file,d.txt:1:file',
            'content-type': 'text/plain',
          },
        },
      });
      expect(jsonDecode(refused), {
        'error': {
          'data': {
            'code': ConduitErrorCodes.invalidParams,
            'args': {'reason': 'tooManyDocuments', 'limit': '4'},
          },
        },
      });
      final held = await call('upload', {
        'localFile': file.path,
        'route': ConduitHttpRoutes.directFiles,
        'headers': {
          'x-conduit-filename': 'garden.txt',
          'x-conduit-model': Uri.encodeComponent(model),
          'content-type': 'text/plain',
        },
      });
      expect(held['name'], 'garden.txt');
      await call('events.subscribe', {
        'events': ['turn.blocks', 'turn.completed', 'turn.failed'],
        'scopes': [],
      });
      final accepted = await call('turns.send', {
        'text': 'Which plant?',
        'model': model,
        'fileIds': [held['id']],
      });
      await call('events.subscribe', {
        'events': ['turn.blocks', 'turn.completed', 'turn.failed'],
        'scopes': [accepted['chatId']],
      });
      await complete.future;
      final events = (await Future.wait(frames))
          .map((frame) => jsonDecode(frame)['result'])
          .whereType<Map>();
      expect(
        events.any(
          (e) =>
              e['event'] == 'turn.blocks' &&
              (e['runningIds'] as List).contains(e['payload']['messageId']) &&
              (e['payload']['blocks'] as List).any((b) => b['kind'] == 'text'),
        ),
        isTrue,
      );
      final latest = await call('latest');
      expect(latest['event'], 'turn.completed');
      expect(latest['runningIds'], isNull);
      expect(jsonEncode(provider.requests), contains('Garden: fern'));
      final page = await call('chats.get', {'id': accepted['chatId']});
      expect(
        page['chat']['messages'].first['files'].first['name'],
        'garden.txt',
      );
      final chatId = accepted['chatId'];
      final asked = provider.asked('hold:sprout');
      await call('turns.send', {
        'chatId': chatId,
        'model': model,
        'text': 'hold:sprout Leaves',
      });
      await asked;
      final ref = {'id': chatId};
      expect((await call('queue.get', ref))['offer'], isTrue);
      final queue = await call('queue.add', {
        'chatId': chatId,
        'text': 'Which color?',
      });
      final draftId = queue['drafts'].single['id'];
      final draft = {'chatId': chatId, 'draftId': draftId};
      await call('queue.edit', {...draft, 'text': 'What color?'});
      expect((await call('queue.remove', draft))['drafts'], isEmpty);
      final restored = await call('queue.restore', draft);
      expect(restored['drafts'].single['text'], 'What color?');
      final next = provider.asked('What color?');
      provider.release('sprout');
      await next;
      expect((await call('queue.get', ref))['drafts'], isEmpty);
    },
  );
}
