@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    show channelsListProvider;
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/channel_fakes.dart';

void main() {
  // A start without a connection: the channel can't be read.
  test('what an earlier run could not send is told without the server', () async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    (ProviderContainer, ChannelsService) run(String person) {
      final container = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWithValue(null),
          // Nothing can be asked.
          apiServiceProvider.overrideWithValue(null),
          settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          currentUserProvider2.overrideWithValue(
            User(
              id: person,
              username: person,
              email: '$person@example.test',
              role: 'user',
            ),
          ),
          channelsListProvider.overrideWith(ListedChannels.new),
          appDatabaseProvider.overrideWithValue(database),
        ],
      );
      final channels = ChannelsService(container);
      addTearDown(() {
        channels.dispose();
        container.dispose();
      });
      return (container, channels);
    }

    final (before, _) = run('ada');
    final sends = before.read(channelSendsProvider.notifier);
    for (final (channel, thread, words) in [
      ('c1', null, 'In the channel'),
      ('c1', 'm1', 'In its thread'),
      ('c2', null, 'In another one'),
    ]) {
      await expectLater(
        sends.send(channel, content: words, parentId: thread).sent,
        throwsA(anything),
      );
    }
    await pumpEventQueue();

    final (_, channels) = run('ada');
    Future<List<String>> unsent(String channel, [String? thread]) async {
      final told = await channels.unsent(
        ChannelMessagesQuery(channelId: channel, parentId: thread),
      );
      expect(told.messages, isEmpty);
      return [for (final one in told.unsent) one.message.content];
    }

    expect(await unsent('c1'), ['In the channel']);
    expect(await unsent('c1', 'm1'), ['In its thread']);
    expect(await unsent('c3'), isEmpty);
    final (_, others) = run('bea');
    expect(
      (await others.unsent(const ChannelMessagesQuery(channelId: 'c1'))).unsent,
      isEmpty,
    );
  });

  // It went out just before the account was changed: the window asks for it by its name
  // once that account is back.
  for (final taken in [true, false]) {
    test('one that the account was changed over says under which id, '
        '${taken ? 'taken' : 'refused'} by the server', () async {
      final answer = Completer<Map<String, dynamic>>();
      final session = NotifierProvider<_Session, Object>(_Session.new);
      final container = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWithValue(null),
          apiServiceProvider.overrideWithValue(_Posts(answer.future)),
          settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(session),
          ),
          currentUserProvider2.overrideWithValue(null),
          channelsListProvider.overrideWith(ListedChannels.new),
          appDatabaseProvider.overrideWithValue(null),
        ],
      );
      final channels = ChannelsService(container);
      addTearDown(() {
        channels.dispose();
        container.dispose();
      });
      final refused = expectLater(
        channels.post(const ChannelPost(channelId: 'c1', content: 'Low tide')),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
              .having((e) => e.args['sendId'], 'sendId', isNotEmpty),
        ),
      );
      await pumpEventQueue();
      container.read(session.notifier).next();
      taken
          ? answer.complete({
              'id': 'm9',
              'channel_id': 'c1',
              'user_id': 'ada',
              'content': 'Low tide',
              'created_at': 1790000000000000001,
            })
          : answer.completeError(StateError('refused'));
      await refused;
    });
  }
}

class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void next() => state = Object();
}

/// A server that answers a post with [answer].
final class _Posts implements ApiService {
  _Posts(this.answer);

  final Future<Map<String, dynamic>> answer;

  @override
  Future<Map<String, dynamic>> postChannelMessage(
    String channelId, {
    required String content,
    String? tempId,
    String? replyToId,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) => answer;

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
