import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/network/server_origin.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/user_avatar_utils.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show Mention, MentionScanner;

/// Strips OpenWebUI mention markup, keeping only the
/// display label prefixed with @.
String stripMentions(String content) =>
    replaceMentions(content, (label) => '@$label');

/// [content] with each mention that has a label replaced by what [shown]
/// makes of the label.
String replaceMentions(String content, String Function(String label) shown) {
  if (!content.contains('<@')) return content;
  final buffer = StringBuffer();
  var copied = 0;
  for (final mention in labelledMentions(content)) {
    buffer
      ..write(content.substring(copied, mention.start))
      ..write(shown(mention.label!));
    copied = mention.end;
  }
  buffer.write(content.substring(copied));
  return buffer.toString();
}

/// The mentions of [content] that have a label, in order.
Iterable<Mention> labelledMentions(String content) =>
    MentionScanner(content).where((mention) => mention.label != null);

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
  return joinServerAddress(
    api?.baseUrl,
    '/api/v1/channels/webhooks/${Uri.encodeComponent(webhookId)}'
    '/profile/image',
  );
}
