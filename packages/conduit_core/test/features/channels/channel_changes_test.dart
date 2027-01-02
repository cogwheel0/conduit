// Reactions, pins, edits and deletions show before the server has answered,
// and go back to what the server has when it refuses them.
import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_answer_gone.dart';
import 'package:conduit_core/features/channels/providers/channel_changes.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_reactions.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ada = User(id: 'ada', username: 'ada', email: 'a@x', role: 'user');

/// The requests, each answered by hand.
final class _Server implements ApiService {
  final asked = <(String, Completer<Object?>)>[];

  Future<Object?> _ask(String what) {
    final answer = Completer<Object?>();
    asked.add((what, answer));
    return answer.future;
  }

  List<String> get requests => [for (final (what, _) in asked) what];

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => _rows;

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => [_rows[1]];

  @override
  Future<bool> addMessageReaction(String c, String id, String name) async =>
      await _ask('+$name') as bool? ?? true;

  @override
  Future<bool> removeMessageReaction(String c, String id, String name) async =>
      await _ask('-$name') as bool? ?? true;

  @override
  Future<Map<String, dynamic>?> pinMessage(
    String c,
    String id, {
    required bool isPinned,
  }) async {
    if (await _ask('pin $isPinned') == false) return null;
    return {'id': id, 'is_pinned': isPinned, 'pinned_by': 'ada'};
  }

  @override
  Future<Map<String, dynamic>> updateChannelMessage(
    String c,
    String id, {
    required String content,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    await _ask('edit $content');
    return {'id': id, 'content': content};
  }

  @override
  Future<Map<String, dynamic>?> getChannelMessage(String c, String id) async =>
      await _ask('read') as Map<String, dynamic>?;

  @override
  Future<void> deleteChannelMessage(String c, String id) => _ask('delete');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _row(String id, int at) => {
  'id': id,
  'content': 'Two ropes',
  'user_id': 'ada',
  'user': {'id': 'ada', 'name': 'Ada'},
  'created_at': at,
};
final _rows = [_row('m3', 3), _row('m2', 2), _row('m1', 1)];

final class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();
  void next() => state = Object();
}

final _epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);

