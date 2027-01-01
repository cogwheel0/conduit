// When each post of a channel was made can be told from its heading.
import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../channel_connection.dart';

final _now = DateTime(2026, 11, 8, 18);

void main() {
  Future<ProviderContainer> open(WidgetTester tester, _Server server) async {
    final app = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        currentUserProvider.overrideWith(
          (ref) async => const User(
            id: 'ash',
            username: 'ash',
            email: 'ash@example.test',
            role: 'user',
          ),
        ),
        userPermissionsProvider.overrideWith((ref) async => const {}),
        ...channelConnection(),
      ],
    );
    addTearDown(app.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: app,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChannelPage(channelId: 'c1'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return app;
  }

  /// Whether post [id] has its sender over it.
  bool hasHeading(String id) => find
      .descendant(of: find.byKey(ValueKey(id)), matching: find.text('Linnet'))
      .evaluate()
      .isNotEmpty;

  testWidgets('a post after a pause says when it was made', (tester) async {
    await withClock(Clock.fixed(_now), () async {
      final app = await open(
        tester,
        _Server([
          _post('just now', _now),
          _post('soon after', _now.subtract(const Duration(hours: 15, minutes: 58))),
          _post('in the night', _now.subtract(const Duration(hours: 16))),
        ]),
      );
      check(hasHeading('in the night')).isTrue();
      check(hasHeading('soon after')).isFalse();
      check(hasHeading('just now')).isTrue();

      // One that comes changes none of them.
      app
          .read(channelMessagesProvider('c1').notifier)
          .prependMessage(
            ChannelMessage.fromJson(
              _post('one more', _now.add(const Duration(minutes: 1))),
            ),
          );
      await tester.pumpAndSettle();
      check([
        for (final id in ['in the night', 'soon after', 'just now', 'one more'])
          hasHeading(id),
      ]).deepEquals([true, false, true, false]);
    });
  });

  testWidgets('nothing on screen moves as older posts come above', (tester) async {
    await withClock(Clock.fixed(_now), () async {
      // A post a minute: the oldest of the first page is no longer the first of its
      // run once the page before it is there.
      final server = _Server([
        for (var i = 0; i < 80; i++)
          _post('post $i', _now.subtract(Duration(minutes: i))),
      ]);
      final older = server.older = Completer<void>();
      final app = await open(tester, server);
      final list = tester
          .stateList<ScrollableState>(
            find.descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            ),
          )
          .first;
      for (var i = 0; i < 10; i++) {
        list.position.jumpTo(list.position.maxScrollExtent);
        await tester.pump(const Duration(milliseconds: 100));
      }
      check(app.read(channelMessagesProvider('c1')).value!).length.equals(50);
      Map<String, double> tops() => {
        for (var i = 0; i < 80; i++)
          if (find.text('post $i').evaluate().isNotEmpty)
            'post $i': tester.getTopLeft(find.text('post $i')).dy,
      };
      final before = tops();
      check(before.keys).contains('post 49');
      check(hasHeading('post 49')).isTrue();
      older.complete();
      await tester.pumpAndSettle();
      check(app.read(channelMessagesProvider('c1')).value!).length.equals(80);
      check(hasHeading('post 49')).isFalse();
      final after = tops();
      for (final MapEntry(:key, :value) in before.entries) {
        check(because: key, after[key]).isNotNull().isCloseTo(value, 0.5);
      }
    });
  });
}

Map<String, dynamic> _post(String id, DateTime at) => {
  'id': id,
  'channel_id': 'c1',
  'user_id': 'linnet',
  'content': id,
  'created_at': at.microsecondsSinceEpoch * 1000,
  'updated_at': at.microsecondsSinceEpoch * 1000,
  'user': {'id': 'linnet', 'name': 'Linnet'},
};

/// Has [posts], newest first.
class _Server extends ApiService {
  _Server(this.posts)
    : super(
        serverConfig: const ServerConfig(
          id: 'garden',
          name: 'Garden',
          url: 'https://garden.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final List<Map<String, dynamic>> posts;

  /// Those before the first page come once this is complete.
  Completer<void>? older;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async => (
    [await getChannel('c1')],
    true,
  );

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    Object? authSnapshot,
  }) async => {
    'id': channelId,
    'name': 'garden-club',
    'user_id': 'linnet',
    'write_access': true,
  };

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async {
    if (skip > 0) await older?.future;
    return posts.skip(skip).take(limit).toList();
  }
}
