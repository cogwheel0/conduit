import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// A tapped thread notification while a channel page is already up: the
// router keeps that page (its key is the route's path pattern), so the new
// target arrives through didUpdateWidget, not initState.
void main() {
  late _ThreadApi api;
  late ProviderContainer container;

  setUp(() {
    api = _ThreadApi();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
  });

  Widget page(String channelId, {String? thread, String? tap}) =>
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChannelPage(
            channelId: channelId,
            openThreadId: thread,
            openThreadTap: tap,
          ),
        ),
      );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  ThreadPanel? shown(WidgetTester tester) {
    final panels = find.byType(ThreadPanel, skipOffstage: false);
    return panels.evaluate().isEmpty ? null : tester.widget(panels.last);
  }

  // As its close button: the sheet on a phone, the side panel on a tablet.
  Future<void> close(WidgetTester tester) async {
    shown(tester)!.onClose();
    await settle(tester);
    check(shown(tester)).isNull();
  }

  testWidgets('a mounted page opens a new thread target, on its channel and '
      'after a channel change, and again on a repeat tap', (tester) async {
    await tester.pumpWidget(page('channel-1'));
    await settle(tester);
    check(shown(tester)).isNull();

    await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: '1'));
    await settle(tester);
    check(shown(tester)).isNotNull()
      ..has((p) => p.channelId, 'channel').equals('channel-1')
      ..has((p) => p.parentMessage.id, 'parent').equals('root-1');
    await close(tester);

    await tester.pumpWidget(page('channel-2', thread: 'root-2', tap: '2'));
    await settle(tester);
    check(shown(tester)).isNotNull()
      ..has((p) => p.channelId, 'channel').equals('channel-2')
      ..has((p) => p.parentMessage.id, 'parent').equals('root-2');
    await close(tester);

    // The same notification tapped again: a new tap, the same thread.
    await tester.pumpWidget(page('channel-2', thread: 'root-2', tap: '3'));
    await settle(tester);
    check(shown(tester))
        .isNotNull()
        .has((p) => p.parentMessage.id, 'parent')
        .equals('root-2');

    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
  });

  testWidgets('a thread read that returns after the channel changed opens '
      'nothing', (tester) async {
    final held = api.hold('root-1');
    await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: '1'));
    await settle(tester);
    await tester.pumpWidget(page('channel-2'));
    await settle(tester);

    held.complete(_message('root-1', 'channel-1'));
    await settle(tester);
    check(shown(tester)).isNull();

    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
  });
}

Map<String, dynamic> _message(String id, String channelId) => {
  'id': id,
  'channel_id': channelId,
  'user_id': 'user-1',
  'content': 'Plans for the offsite',
  'user': {'id': 'user-1', 'name': 'Alice', 'email': 'alice@example.test'},
};

class _ThreadApi extends ApiService {
  _ThreadApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'test-server',
          name: 'Test Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final _held = <String, Completer<Map<String, dynamic>?>>{};

  /// Holds the read of message [id] until completed.
  Completer<Map<String, dynamic>?> hold(String id) =>
      _held[id] = Completer<Map<String, dynamic>?>();

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => {'id': channelId, 'name': 'Channel $channelId'};

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => const [];

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) => _held[messageId]?.future ?? Future.value(_message(messageId, channelId));

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => const [];

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async => const {};

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async => const {};
}
