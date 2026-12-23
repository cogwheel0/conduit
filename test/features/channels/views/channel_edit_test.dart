import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/channel_list_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

const _me = User(
  id: 'ash',
  username: 'ash',
  email: 'ash@example.test',
  name: 'Ash',
  role: 'user',
);

/// A private group as Open WebUI answers for it.
const _stored = <String, dynamic>{
  'id': 'c1',
  'name': 'tide-pools',
  'description': 'Low water',
  'type': 'group',
  'user_id': 'ash',
  'is_private': true,
  'data': {'season': 'spring'},
  'meta': {'colour': 'teal'},
  'is_manager': true,
  'write_access': true,
};

/// Answers for the channel, and keeps each edit's body.
final class _Server implements HttpClientAdapter {
  final edits = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final Object answer;
    if (options.path.endsWith('/c1/update')) {
      edits.add(options.data);
      answer = {..._stored, ...options.data as Map<String, dynamic>};
    } else if (options.path.endsWith('/channels/c1')) {
      answer = _stored;
    } else if (options.path.endsWith('/channels/')) {
      answer = [_stored];
    } else {
      answer = <Object>[];
    }
    return ResponseBody.fromString(
      jsonEncode(answer),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Opens a channel's edit form: from the channel's page, or from its row in
/// the channel list.
final _forms = <String, (Widget, Future<void> Function(WidgetTester))>{
  'page': (
    const ChannelPage(channelId: 'c1'),
    (tester) async {
      await tester.tap(find.byIcon(Icons.more_vert).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit Channel'));
    },
  ),
  'list': (
    const Scaffold(body: ChannelListTab()),
    (tester) async => unawaited(
      tester
          .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
          .actions
          .singleWhere((action) => action.label == 'Edit Channel')
          .onSelected(),
    ),
  ),
};

void main() {
  for (final MapEntry(key: name, value: (home, openForm)) in _forms.entries) {
    testWidgets('a rename on the channel $name keeps the rest of the channel', (
      tester,
    ) async {
      final server = _Server();
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'test-server',
          name: 'Test Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
        authToken: 'token-a',
      );
      api.dio.httpClientAdapter = server;
      addTearDown(api.dispose);
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider.overrideWith((ref) async => _me),
          currentUserProvider2.overrideWithValue(_me),
          socketServiceProvider.overrideWithValue(null),
          userPermissionsProvider.overrideWith(
            (ref) async => const <String, dynamic>{},
          ),
        ],
      );
      addTearDown(container.dispose);
      final router = GoRouter(
        routes: [GoRoute(path: '/', builder: (_, _) => home)],
      );
      addTearDown(router.dispose);
      NavigationService.attachRouter(router);
      addTearDown(NavigationService.detachRouter);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await openForm(tester);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'tide-pools').last,
        'rock-pools',
      );
      await tester.tap(find.widgetWithText(ConduitTextButton, 'Save'));
      await tester.pumpAndSettle();

      check(server.edits.single).isA<Map<String, dynamic>>().deepEquals({
        'name': 'rock-pools',
        'description': 'Low water',
        'is_private': true,
        'data': {'season': 'spring'},
        'meta': {'colour': 'teal'},
      });
    });
  }
}
