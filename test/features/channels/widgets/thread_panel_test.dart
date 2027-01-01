import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/user_avatar.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../channel_connection.dart';

const _picture =
    'https://example.com/api/v1/channels/webhooks/hook-1/profile/image';

/// More than the first page of a thread holds.
const _replies = 60;

/// What a webhook posted, as the server's lists have it.
Map<String, dynamic> _posted(String id, {String? parentId}) => {
  'id': id,
  'channel_id': 'c1',
  'user_id': 'birch',
  'parent_id': parentId,
  'content': 'Build 12 is green',
  'created_at':
      DateTime.now()
          .subtract(Duration(hours: parentId == null ? 5 : 2, minutes: 30))
          .microsecondsSinceEpoch *
      1000,
  'meta': {
    'webhook': {'id': 'hook-1'},
  },
  'user': {'id': 'hook-1', 'name': 'Kiln', 'role': 'webhook'},
};

class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'test-server',
          name: 'Test Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => {'id': channelId, 'name': 'harbour', 'write_access': true};

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => [_posted('m1')];

  // The read of one message names the webhook's maker.
  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async => {
    ..._posted(messageId),
    'user': {'id': 'birch', 'name': 'Birch', 'role': 'user'},
    'reply_count': _replies,
  };

  // Newest first, with the message that began the thread behind the oldest
  // replies, on a page that has room for it (get_messages_by_parent_id).
  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async {
    final page = [
      for (var i = skip; i < _replies && i < skip + limit; i++)
        _posted('r$i', parentId: 'm1'),
    ];
    return [...page, if (page.length < limit) _posted('m1')];
  }
}

void main() {
  Future<ProviderContainer> pump(WidgetTester tester, Widget child) async {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(_Api()),
        currentUserProvider.overrideWith((ref) async => null),
        ...channelConnection(),
        userPermissionsProvider.overrideWith(
          (ref) async => const <String, dynamic>{},
        ),
        channelsListProvider.overrideWith(_NoChannels.new),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: child,
        ),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    return container;
  }

  List<String?> pictures(WidgetTester tester) => tester
      .widgetList<UserAvatar>(find.byType(UserAvatar))
      .map((avatar) => avatar.imageUrl)
      .toList();

  testWidgets('a webhook has its own picture in the channel', (tester) async {
    await pump(tester, const ChannelPage(channelId: 'c1'));
    expect(pictures(tester), [_picture]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a long thread opened from a notification shows the webhook '
      'that began it', (tester) async {
    await pump(tester, const ChannelPage(channelId: 'c1', openThreadId: 'm1'));
    expect(find.text('Kiln'), findsWidgets);
    expect(find.text('Birch'), findsNothing);
    expect(pictures(tester).toSet(), {_picture});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('every reply in a thread says whose it is and when it was made, '
      'as the message that began it does', (tester) async {
    await pump(tester, const ChannelPage(channelId: 'c1', openThreadId: 'm1'));
    Finder inThread(String text) => find.descendant(
      of: find.byType(ThreadPanel),
      matching: find.text(text),
    );
    final replies = inThread('2h ago').evaluate().length;
    expect(replies, greaterThan(1));
    expect(inThread('5h ago'), findsOneWidget);
    expect(inThread('Kiln'), findsNWidgets(replies + 1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('what is dictated into a channel or a thread goes to its '
      'account, not to the open chat\'s service', (tester) async {
    for (final thread in [null, 'm1']) {
      final app = await pump(
        tester,
        ChannelPage(channelId: 'c1', openThreadId: thread),
      );
      final box = ProviderScope.containerOf(
        tester.element(find.byType(ModernChatInput).last),
      );
      expect(
        box.read(composerVoiceInputServiceProvider),
        same(app.read(accountVoiceInputServiceProvider)),
      );
      expect(
        box.read(composerSpeechProvider)()?.source,
        ServerSpeechSource.openWebUi,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}

class _NoChannels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [];
}
