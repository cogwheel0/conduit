import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/services/api_service.dart';

/// Makes a channel as New Channel does in Conduit: a group channel, which
/// has members (its maker first), with [name], [description] and whether
/// it is [isPrivate]. Returns the channel the server stored; the caller
/// lists it.
Future<Channel> createGroupChannel(
  ApiService api, {
  required String name,
  String? description,
  bool isPrivate = false,
}) async {
  final json = await api.createChannel(
    name: name,
    type: 'group',
    description: description,
    isPrivate: isPrivate,
  );
  return Channel.fromJson(json);
}

/// A manager may post and see Edit in the list. The owner/admin flag in
/// the channel summary is narrower, and also governs deletion. Nobody posts
/// in a direct message whose other members are all archived: Open WebUI
/// refuses it from 0.14.1, managers and admins included.
({bool ownerOrAdmin, bool edit, bool post, bool delete, bool leave})
channelActions(
  Channel channel, {
  required String? userId,
  required bool admin,
}) {
  final owns = admin || (userId != null && channel.userId == userId);
  final manages = owns || channel.isManager;
  return (
    ownerOrAdmin: owns,
    edit: !channel.isDm && manages,
    post:
        (channel.writeAccess || manages) &&
        !dmWithOnlyArchivedMembers(channel, userId: userId),
    delete: !channel.isDm && owns,
    leave: channel.isDm || channel.isGroup,
  );
}

/// Whether [channel] is a direct message whose members other than [userId]
/// are all archived: Open WebUI makes it read-only from 0.14.1. The marks
/// (`users[].archived_at`) come with the channel and with the channel list,
/// so a list row reads the same as the open channel.
bool dmWithOnlyArchivedMembers(Channel channel, {required String? userId}) {
  if (!channel.isDm) return false;
  final others = [
    for (final user in channel.users ?? const <Map<String, dynamic>>[])
      if (user['id'] != userId) user,
  ];
  return others.isNotEmpty && others.every((u) => u['archived_at'] != null);
}

/// Whether [userId] may post in channel [channelId] as far as the phone can
/// tell before it posts: not in a direct message whose other members are
/// all archived, nor in a channel they may only read. The open channel
/// ([active]) answers when it is this one, else its row in the channel list
/// ([listed]) while it loads, which does not hold `write_access`; null when
/// neither has come.
bool? channelAcceptsPosts(
  String channelId, {
  Channel? active,
  List<Channel>? listed,
  required String? userId,
}) {
  final open = active?.id == channelId ? active : null;
  final channel = open ?? listed?.where((c) => c.id == channelId).firstOrNull;
  if (channel == null) return null;
  if (dmWithOnlyArchivedMembers(channel, userId: userId)) return false;
  // Members of a group or a direct message may write (routers/channels.py,
  // new_message_handler).
  return open == null || open.isDm || open.isGroup || open.writeAccess;
}

/// An omitted description stays omitted. An explicit blank clears it.
({String name, String? description})? channelEditFields(
  String name,
  String? description,
) {
  final title = name.trim();
  if (title.isEmpty) return null;
  return (name: title, description: description?.trim());
}
