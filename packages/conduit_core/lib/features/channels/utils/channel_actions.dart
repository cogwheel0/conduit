import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:riverpod/riverpod.dart';

/// Makes a channel as New Channel does in Conduit: a group channel, which
/// has members (its maker first), with [name], [description] and whether
/// it is [isPrivate], and lists it.
///
/// It is made for the account of [session], the
/// [openWebUiAuthSessionEpochProvider] of when it was asked for, and waits
/// for that one's client while the connection is made again
/// ([sendInOpenWebUiSession]). Throws [OpenWebUiAccountChangedException] when
/// the account changed meanwhile, also when the server refused the channel:
/// the next one does not list it, and hears of no failure.
Future<Channel> createGroupChannel(
  ProviderContainer container, {
  required Object session,
  required String name,
  String? description,
  bool isPrivate = false,
}) async {
  void requireSession() {
    if (!identical(
      session,
      container.read(openWebUiAuthSessionEpochProvider),
    )) {
      throw const OpenWebUiAccountChangedException();
    }
  }

  final Map<String, dynamic> json;
  try {
    json = await sendInOpenWebUiSession(
      container,
      session,
      (api) => api.createChannel(
        name: name,
        type: 'group',
        description: description,
        isPrivate: isPrivate,
      ),
    );
  } catch (_) {
    requireSession();
    rethrow;
  }
  requireSession();
  final channel = Channel.fromJson(json);
  container.read(channelsListProvider.notifier).addChannel(channel);
  return channel;
}

/// A manager may see Edit in the list. The owner/admin flag in the channel
/// summary is narrower, and also governs deletion. Neither lets anyone post:
/// see [_takesPosts].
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
    post: _takesPosts(channel, userId: userId),
    delete: !channel.isDm && owns,
    leave: channel.isDm || channel.isGroup,
  );
}

/// Whether [userId] may post in [channel], as Open WebUI's new_message_handler
/// (routers/channels.py) decides it. A member of a group may, and of a direct
/// message unless its other members are all archived. Elsewhere only write
/// access counts, not having made the channel or managing it; the server's
/// answer already includes an admin's. Until it has answered, yes.
bool _takesPosts(Channel channel, {required String? userId}) {
  if (channel.isDm) return !dmWithOnlyArchivedMembers(channel, userId: userId);
  return channel.isGroup || channel.writeAccess != false;
}

/// What [userId] may do with [message] in [channel], as Open WebUI's update_ and
/// delete_message_by_id (routers/channels.py) decide it: its writer may edit and delete it,
/// in a standard channel only with write access, and so may an admin. Having made the
/// channel or managing it gives neither. What somebody else wrote is offered to an admin to
/// delete, not to edit. Until the server has told of [channel], its writer may.
({bool mine, bool edit, bool delete}) channelMessageActions(
  ChannelMessage message, {
  required Channel? channel,
  required String? userId,
  required bool admin,
}) {
  final mine =
      userId != null &&
      !message.isAppMessage &&
      (message.userId ?? message.user?.id) == userId;
  final may =
      admin ||
      mine &&
          (channel == null ||
              channel.isDm ||
              channel.isGroup ||
              channel.writeAccess != false);
  return (mine: mine, edit: mine && may, delete: may);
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
/// tell before it posts. The open channel ([active]) answers when it is this
/// one, else its row in the channel list ([listed]) while it loads, which
/// does not tell of write access; null when neither has come.
bool? channelAcceptsPosts(
  String channelId, {
  Channel? active,
  List<Channel>? listed,
  required String? userId,
}) {
  final channel = active?.id == channelId
      ? active
      : listed?.where((c) => c.id == channelId).firstOrNull;
  if (channel == null) return null;
  return _takesPosts(channel, userId: userId);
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

/// Saves an edit of channel [id] on its server and returns the server's
/// answer. A field that still says what [shown], the channel as the form or
/// the list had it, says was not changed, and keeps what the server has.
///
/// Open WebUI stores the whole form, so a field left out is emptied. Without
/// `is_private` a private group is no longer marked private; before 0.8.0,
/// without `access_control` everyone may read and post in a standard channel.
/// The channel is therefore read just before, and nothing is sent when it
/// can't be.
Future<Map<String, dynamic>> editChannel(
  ApiService api,
  String id, {
  required Channel? shown,
  required String name,
  required String description,
  bool? isPrivate,
}) async {
  final account = api.captureAuthSnapshot();
  final stored = await api.getChannel(id, authSnapshot: account);
  T? kept<T>(T? edited, T? before, String field) =>
      edited == null || edited == before ? stored[field] as T? : edited;
  return api.updateChannel(
    id,
    // As the forms send them ([channelEditFields]).
    name: kept(name, shown?.name.trim(), 'name'),
    description: kept(description, shown?.description.trim(), 'description'),
    isPrivate: kept(isPrivate, shown?.isPrivate, 'is_private'),
    data: stored['data'] as Map<String, dynamic>?,
    meta: stored['meta'] as Map<String, dynamic>?,
    accessControl: stored['access_control'] as Map<String, dynamic>?,
    authSnapshot: account,
  );
}