void main() {
  late _Server server;
  late ProviderContainer container;

  ChannelChanges changes() => container.read(channelChangesProvider.notifier);
  List<ChannelMessage> held() =>
      container.read(channelMessagesProvider('c')).requireValue;
  List<ChannelMessage> shown() => shownChannelMessages(
    held(),
    container.read(channelChangesProvider),
    _ada,
  );
  ChannelMessage? m2(List<ChannelMessage> messages) =>
      messages.where((m) => m.id == 'm2').firstOrNull;
  List<String> mine(ChannelMessage message) => [
    for (final r in reactionsByEmoji(message.reactions, userId: 'ada'))
      if (r.mine.isNotEmpty) r.emoji,
  ];

  /// [body] in a channel that is read and whose message m2 has its thread open.
  void inChannel(void Function(FakeAsync async) body) => fakeAsync((async) {
    server = _Server();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epoch),
        ),
        currentUserProvider2.overrideWithValue(_ada),
      ],
    );
    container
      ..listen(channelMessagesProvider('c'), (_, _) {})
      ..listen(threadMessagesProvider('c', 'm2'), (_, _) {})
      ..listen(channelChangesProvider, (_, _) {});
    async.elapse(const Duration(seconds: 1));
    expect(held(), hasLength(3));
    body(async);
    container.dispose();
  });

  /// [change]'s errors, as whoever asked for it hears them.
  List<Object> heard(Iterable<Future<void>> change) {
    final errors = <Object>[];
    for (final future in change) {
      unawaited(future.then((_) {}, onError: errors.add));
    }
    return errors;
  }

  final actions =
      <
        String,
        ({Future<void> Function() press, bool Function(ChannelMessage?) done})
      >{
        'a reaction': (
          press: () => changes().react('c', m2(held())!, '👍', on: true),
          done: (m) => mine(m!).length == 1,
        ),
        'a pin': (
          press: () => changes().pin('c', m2(held())!, pinned: true),
          done: (m) => m!.isPinned,
        ),
        'an edit': (
          press: () => changes().edit('c', 'm2', 'Three ropes'),
          done: (m) => m!.content == 'Three ropes',
        ),
        'a deletion': (
          press: () => changes().delete('c', 'm2'),
          done: (m) => m == null,
        ),
      };

  for (final MapEntry(key: name, value: (:press, :done)) in actions.entries) {
    /// Somebody else's reaction, as the socket brings it.
    void othersReaction() => container
        .read(channelMessagesProvider('c').notifier)
        .changeMessage(
          'm2',
          (m) => m.copyWith(
            reactions: const [
              MessageReaction(
                name: 'heart',
                count: 1,
                users: [
                  {'id': 'bea', 'name': 'Bea'},
                ],
              ),
            ],
          ),
        );
    bool hasOthers(ChannelMessage? m) =>
        m!.reactions.any((r) => r.name == 'heart' && r.count == 1);

    test('$name shows with the press, and stays once the server took it', () {
      inChannel((async) {
        final before = held();
        final errors = heard([press()]);
        expect(done(m2(shown())), isTrue);
        expect(held(), before);
        async.flushMicrotasks();
        expect(server.asked, hasLength(1));

        othersReaction();
        expect(done(m2(shown())), isTrue);
        server.asked.single.$2.complete(null);
        async.flushMicrotasks();
        expect(container.read(channelChangesProvider), isEmpty);
        expect(done(m2(held())), isTrue);
        if (m2(held()) case final message?) {
          expect(hasOthers(message), isTrue);
        }
        final replies = container.read(threadMessagesProvider('c', 'm2'));
        expect(done(m2(replies.requireValue)), isTrue);
        expect(errors, isEmpty);
      });
    });

    test('$name the server refuses goes back, with what came meanwhile', () {
      inChannel((async) {
        final errors = heard([press()]);
        async.flushMicrotasks();
        othersReaction();
        server.asked.single.$2.completeError(StateError('no'));
        async.flushMicrotasks();
        expect(errors, hasLength(1));
        expect(container.read(channelChangesProvider), isEmpty);
        expect(shown().map((m) => m.id), ['m3', 'm2', 'm1']);
        expect(done(m2(shown())), isFalse);
        expect(hasOthers(m2(shown())), isTrue);
      });
    });

    test('$name is dropped without a word for another account', () {
      inChannel((async) {
        final errors = heard([press(), press()]);
        async.flushMicrotasks();
        container.read(_epoch.notifier).next();
        async.elapse(const Duration(seconds: 1));
        expect(container.read(channelChangesProvider), isEmpty);
        server.asked.first.$2.completeError(StateError('no'));
        async.elapse(const Duration(seconds: 1));
        expect(server.asked, hasLength(1));
        expect(errors, isEmpty);
        expect(done(m2(shown())), isFalse);
      });
    });
  }

  for (final name in ['a reaction', 'a pin']) {
    test('$name the server answers without having done it goes back', () {
      inChannel((async) {
        final (:press, :done) = actions[name]!;
        final errors = heard([press()]);
        async.flushMicrotasks();
        server.asked.single.$2.complete(false);
        async.flushMicrotasks();
        expect(errors, hasLength(1));
        expect(done(m2(shown())), isFalse);
      });
    });
  }

  for (final (presses, requests) in [
    ([true, false, true], ['+thumbsup']),
    ([true, false], ['+thumbsup', '-thumbsup']),
  ]) {
    test('a reaction pressed ${presses.length} times ends as pressed last', () {
      inChannel((async) {
        Future<void> press(bool on) =>
            changes().react('c', m2(held())!, '👍', on: on);
        final errors = heard([press(presses.first)]);
        async.flushMicrotasks();
        errors.addAll(heard(presses.skip(1).map(press)));
        for (var i = 0; i < server.asked.length; i++) {
          expect(mine(m2(shown())!), hasLength(presses.last ? 1 : 0));
          server.asked[i].$2.complete(null);
          async.flushMicrotasks();
        }
        expect(
          [for (final r in server.requests) r[0]],
          [for (final r in requests) r[0]],
        );
        expect(mine(m2(held())!), hasLength(presses.last ? 1 : 0));
        expect(errors, isEmpty);
      });
    });
  }

  test('a refused reaction that was taken back meanwhile is not told', () {
    inChannel((async) {
      final on = heard([changes().react('c', m2(held())!, '👍', on: true)]);
      async.flushMicrotasks();
      heard([changes().react('c', m2(held())!, '👍', on: false)]);
      server.asked.single.$2.completeError(StateError('no'));
      async.flushMicrotasks();
      expect(on, isEmpty);
      expect(server.asked, hasLength(1));
      expect(mine(m2(shown())!), isEmpty);
    });
  });

  test('a reaction gone under one of its names only is read again', () {
    inChannel((async) {
      ChannelMessage saved(ChannelMessage m, List<String> names) => m.copyWith(
        reactions: [
          for (final name in names)
            MessageReaction(
              name: name,
              count: 1,
              users: const [
                {'id': 'ada'},
              ],
            ),
        ],
      );
      container
          .read(channelMessagesProvider('c').notifier)
          .changeMessage('m2', (m) => saved(m, ['+1', '👍']));
      final off = heard([changes().react('c', m2(held())!, '👍', on: false)]);
      async.flushMicrotasks();
      expect(mine(m2(shown())!), isEmpty);
      server.asked[0].$2.completeError(StateError('no'));
      async.flushMicrotasks();
      server.asked[1].$2.complete(null);
      async.flushMicrotasks();
      expect(server.requests, ['-+1', '-👍', 'read']);
      server.asked[2].$2.complete({
        ..._row('m2', 2),
        'reactions': [
          {
            'name': '+1',
            'count': 1,
            'users': [
              {'id': 'ada'},
            ],
          },
        ],
      });
      async.flushMicrotasks();
      expect(off, hasLength(1));
      expect(m2(shown())!.reactions.single.name, '+1');
    });
  });

  group('a message that is answered', () {
    bool gone(String id) => container.read(
      channelAnswerGoneProvider((channelId: 'c', messageId: id)),
    );
    void answers(FakeAsync async, String id) {
      container.listen(
        channelAnswerGoneProvider((channelId: 'c', messageId: id)),
        (_, _) {},
      );
      async.flushMicrotasks();
    }

    test('is asked about again with the next read where the server could not '
        'be asked, and then no more', () {
      inChannel((async) {
        answers(async, 'older');
        expect(server.requests, ['read']);
        server.asked[0].$2.completeError(StateError('offline'));
        async.flushMicrotasks();
        expect(gone('older'), isFalse);

        void readAgain() {
          container.read(channelMessagesProvider('c').notifier).readAgain();
          async.elapse(const Duration(seconds: 1));
        }

        readAgain();
        expect(server.requests, ['read', 'read']);
        server.asked[1].$2.complete(_row('older', 0));
        async.flushMicrotasks();
        readAgain();
        expect(server.requests, ['read', 'read']);
        expect(gone('older'), isFalse);
      });
    });

    test('is asked about where deleting it is refused once the channel is '
        'without it', () {
      inChannel((async) {
        answers(async, 'm1');
        heard([changes().delete('c', 'm1')]);
        async.flushMicrotasks();
        expect(gone('m1'), isTrue);
        container
            .read(channelMessagesProvider('c').notifier)
            .removeMessage('m1');
        async.flushMicrotasks();
        server.asked.single.$2.completeError(StateError('no'));
        async.elapse(Duration.zero);
        expect(server.requests, ['delete', 'read']);
        server.asked[1].$2.complete(null);
        async.flushMicrotasks();
        expect(gone('m1'), isTrue);
      });
    });
  });

  test('changes of one message are asked for one after the other', () {
    inChannel((async) {
      final first = heard([changes().edit('c', 'm2', 'Three ropes')]);
      final second = heard([changes().edit('c', 'm2', 'Four ropes')]);
      final gone = heard([changes().delete('c', 'm2')]);
      async.flushMicrotasks();
      expect(server.requests, ['edit Three ropes']);
      // Refused, though newer words are wanted already: nothing to say.
      server.asked[0].$2.completeError(StateError('no'));
      async.flushMicrotasks();
      expect(server.requests.last, 'edit Four ropes');
      server.asked[1].$2.complete(null);
      async.flushMicrotasks();
      expect(server.requests.last, 'delete');
      expect(m2(shown()), isNull);
      server.asked[2].$2.completeError(StateError('no'));
      async.flushMicrotasks();
      expect(m2(shown())!.content, 'Four ropes');
      expect([first.length, second.length, gone.length], [0, 0, 1]);
    });
  });
}
