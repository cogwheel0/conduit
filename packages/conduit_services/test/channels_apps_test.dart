@TestOn('vm')
library;

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    show channelsListProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/channel_fakes.dart';

/// What a channel's apps send the user alone.
void main() {
  test('an app answering the user alone reaches the channel', () async {
    final socket = FakeChannelSocket();
    final container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socket),
        apiServiceProvider.overrideWithValue(null),
        settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(null),
        channelsListProvider.overrideWith(ListedChannels.new),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    final heard = <EventEnvelope>[];
    events.attach('window', heard.add);
    events.subscribe(
      'window',
      EventSubscription(scopes: <String>[ChannelsService.scopeFor('c1')]),
    );
    ChannelsService(container, events: events);
    socket.app(<String, dynamic>{
      'app_id': 'a1',
      'app_name': 'Builder',
      'channel_id': 'c1',
      'message_id': 'm9',
      'reply': <String, dynamic>{
        'type': 'download',
        'title': 'Report',
        'content': '# Done, <@U:u7|Robin>',
        'filename': 'report.md',
      },
    });
    socket.app(<String, dynamic>{
      'app_id': 'a1',
      'channel_id': 'c1',
      'message_id': 'm9',
      'reply': <String, dynamic>{
        'type': 'message',
        'content': 'Asked <@U:u7|Robin>',
      },
    });
    socket.app(<String, dynamic>{
      'app_id': 'a1',
      'channel_id': 'c1',
      'message_id': 'm9',
      'reply': <String, dynamic>{'type': 'ack'},
    });
    await Future<void>.delayed(Duration.zero);
    final replies = <ChannelAppReplyEvent>[
      for (final e in heard)
        if (e.event == ConduitEvents.channelsAppReply)
          ChannelAppReplyEvent.fromJson(e.payload),
    ];
    expect(replies, hasLength(2));
    expect(replies.first.reply.kind, ChannelAppReplyKind.download);
    expect(replies.first.appName, 'Builder');
    // The file is saved as it is, and words are shown.
    expect(replies.first.reply.content, '# Done, <@U:u7|Robin>');
    expect(replies.last.reply.content, 'Asked **@Robin**');
  });
}
