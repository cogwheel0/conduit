// What both hosts show for a channel and its messages: a direct message's
// title, who a message's sender is for grouping, and the unread count a
// message from someone else adds.
import 'package:checks/checks.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_mentions.dart';
import 'package:conduit_core/features/channels/utils/channel_presentation.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  const dm = Channel(
    id: 'dm-1',
    name: '',
    type: 'dm',
    users: [
      {'id': 'me', 'name': 'Robin'},
      {'id': 'u2', 'name': 'Juniper'},
    ],
  );

  test('a direct message is titled by its participants', () {
    check(channelDisplayName(dm, fallback: 'Unknown')).equals('Robin, Juniper');
  });

  test('a direct message can leave the signed-in user out of its title', () {
    check(channelDisplayName(dm, fallback: 'Unknown', excludingUserId: 'me'))
        .equals('Juniper');
    // A conversation with oneself still names someone.
    const solo = Channel(
      id: 'dm-2',
      name: '',
      type: 'dm',
      users: [
        {'id': 'me', 'name': 'Robin'},
      ],
    );
    check(channelDisplayName(solo, fallback: 'Unknown', excludingUserId: 'me'))
        .equals('Robin');
    // A channel keeps its name.
    const channel = Channel(id: 'c1', name: 'garden-club');
    check(
      channelDisplayName(channel, fallback: 'Unknown', excludingUserId: 'me'),
    ).equals('garden-club');
  });

  test('mentions read as @names, and a model speaks under its own id', () {
    check(stripMentions('Ask <@U:u2|Juniper> and <@M:fake|Kestrel>'))
        .equals('Ask @Juniper and @Kestrel');
    const model = ChannelMessage(
      id: 'm1',
      userId: 'me',
      meta: {'model_id': 'kestrel', 'model_name': 'Kestrel 8B'},
    );
    check(channelMessageSender(model)).equals('kestrel');
    check(messageDisplayName(model)).equals('Kestrel 8B');
    const app = ChannelMessage(
      id: 'm2',
      appId: 'a1',
      user: ChannelMessageUser(id: 'a1', name: 'Builder'),
    );
    check(channelMessageSender(app)).equals('a1');
    const person = ChannelMessage(id: 'm3', userId: 'u2');
    check(channelMessageSender(person)).equals('u2');
  });

  test('a webhook speaks as itself, not as the user who made it, with the '
      'picture its server keeps for it', () {
    // routers/channels.py, post_webhook_message: `user_id` is its maker, and
    // get_channel_message names that maker as the sender.
    const maker = {
      'id': 'u2',
      'name': 'Juniper',
      'profile_image_url': 'https://elsewhere.test/a.png',
    };
    ChannelMessage from(Map<String, dynamic> user, {String? webhook}) =>
        ChannelMessage.fromJson({
          'id': 'm4',
          'user_id': 'u2',
          'content': 'Build 12 is green',
          'user': user,
          if (webhook != null)
            'meta': {
              'webhook': {'id': webhook},
            },
        });
    ApiService server(String url) => ApiService(
      serverConfig: ServerConfig(id: 's', name: 'S', url: url),
      workerManager: WorkerManager(),
    );

    const id = 'hook/../1';
    final hook = from({'id': id, 'name': 'Kiln'}, webhook: id);
    check(channelMessageSender(hook)).equals(id);
    check(messageDisplayName(hook)).equals('Kiln');
    check(channelMessageSender(from(maker, webhook: id))).equals(id);
    const path = '/api/v1/channels/webhooks/hook%2F..%2F1/profile/image';
    for (final (url, picture) in [
      ('https://example.com', 'https://example.com$path'),
      ('https://example.com/webui', 'https://example.com/webui$path'),
      ('https://example.com/webui/', 'https://example.com/webui$path'),
    ]) {
      final api = server(url);
      check(channelSenderPictureUrl(api, hook)).equals(picture);
      check(channelSenderPictureUrl(api, from(maker, webhook: id)))
          .equals(picture);
    }

    final person = from(maker);
    check(channelMessageSender(person)).equals('u2');
    check(channelSenderPictureUrl(server('https://example.com'), person))
        .equals('https://elsewhere.test/a.png');
  });

  test('a message from someone else adds one unread', () async {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        channelsListProvider.overrideWith(_Listed.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(channelsListProvider.future);
    final list = container.read(channelsListProvider.notifier);
    list.bumpUnread('c1');
    list.bumpUnread('c1');
    // A channel the list does not hold is left alone.
    list.bumpUnread('gone');
    check(container.read(channelsListProvider).value!.single.unreadCount)
        .equals(3);
    list.markRead('c1');
    check(container.read(channelsListProvider).value!.single.unreadCount)
        .equals(0);
  });

  test('an edit changes a channel\'s row and the open channel, and nothing the '
      'server\'s answer to it leaves out', () async {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        channelsListProvider.overrideWith(_Listed.new),
      ],
    );
    addTearDown(container.dispose);
    final listed = (await container.read(channelsListProvider.future)).single;
    // Its maker, who may only read it.
    final open = listed.copyWith(
      userId: 'me',
      writeAccess: false,
      isManager: true,
      userCount: 4,
    );
    container.read(activeChannelProvider.notifier).set(open);

    // routers/channels.py, update_channel_by_id: the stored row alone.
    container
        .read(channelsListProvider.notifier)
        .applyEditResponse(
          Channel.fromJson({
            'id': listed.id,
            'name': 'tide-tables',
            'description': 'Highs and lows',
            'user_id': 'me',
            'is_private': true,
            'updated_at': 9,
          }),
        );

    Channel edited(Channel channel) => channel.copyWith(
      name: 'tide-tables',
      description: 'Highs and lows',
      isPrivate: true,
      updatedAt: 9,
    );
    check(
      container.read(channelsListProvider).value!.single,
    ).equals(edited(listed));
    check(container.read(activeChannelProvider)).equals(edited(open));
  });
}

class _Listed extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [
    Channel(id: 'c1', name: 'garden-club', unreadCount: 1),
  ];
}
