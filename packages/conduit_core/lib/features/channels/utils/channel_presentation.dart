import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';

import 'channel_mentions.dart' show channelMessageSender;

/// Name shown for [channel] in the list and its page header. Direct messages
/// carry no channel name, so they are titled by their participants.
///
/// [excludingUserId] leaves that participant out of a direct message's
/// title, as Open WebUI's own sidebar leaves out the signed-in user; a
/// conversation with only that participant still names them.
///
/// [fallback] is used when neither participants nor a name are available,
/// such as a DM response that omits `users`, so the title is never blank.
String channelDisplayName(
  Channel channel, {
  required String fallback,
  String? excludingUserId,
}) {
  final users = channel.users;
  if (channel.isDm && users != null && users.isNotEmpty) {
    List<String> namesOf(Iterable<Map<String, dynamic>> people) => people
        .map((u) => u['name'] as String? ?? '')
        .where((n) => n.isNotEmpty)
        .toList();
    final others = excludingUserId == null
        ? users
        : users.where((u) => u['id'] != excludingUserId);
    var names = namesOf(others);
    if (names.isEmpty && excludingUserId != null) names = namesOf(users);
    if (names.isNotEmpty) return names.join(', ');
  }
  final name = channel.name.trim();
  return name.isEmpty ? fallback : name;
}

/// Whether [channel] matches a lowercase search [query], by its channel name
/// or by the title the list shows (a DM's participants).
bool channelMatchesQuery(
  Channel channel,
  String query, {
  required String fallback,
}) =>
    channel.name.toLowerCase().contains(query) ||
    channelDisplayName(
      channel,
      fallback: fallback,
    ).toLowerCase().contains(query);

/// Within this, a sender's posts share one heading. Open WebUI's page has no such
/// limit, and shows a post's own time under the pointer instead.
const kChannelPostPause = Duration(minutes: 5);

/// Whether [message] has a heading of its own, its sender and time, under the post
/// [above] it. It goes by these two alone, so that no heading changes as posts come
/// behind them. [startsDay]: a day's label stands between them. [appAnswered]: an
/// app's private answer does.
bool channelPostHasHeading(
  ChannelMessage message, {
  required ChannelMessage? above,
  bool startsDay = false,
  bool appAnswered = false,
}) {
  final sender = channelMessageSender(message);
  if (above == null ||
      startsDay ||
      appAnswered ||
      sender == null ||
      sender != channelMessageSender(above) ||
      // It shows what it answers.
      message.replyToId != null) {
    return true;
  }
  final (before, now) = (above.createdDateTime, message.createdDateTime);
  return before != null &&
      now != null &&
      now.difference(before) > kChannelPostPause;
}
