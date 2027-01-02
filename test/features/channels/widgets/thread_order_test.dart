import 'dart:async';

import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../channel_connection.dart';

Map<String, dynamic> _message(String id, String words, int at) => {
  'id': id,
  'channel_id': 'c1',
  'user_id': 'birch',
  'parent_id': id == 'm1' ? null : 'm1',
  'content': words,
  'created_at': 1780000000000000000 + at * 1000000000,
  'user': {'id': 'birch', 'name': 'Birch', 'role': 'user'},
};

/// A thread of [replies], `Reply 1` the oldest. Posts to it fail.
class _Api extends ApiService {
  _Api(this.replies)
    : super(
        serverConfig: const ServerConfig(
          id: 'test-server',
          name: 'Test Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final int replies;
  int pages = 0;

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
  }) async => [_message('m1', 'Who mends the nets?', 0)];

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async => _message('m1', 'Who mends the nets?', 0);

  // Newest first, with the message that began the thread last.
  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async {
    pages++;
    final all = [
      for (var i = replies; i > 0; i--) _message('r$i', 'Reply $i', i),
      _message('m1', 'Who mends the nets?', 0),
    ];
    return all.skip(skip).take(limit).toList();
  }

  @override
  Future<Map<String, dynamic>> postChannelMessage(
    String channelId, {
    required String content,
    String? tempId,
    String? replyToId,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async => throw StateError('away');
}

class _NoChannels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [];
}

void main() {
  late ProviderContainer container;
  late _Api api;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester tester, int replies) async {
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api = _Api(replies)),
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
          home: const ChannelPage(channelId: 'c1', openThreadId: 'm1'),
        ),
      ),
    );
    await settle(tester);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  Finder said(String words) => find.descendant(
    of: find.byType(ThreadPanel),
    matching: find.text(words, findRichText: true),
  );
  double top(WidgetTester tester, String words) =>
      tester.getTopLeft(said(words)).dy;
  final list = find.descendant(
    of: find.byType(ThreadPanel),
    matching: find.byType(CustomScrollView),
  );

  void arrives(int i) => container
      .read(threadMessagesProvider('c1', 'm1').notifier)
      .prependMessage(ChannelMessage.fromJson(_message('r$i', 'Reply $i', i)));

  testWidgets('a short thread stands at the top, its oldest reply first', (
    tester,
  ) async {
    await open(tester, 2);
    final panel = tester.getTopLeft(find.byType(ThreadPanel)).dy;
    expect(top(tester, 'Who mends the nets?') - panel, lessThan(140));
    expect(
      top(tester, 'Reply 1'),
      greaterThan(top(tester, 'Who mends the nets?')),
    );
    expect(top(tester, 'Reply 2'), greaterThan(top(tester, 'Reply 1')));

    final before = top(tester, 'Reply 2');
    arrives(3);
    await settle(tester);
    expect(top(tester, 'Reply 2'), before);
    expect(top(tester, 'Reply 3'), greaterThan(before));
  });

  testWidgets('a long thread opens at its newest reply and goes along with '
      'the next', (tester) async {
    await open(tester, 30);
    expect(said('Reply 30').hitTestable(), findsOneWidget);
    expect(said('Reply 1'), findsNothing);
    final end = top(tester, 'Reply 30');
    expect(top(tester, 'Reply 29'), lessThan(end));
    arrives(31);
    await settle(tester);
    expect(top(tester, 'Reply 31'), closeTo(end, 1));
  });

  testWidgets('what is read further up stays as a reply comes', (tester) async {
    await open(tester, 30);
    await tester.drag(list, const Offset(0, 500));
    await settle(tester);
    expect(said('Reply 30').hitTestable(), findsNothing);
    final read = [
      for (var i = 1; i <= 30; i++)
        if (said('Reply $i').hitTestable().evaluate().isNotEmpty) 'Reply $i',
    ][1];
    final before = top(tester, read);
    arrives(31);
    await settle(tester);
    expect(top(tester, read), closeTo(before, 1));
  });

  testWidgets('older replies come in above without a jump, up to the message '
      'that began the thread', (tester) async {
    await open(tester, 60);
    expect(api.pages, 1);
    final position = tester.widget<CustomScrollView>(list).controller!.position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    final before = top(tester, 'Reply 14');
    await settle(tester);
    expect(api.pages, 2);
    expect(top(tester, 'Reply 14'), closeTo(before, 1));
    position.jumpTo(position.maxScrollExtent);
    await settle(tester);
    position.jumpTo(position.maxScrollExtent);
    await settle(tester);
    expect(
      top(tester, 'Reply 1'),
      greaterThan(top(tester, 'Who mends the nets?')),
    );
    expect(top(tester, 'Reply 2'), greaterThan(top(tester, 'Reply 1')));
  });

  testWidgets('a reply that was not sent stands at the end', (tester) async {
    await open(tester, 30);
    unawaited(
      container
          .read(channelSendsProvider.notifier)
          .send('c1', content: 'I do', parentId: 'm1')
          .sent
          .then((_) {}, onError: (_) {}),
    );
    await settle(tester);
    expect(container.read(channelSendsProvider).single.failed, isTrue);
    expect(said('I do').hitTestable(), findsOneWidget);
    expect(top(tester, 'I do'), greaterThan(top(tester, 'Reply 30')));
  });
}
