import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/user_avatar_utils.dart';

/// Regex matching OpenWebUI mention tags:
/// `<@M:model_id|Label>` or `<@U:user_id|Name>`.
final mentionRegex = RegExp(r'<@[A-Z]:([^|>]+)\|([^>]+)>');

/// Strips OpenWebUI mention markup, keeping only the
/// display label prefixed with @.
String stripMentions(String content) =>
    content.replaceAllMapped(mentionRegex, (m) => '@${m.group(2)}');

/// Whether [message] was sent by a model (has model_id
/// in meta).
bool isModelMessage(ChannelMessage message) =>
    message.meta?['model_id'] != null;

/// Display name for the message: model name if it's a
/// model response, otherwise the user name.
String messageDisplayName(ChannelMessage message) {
  if (isModelMessage(message)) {
    return message.meta!['model_name'] as String? ??
        message.meta!['model_id'] as String? ??
        'Model';
  }
  return message.userName;
}

/// Who is speaking in [message], for grouping a run of messages under one
/// name: a model by its `meta.model_id`, an app (which has no user id) by
/// the id in its user object, as a webhook (whose user id is its maker's),
/// anyone else by their user id.
String? channelMessageSender(ChannelMessage message) {
  if (isModelMessage(message)) {
    return message.meta?['model_id'] as String?;
  }
  return message.webhookId ?? message.userId ?? message.user?.id;
}

/// The address of the picture of [message]'s sender, for anyone but a model.
/// The server keeps a webhook's and sends no address for it, as Open WebUI's
/// Message.svelte knows.
String? channelSenderPictureUrl(ApiService? api, ChannelMessage message) {
  final webhookId = message.webhookId;
  if (webhookId == null) {
    return resolveUserProfileImageUrl(api, message.user?.profileImageUrl);
  }
  if (api == null) return null;
  // Joined, not resolved: a server under a path keeps its path.
  final base = api.baseUrl.trim().replaceFirst(RegExp(r'/+$'), '');
  final id = Uri.encodeComponent(webhookId);
  return '$base/api/v1/channels/webhooks/$id/profile/image';
}
