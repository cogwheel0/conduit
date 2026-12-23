import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/user_avatar.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _picture =
    'https://example.com/api/v1/channels/webhooks/hook-1/profile/image';

/// What a webhook posted, as the server's lists have it.
Map<String, dynamic> _posted(String id, {String? parentId}) => {
  'id': id,
  'channel_id': 'c1',
  'user_id': 'birch',
  'parent_id': parentId,
  'content': 'Build 12 is green',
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

  // Open WebUI answers a thread with its parent among the replies.
  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => [_posted('r1', parentId: 'm1'), _posted('m1')];
}

void main() {
  Future<ProviderContainer> pump(WidgetTester tester, Widget child) async {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(_Api()),
        currentUserProvider.overrideWith((ref) async => null),
        socketServiceProvider.overrideWithValue(null),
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

  testWidgets('a thread shows the webhook that began it, also when it was '
      'opened from a message that names its maker, and takes no reply where '
      'the channel takes no post', (tester) async {
    final container = await pump(
      tester,
      ThreadPanel(
        channelId: 'c1',
        // As a tapped notification's read of the message answers.
        parentMessage: ChannelMessage.fromJson({
          ..._posted('m1'),
          'user': {'id': 'birch', 'name': 'Birch', 'role': 'user'},
        }),
        onClose: () {},
        onReactionTap: (_, _) {},
      ),
    );
    expect(find.text('Birch'), findsNothing);
    expect(find.text('Kiln'), findsNWidgets(2));
    expect(pictures(tester), [_picture, _picture]);

    final notice = find.byKey(
      const ValueKey<String>('channel-read-only-notice'),
    );
    for (final mayPost in [true, false]) {
      container
          .read(activeChannelProvider.notifier)
          .set(Channel(id: 'c1', name: 'harbour', writeAccess: mayPost));
      await tester.pump();
      expect(
        find.byType(ModernChatInput),
        mayPost ? findsOneWidget : findsNothing,
      );
      expect(notice, mayPost ? findsNothing : findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _NoChannels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [];
}
