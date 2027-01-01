part of 'channel_sends.dart';

/// The row of a channel's unsent messages, its threads' among them.
const _keptScope = 'channel-unsent';

/// [send] as it is stored until the server has it.
Map<String, Object?> _kept(ChannelSend send) {
  final message = send.message;
  final answered = message.replyToMessage;
  return {
    'id': send.id,
    'by': message.userId,
    'text': message.content,
    'at': message.createdAt,
    'thread': ?send.parentId,
    if (message.replyToId case final id?)
      'answers': {
        'id': id,
        'name': ?answered?.user?.name,
        'text': ?answered?.previewText,
      },
    'files': ?message.data?['files'],
    'there': ?send.there,
    if (send.wentOut) 'sentAfter': send.after,
    if (send.former case (:final replyToId, :final after))
      'answered': {'id': replyToId, 'sentAfter': ?after},
  };
}

/// One of [me]'s that an earlier run left in [channelId]: nobody knows what became of
/// it. Null where [json] isn't one. One that says nobody was written before it was known
/// who was signed in: this account's.
ChannelSend? _left(Object? json, String channelId, User me) {
  if (json case {
    'id': final String id,
    'by': final String? by,
    'text': final String text,
    'at': final int at,
  } when by == null || by == me.id) {
    final (answers, files, sentAfter) = (
      json['answers'],
      json['files'],
      json['sentAfter'],
    );
    final (thread, there) = (json['thread'], json['there']);
    final replyToId = answers is Map ? answers['id'] : null;
    return ChannelSend._(
      channelId: channelId,
      after: sentAfter is int ? sentAfter : 0,
      there: there is int ? there : null,
      failed: true,
      wentOut: sentAfter is int,
      former: switch (json['answered']) {
        {'id': final String id, 'sentAfter': final int after} => (
          replyToId: id,
          after: after,
        ),
        {'id': final String id} => (replyToId: id, after: null),
        _ => null,
      },
      isLeft: true,
      message: ChannelMessage(
        id: id,
        channelId: channelId,
        parentId: thread is String ? thread : null,
        userId: me.id,
        user: ChannelMessageUser.fromUser(me),
        content: text,
        replyToId: replyToId is String ? replyToId : null,
        replyToMessage: answers is Map && replyToId is String
            ? ChannelMessage(
                id: replyToId,
                channelId: channelId,
                content: switch (answers['text']) {
                  final String text => text,
                  _ => '',
                },
                user: switch (answers['name']) {
                  final String name => ChannelMessageUser(id: '', name: name),
                  _ => null,
                },
              )
            : null,
        data: files is List
            ? {
                'files': [
                  for (final file in files)
                    if (file is Map) Map<String, dynamic>.from(file),
                ],
              }
            : null,
        createdAt: at,
        updatedAt: at,
      ),
    );
  }
  return null;
}

void _notKept(String what, Object error) => DebugLogger.warning(
  what,
  scope: 'channels/unsent',
  data: {'errorType': error.runtimeType.toString()},
);
