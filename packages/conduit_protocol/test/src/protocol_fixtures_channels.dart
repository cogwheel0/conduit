import 'package:conduit_protocol/conduit_protocol.dart';

/// Samples of the `channels.*` DTOs.
final Map<String, Object> channelFixtures = <String, Object>{
  'channelSummary': const ChannelSummary(
    id: 'c1',
    name: 'general',
    description: 'Everything',
    unread: 3,
    lastMessageAtMs: 1790000000000,
    manager: true,
    userCount: 12,
  ),
  'channelList': const ChannelList(
    channels: <ChannelSummary>[
      ChannelSummary(id: 'c2', name: 'ops', private: true, canPost: false),
    ],
    enabled: true,
  ),
  'channelUser': const ChannelUser(id: 'u1', name: 'Ada'),
  'channelReaction': const ChannelReaction(name: '👍', count: 2, mine: true),
  'channelMessageDto': const ChannelMessageDto(
    id: 'm1',
    channelId: 'c1',
    user: ChannelUser(id: 'u1', name: 'Ada'),
    content: 'Deploy is done',
    pinned: true,
    replyCount: 2,
    createdAtMs: 1790000000000,
    editedAtMs: 1790000001000,
    reactions: <ChannelReaction>[ChannelReaction(name: '🎉', count: 1)],
    mine: true,
  ),
  'channelMessagesQuery': const ChannelMessagesQuery(
    channelId: 'c1',
    parentId: 'm1',
    older: true,
  ),
  'channelMessages': const ChannelMessages(
    channelId: 'c1',
    messages: <ChannelMessageDto>[
      ChannelMessageDto(
        id: 'm2',
        channelId: 'c1',
        parentId: 'm1',
        createdAtMs: 1,
      ),
    ],
    hasOlder: true,
    parent: ChannelMessageDto(id: 'm1', channelId: 'c1', createdAtMs: 0),
    unsent: <ChannelUnsentDto>[
      ChannelUnsentDto(
        message: ChannelMessageDto(
          id: 'sending-1',
          channelId: 'c1',
          parentId: 'm1',
          content: 'Later then',
          createdAtMs: 3,
          mine: true,
        ),
        afterMs: 1,
      ),
    ],
  ),
  'channelUnsent': const ChannelUnsentDto(
    message: ChannelMessageDto(
      id: 'sending-1',
      channelId: 'c1',
      content: 'Later then',
      createdAtMs: 3,
      mine: true,
    ),
  ),
  'channelPost': const ChannelPost(
    channelId: 'c1',
    content: 'Hi',
    parentId: 'm1',
  ),
  'channelMessageRef': const ChannelMessageRef(
    channelId: 'c1',
    messageId: 'm1',
  ),
  'channelMessageEdit': const ChannelMessageEdit(
    channelId: 'c1',
    messageId: 'm1',
    content: 'Deploy is done.',
  ),
  'channelReact': const ChannelReact(
    channelId: 'c1',
    messageId: 'm1',
    emoji: '👍',
    add: false,
  ),
  'channelPin': const ChannelPin(
    channelId: 'c1',
    messageId: 'm1',
    pinned: true,
  ),
  'channelEdit': const ChannelEdit(
    name: 'general',
    description: 'All',
    private: true,
  ),
  'channelRef': const ChannelRef(id: 'c1'),
  'channelTyping': const ChannelTyping(channelId: 'c1', typing: false),
  'channelTypingUsers': const ChannelTypingUsers(
    channelId: 'c1',
    names: <String>['Ada', 'Grace'],
  ),
  'channelMessagesChanged': const ChannelMessagesChanged(channelId: 'c1'),
  'channelMembers': const ChannelMembers(
    users: <ChannelUser>[ChannelUser(id: 'u1', name: 'Ada')],
  ),
  'channelSummaryDm': const ChannelSummary(
    id: 'c3',
    name: '',
    kind: ChannelKind.dm,
    title: 'Ada, Grace',
    muted: true,
    canLeave: true,
  ),
  'channelListCreate': const ChannelList(
    channels: <ChannelSummary>[
      ChannelSummary(
        id: 'c4',
        name: 'garden',
        kind: ChannelKind.group,
        title: 'garden',
        canDelete: true,
        canLeave: true,
      ),
    ],
    enabled: true,
    canCreate: true,
  ),
  'channelReactionNames': const ChannelReaction(
    name: '🎉',
    count: 2,
    names: <String>['Ada', 'Grace'],
  ),
  'channelFileDto': const ChannelFileDto(
    id: 'f1',
    name: 'plan.pdf',
    size: 2048,
    contentType: 'application/pdf',
  ),
  'channelReplyPreview': const ChannelReplyPreview(
    name: 'Ada',
    text: 'Deploy is done',
  ),
  'channelAppFieldDto': const ChannelAppFieldDto(
    name: 'Status',
    value: 'Green',
    inline: true,
  ),
  'channelAppEmbedDto': const ChannelAppEmbedDto(
    title: 'Build 42',
    description: 'All checks passed',
    url: 'https://example.com/builds/42',
    color: 3066993,
    authorName: 'Builder',
    footerText: 'Today',
    fields: <ChannelAppFieldDto>[
      ChannelAppFieldDto(name: 'Status', value: 'Green', inline: true),
    ],
  ),
  'channelAppActionDto': const ChannelAppActionDto(
    label: 'Approve',
    actionId: 'approve',
  ),
  'channelAppContentDto': const ChannelAppContentDto(
    appId: 'a1',
    embeds: <ChannelAppEmbedDto>[ChannelAppEmbedDto(title: 'Build 42')],
    actions: <ChannelAppActionDto>[
      ChannelAppActionDto(label: 'Open', url: 'https://example.com'),
    ],
  ),
  'channelMessageDtoApp': const ChannelMessageDto(
    id: 'm3',
    channelId: 'c1',
    user: ChannelUser(id: 'app:a1', name: 'Builder'),
    content: 'Build ready',
    createdAtMs: 1790000000000,
    senderKey: 'app:a1',
    senderKind: ChannelSenderKind.app,
    display: 'Build ready',
    files: <ChannelFileDto>[
      ChannelFileDto(id: 'f2', name: 'a.png', image: true),
    ],
    app: ChannelAppContentDto(appId: 'a1'),
    replyToId: 'm1',
    replyTo: ChannelReplyPreview(name: 'Ada', text: 'Ship it'),
    latestReplyAtMs: 1790000002000,
  ),
  'channelPostFiles': const ChannelPost(
    channelId: 'c1',
    mentions: <ComposerMentionDto>[
      ComposerMentionDto(
        start: 0,
        end: 4,
        id: 'u1',
        label: 'Ada',
        idType: 'U',
        kind: MentionKind.entity,
      ),
    ],
    files: <ChannelFileDto>[ChannelFileDto(id: 'f1', name: 'plan.pdf')],
    replyToId: 'm1',
  ),
  'channelMessagesChangedDelta': const ChannelMessagesChanged(
    channelId: 'c1',
    parentId: 'm1',
    upserts: <ChannelMessageDto>[
      ChannelMessageDto(id: 'm4', channelId: 'c1', createdAtMs: 2),
    ],
    removed: <String>['m2'],
    hasOlder: false,
  ),
  'channelAppReplyDto': const ChannelAppReplyDto(
    kind: ChannelAppReplyKind.download,
    title: 'Report',
    content: 'Done',
    filename: 'report.md',
  ),
  'channelAppReplyEvent': const ChannelAppReplyEvent(
    channelId: 'c1',
    messageId: 'm3',
    appId: 'a1',
    appName: 'Builder',
    reply: ChannelAppReplyDto(title: 'Thanks'),
  ),
  'channelAppAction': const ChannelAppAction(
    channelId: 'c1',
    messageId: 'm3',
    actionId: 'approve',
    parentId: 'm1',
  ),
  'channelAppActionResult': const ChannelAppActionResult(
    reply: ChannelAppReplyEvent(
      channelId: 'c1',
      messageId: 'm3',
      appId: 'a1',
      reply: ChannelAppReplyDto(kind: ChannelAppReplyKind.error),
    ),
  ),
  'channelDetails': const ChannelDetails(
    channel: ChannelSummary(id: 'c4', name: 'garden', kind: ChannelKind.group),
    canManageMembers: true,
    moderator: true,
  ),
  'channelFocus': const ChannelFocus(id: 'c1'),
  'channelAnswering': const ChannelAnswering(channelId: 'c1', messageId: 'm1'),
  'channelAnswerChanged': const ChannelAnswerChanged(
    channelId: 'c1',
    messageId: 'm1',
    gone: true,
  ),
  'channelLinkRef': const ChannelLinkRef(
    url: 'https://garden.example.test/channels/c1?thread=m1',
  ),
  'channelLinkTarget': const ChannelLinkTarget(channelId: 'c1', threadId: 'm1'),
  'channelMute': const ChannelMute(id: 'c1', muted: true),
  'channelMentionQuery': const ChannelMentionQuery(
    channelId: 'c1',
    query: 'ad',
  ),
  'channelMemberDto': const ChannelMemberDto(
    id: 'u1',
    name: 'Ada',
    email: 'ada@example.com',
    role: 'admin',
    active: true,
    me: true,
  ),
  'channelMemberQuery': const ChannelMemberQuery(
    channelId: 'c1',
    query: 'gr',
    more: true,
  ),
  'channelMemberPage': const ChannelMemberPage(
    channelId: 'c1',
    members: <ChannelMemberDto>[ChannelMemberDto(id: 'u2', name: 'Grace')],
    total: 31,
    hasMore: true,
    canManage: true,
    allowUsers: true,
  ),
  'channelMembersAdd': const ChannelMembersAdd(
    channelId: 'c1',
    userIds: <String>['u2'],
    groupIds: <String>['g1'],
  ),
  'channelMemberRemove': const ChannelMemberRemove(
    channelId: 'c1',
    userId: 'u2',
  ),
  'channelMemberChange': const ChannelMemberChange(
    result: ChannelMemberChangeResult.denied,
    page: ChannelMemberPage(
      channelId: 'c1',
      phase: ChannelMemberListPhase.failed,
    ),
  ),
  'channelPosted': const ChannelPosted(
    channelId: 'c1',
    messageId: 'm5',
    author: 'Grace',
    channelTitle: 'garden',
    kind: ChannelKind.group,
    mention: true,
  ),
};
