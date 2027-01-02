part of 'channels_service.dart';

// What a channel's app sends, for the windows: its private replies, cards and buttons.

ChannelAppReplyDto _reply(AppChannelReply reply) => ChannelAppReplyDto(
  kind: switch (reply.type) {
    'update' => ChannelAppReplyKind.update,
    'download' => ChannelAppReplyKind.download,
    'error' => ChannelAppReplyKind.error,
    _ => ChannelAppReplyKind.message,
  },
  title: reply.title,
  // A download's is its file, as it is.
  content: reply.type == 'download'
      ? reply.content
      : ChannelsService._display(reply.content),
  filename: reply.filename,
  embeds: reply.embeds.map(_embed).toList(growable: false),
  actions: reply.actions.map(_action).toList(growable: false),
);

ChannelAppEmbedDto _embed(AppEmbed embed) => ChannelAppEmbedDto(
  title: embed.title,
  description: ChannelsService._display(embed.description),
  url: _web(embed.url),
  color: embed.color,
  authorName: embed.authorName,
  footerText: embed.footerText,
  thumbnailUrl: _web(embed.thumbnailUrl),
  fields: <ChannelAppFieldDto>[
    for (final field in embed.fields)
      ChannelAppFieldDto(
        name: field.name,
        value: ChannelsService._display(field.value),
        inline: field.inline,
      ),
  ],
);

ChannelAppActionDto _action(AppAction action) => ChannelAppActionDto(
  label: action.label,
  actionId: action.actionId,
  url: _web(action.url),
);

/// Only http(s) links from an app reach a window.
String? _web(String? url) {
  if (url == null) return null;
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
    return null;
  }
  return url;
}
