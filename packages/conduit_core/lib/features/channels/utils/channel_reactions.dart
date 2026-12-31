import '../../../models/answer_unreadable.dart';
import '../../../models/channel_message.dart';
import '../../../models/user.dart';
import '../../../services/api_service.dart';
import '../../../utils/emoji_shortcodes.dart';

/// The reactions to a message with one emoji, whatever names they are saved
/// under: Open WebUI's web saves the emoji's name (`+1`), and earlier versions
/// of Conduit the emoji itself (`👍`).
typedef EmojiReactions = ({
  String emoji,
  int count,

  /// Who reacted, as the server names them.
  List<String> people,

  /// The names the user's own reaction is saved under, empty without one.
  List<String> mine,
});

final _drawnAsEmoji = RegExp(r'^\p{Emoji_Presentation}$', unicode: true);

/// The emoji of a reaction saved as [name], in the form the pickers write it;
/// [name] itself when Open WebUI knows no such emoji.
String reactionEmoji(String name) {
  final known = shortcodeForEmoji(name) ?? name;
  final emoji = emojiForShortcode(known) ?? name;
  final bare = emoji.replaceAll('\uFE0F', '');
  return _drawnAsEmoji.hasMatch(bare) ? bare : emoji;
}

/// [reactions] with one entry for each emoji, in the order they came. Someone
/// who reacted under two names counts once.
List<EmojiReactions> reactionsByEmoji(
  List<MessageReaction> reactions, {
  required String? userId,
}) {
  final byEmoji = <String, List<MessageReaction>>{};
  for (final reaction in reactions) {
    (byEmoji[reactionEmoji(reaction.name)] ??= []).add(reaction);
  }
  return [
    for (final MapEntry(key: emoji, value: saved) in byEmoji.entries)
      _together(emoji, saved, userId),
  ];
}

EmojiReactions _together(
  String emoji,
  List<MessageReaction> saved,
  String? userId,
) {
  final people = <String, String?>{};
  var unnamed = 0;
  final mine = <String>[];
  for (final reaction in saved) {
    var known = 0;
    for (final user in reaction.users) {
      final id = user['id'] ?? user['user_id'];
      if (id == null) continue;
      known++;
      final name = user['name'];
      people['$id'] ??= name is String && name.isNotEmpty ? name : null;
      if ('$id' == userId) mine.add(reaction.name);
    }
    if (reaction.count > known) unnamed += reaction.count - known;
  }
  return (
    emoji: emoji,
    count: people.length + unnamed,
    people: people.values.nonNulls.toList(),
    mine: mine,
  );
}

/// [reactions] with [me]'s [emoji] among them, or without it under any name it
/// is saved under.
List<MessageReaction> withReactionOf(
  User me,
  List<MessageReaction> reactions,
  String emoji, {
  required bool on,
}) {
  final shown = reactionEmoji(emoji);
  bool same(MessageReaction reaction) => reactionEmoji(reaction.name) == shown;
  bool mine(Map<String, dynamic> user) =>
      (user['id'] ?? user['user_id']) == me.id;
  final has = reactions.any((r) => same(r) && r.users.any(mine));
  if (has == on) return reactions;
  if (!on) {
    return [
      for (final reaction in reactions)
        if (!same(reaction) || !reaction.users.any(mine))
          reaction
        else if (reaction.count > 1)
          reaction.copyWith(
            users: [
              for (final user in reaction.users)
                if (!mine(user)) user,
            ],
            count: reaction.count - 1,
          ),
    ];
  }
  final user = <String, dynamic>{'id': me.id, 'name': me.name ?? me.username};
  final there = reactions.indexWhere(same);
  return [
    for (final (index, reaction) in reactions.indexed)
      if (index == there)
        reaction.copyWith(
          users: [...reaction.users, user],
          count: reaction.count + 1,
        )
      else
        reaction,
    if (there < 0)
      MessageReaction(
        name: shortcodeForEmoji(shown) ?? shown,
        users: [user],
        count: 1,
      ),
  ];
}

extension ChannelReactionRequests on ApiService {
  /// Adds the user's reaction [emoji] to a message, under the name Open
  /// WebUI's own picker saves, so that its web shows it.
  Future<void> addEmojiReaction(
    String channelId,
    String messageId,
    String emoji,
  ) async => _taken(
    await addMessageReaction(
      channelId,
      messageId,
      shortcodeForEmoji(emoji) ?? emoji,
    ),
  );

  /// The answer is declared as whether it was done.
  static void _taken(bool done) {
    if (!done) throw const AnswerUnreadable('channel reaction: not done');
  }

  /// Takes the user's reaction [emoji] back, under every name [reactions]
  /// has it. One that is refused leaves the others to be tried, and is thrown
  /// after them.
  Future<void> removeEmojiReaction(
    String channelId,
    String messageId,
    String emoji, {
    required List<MessageReaction> reactions,
    required String? userId,
  }) async {
    final shown = reactionEmoji(emoji);
    final mine = [
      for (final reaction in reactionsByEmoji(reactions, userId: userId))
        if (reaction.emoji == shown) ...reaction.mine,
    ];
    if (mine.isEmpty) mine.add(shortcodeForEmoji(emoji) ?? emoji);
    (Object, StackTrace)? refused;
    for (final name in mine) {
      try {
        _taken(await removeMessageReaction(channelId, messageId, name));
      } catch (error, stackTrace) {
        refused ??= (error, stackTrace);
      }
    }
    if (refused case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}
