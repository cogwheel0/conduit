import 'package:conduit_core/features/channels/utils/channel_reactions.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:test/test.dart';

void main() {
  MessageReaction saved(String name, List<String> ids) => MessageReaction(
    name: name,
    count: ids.length,
    users: [
      for (final id in ids) {'id': id, 'name': id.toUpperCase()},
    ],
  );

  test('a reaction is one emoji, however it was saved', () {
    for (final (name, emoji) in [
      ('+1', '👍'),
      ('thumbsup', '👍'),
      ('👍', '👍'),
      ('heart', '❤️'),
      ('❤', '❤️'),
      ('❤️', '❤️'),
      ('star', '⭐'),
      ('coffee', '☕'),
      ('flag-no', '🇳🇴'),
      // Not one Open WebUI knows.
      ('team_logo', 'team_logo'),
      ('👍🏽', '👍🏽'),
    ]) {
      expect(reactionEmoji(name), emoji, reason: name);
    }
  });

  test('someone who reacted under two names counts once', () {
    final [thumbs, party] = reactionsByEmoji([
      saved('+1', ['ada', 'me']),
      saved('tada', ['ada']),
      saved('👍', ['me', 'bo']),
    ], userId: 'me');
    expect((thumbs.emoji, thumbs.count), ('👍', 3));
    expect(thumbs.people, ['ADA', 'ME', 'BO']);
    expect(thumbs.mine, ['+1', '👍']);
    expect((party.emoji, party.count), ('🎉', 1));
    expect(party.mine, isEmpty);
  });

  test('people the server does not name are still counted', () {
    final reactions = reactionsByEmoji(const [
      MessageReaction(name: '+1', count: 2),
      MessageReaction(name: '👍', count: 1),
    ], userId: null);
    expect(reactions.single.count, 3);
    expect(reactions.single.mine, isEmpty);
  });

  test('a reaction is saved as the web saves it', () async {
    final api = _Api();
    await api.addEmojiReaction('c1', 'm1', '👍');
    await api.addEmojiReaction('c1', 'm1', '❤️');
    await api.addEmojiReaction('c1', 'm1', '👍🏽');
    expect(api.sent, ['add +1', 'add heart', 'add 👍🏽']);
  });

  test('a reaction is taken back under each name it is saved under', () async {
    for (final (reactions, sent) in [
      (
        [
          saved('👍', ['me']),
        ],
        ['remove 👍'],
      ),
      (
        [
          saved('thumbsup', ['me']),
        ],
        ['remove thumbsup'],
      ),
      (
        [
          saved('+1', ['me', 'ada']),
          saved('👍', ['me']),
          saved('tada', ['me']),
        ],
        ['remove +1', 'remove 👍'],
      ),
      // Another's stays.
      (
        [
          saved('+1', ['me']),
          saved('👍', ['ada']),
        ],
        ['remove +1'],
      ),
      // Not loaded here.
      (const <MessageReaction>[], ['remove +1']),
    ]) {
      final api = _Api();
      await api.removeEmojiReaction(
        'c1',
        'm1',
        '👍',
        reactions: reactions,
        userId: 'me',
      );
      expect(api.sent, sent);
    }
  });
}

final class _Api implements ApiService {
  final sent = <String>[];

  @override
  Future<bool> addMessageReaction(
    String channelId,
    String messageId,
    String name,
  ) async {
    sent.add('add $name');
    return true;
  }

  @override
  Future<bool> removeMessageReaction(
    String channelId,
    String messageId,
    String name,
  ) async {
    sent.add('remove $name');
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
