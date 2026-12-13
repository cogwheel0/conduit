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
/// the channel summary is narrower, and also governs deletion.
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
    post: channel.writeAccess || manages,
    delete: !channel.isDm && owns,
    leave: channel.isDm || channel.isGroup,
  );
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
