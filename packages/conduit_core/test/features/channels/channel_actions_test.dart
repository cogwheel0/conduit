import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

/// Answers for one channel, and keeps each edit's body.
final class _Server implements HttpClientAdapter {
  _Server(this.stored);

  /// The channel the server has; refused when null.
  final _Json? stored;
  final edits = <Object?>[];
  void Function()? whileReading;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.method == 'POST') {
      edits.add(options.data);
    } else {
      whileReading?.call();
    }
    return ResponseBody.fromString(
      jsonEncode(stored ?? {'detail': 'refused'}),
      stored == null ? 403 : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final file = jsonDecode(
    File('test/fixtures/channel_actions.json').readAsStringSync(),
  ) as _Json;
  for (final (i, c) in (file['actions'] as List).cast<_Json>().indexed) {
    test('channel actions $i', () {
      final actions = channelActions(
        Channel.fromJson({'id': 'c', 'name': 'Fern', ...c['channel'] as _Json}),
        userId: c['viewer'] as String?,
        admin: c['admin'] == true,
      );
      expect([
        if (actions.ownerOrAdmin) 'ownerOrAdmin',
        if (actions.edit) 'edit',
        if (actions.post) 'post',
        if (actions.delete) 'delete',
        if (actions.leave) 'leave',
      ], c['expected']);
    });
  }
  Channel channel(Object? json) =>
      Channel.fromJson({'name': 'Fern', ...json as _Json});
  for (final c in (file['posting'] as List).cast<_Json>()) {
    test('posting: ${c['name']}', () {
      expect(
        channelAcceptsPosts(
          c['channelId'] as String,
          active: c['active'] == null ? null : channel(c['active']),
          listed: (c['listed'] as List?)?.map(channel).toList(),
          userId: c['viewer'] as String?,
        ),
        c['expected'],
      );
    });
  }
  for (final c in (file['messages'] as List).cast<_Json>()) {
    test('a message: ${c['name']}', () {
      final actions = channelMessageActions(
        ChannelMessage.fromJson({
          'id': 'm',
          'content': 'Low tide at six',
          ...c['message'] as _Json,
        }),
        channel: switch (c['channel']) {
          final _Json json => channel({'id': 'c', ...json}),
          _ => null,
        },
        userId: c['viewer'] as String?,
        admin: c['admin'] == true,
      );
      expect([
        if (actions.mine) 'mine',
        if (actions.edit) 'edit',
        if (actions.delete) 'delete',
      ], c['expected']);
    });
  }
  for (final (i, c) in (file['fields'] as List).cast<_Json>().indexed) {
    test('channel fields $i', () {
      final fields = channelEditFields(
        c['name'] as String,
        c['description'] as String?,
      );
      expect(
        fields == null
            ? null
            : {'name': fields.name, 'description': fields.description},
        c['expected'],
      );
    });
  }

  group('an edit', () {
    ApiService apiFor(_Server server) {
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
        authToken: 'token-a',
      )..dio.httpClientAdapter = server;
      addTearDown(api.dispose);
      return api;
    }

    // Stored with a space at its end, which the forms leave out.
    const shown = Channel(id: 'c', name: 'Fern', description: 'Shade ');
    Future<_Json> rename(ApiService api, {bool? isPrivate}) => editChannel(
      api,
      'c',
      shown: shown,
      name: 'Moss',
      description: 'Shade',
      isPrivate: isPrivate,
    );

    // ChannelForm of Open WebUI 0.6.x to 0.7.x: null opens it to everyone.
    for (final access in [
      <String, dynamic>{},
      {
        'read': {
          'group_ids': ['growers'],
          'user_ids': <String>[],
        },
      },
    ]) {
      test(
        'sends back who may read a channel of an older server: $access',
        () async {
          final server = _Server({
            'id': 'c',
            'name': 'Fern',
            'access_control': access,
          });
          await rename(apiFor(server));
          expect(server.edits, [
            {'name': 'Moss', 'access_control': access},
          ]);
        },
      );
    }

    test(
      'keeps what was changed elsewhere since the form was filled in',
      () async {
        final server = _Server({
          'id': 'c',
          'name': 'Fern',
          'description': 'Shade and damp',
          'is_private': true,
        });
        await rename(apiFor(server), isPrivate: false);
        expect(server.edits, [
          {'name': 'Moss', 'description': 'Shade and damp', 'is_private': true},
        ]);
      },
    );

    test('changes whether it is private when that was switched', () async {
      final server = _Server({'id': 'c', 'name': 'Fern', 'is_private': false});
      await rename(apiFor(server), isPrivate: true);
      expect(server.edits, [
        {'name': 'Moss', 'is_private': true},
      ]);
    });

    test('sends nothing when the channel cannot be read', () async {
      final server = _Server(null);
      await expectLater(rename(apiFor(server)), throwsA(isA<DioException>()));
      expect(server.edits, isEmpty);
    });

    test(
      'is not sent as an account that signs in while the channel is read',
      () async {
        final server = _Server({'id': 'c', 'name': 'Fern'});
        final api = apiFor(server);
        server.whileReading = () => api.updateAuthToken('token-b');
        await expectLater(rename(api), throwsA(isA<DioException>()));
        expect(server.edits, isEmpty);
      },
    );
  });
}
