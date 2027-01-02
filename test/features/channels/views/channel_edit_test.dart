import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/channel_composer.dart';
import 'package:conduit/features/channels/widgets/channel_list_tab.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show composerAutofocusEnabledProvider;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../channel_connection.dart';
import '../../../support/attached_router.dart';

const _me = User(
  id: 'ash',
  username: 'ash',
  email: 'ash@example.test',
  name: 'Ash',
  role: 'user',
);

const _failure = 'Something went wrong. Please try again.';
const _editFailed = '“Edit Channel” didn\'t work. Try again.';
const _mentionsFailed = '“Mentions Only” didn\'t work. Try again.';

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

/// Answers for the channel, and keeps each edit's body. An edit's answer is
/// the stored row alone, under the name the server gave it.
final class _Notices extends NullUiRequestPort {
  _Notices(this.said);

  final List<String> said;

  @override
  void notify(
    UiNoticeLevel level,
    String message, {
    bool Function()? whileMeant,
    bool foreignWords = false,
  }) {
    if (whileMeant?.call() ?? true) said.add(message);
  }
}

final class _Server implements HttpClientAdapter {
  final edits = <Object?>[];

  /// How often a message was to be deleted.
  int deletes = 0;

  /// The end of the path of the requests that fail, and what happens while
  /// one is out, two seconds before it does.
  String? failing;
  void Function()? onFailure;

  /// Holds the answer to a message's edit until completed, when set.
  Completer<void>? editGate;
  late void Function() endSession;

  /// What was said over whatever showed.
  final notices = <String>[];

  /// Whether the list of channels has it.
  bool listed = true;

  /// A post of the user's own in the channel, when it has one.
  Map<String, dynamic>? post;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path.endsWith('/m1/delete')) deletes++;
    if (failing case final path? when options.path.endsWith(path)) {
      onFailure?.call();
      await Future<void>.delayed(const Duration(seconds: 2));
      return ResponseBody.fromString('{"detail": "no"}', 500);
    }
    final Object answer;
    if (options.path.endsWith('/c1/update')) {
      edits.add(options.data);
      answer = {
        ..._stored,
        ...options.data as Map<String, dynamic>,
        'name': 'rock-pools-2',
      }..removeWhere((key, _) => key == 'is_manager' || key == 'write_access');
    } else if (options.path.endsWith('/m1/update')) {
      await editGate?.future;
      answer = {...?post, ...options.data as Map<String, dynamic>};
    } else if (options.path.endsWith('/c1/messages')) {
      answer = [
        if (post case final post?) ...[
          post,
          {...post, 'id': 'm2', 'content': 'High tide at noon'},
        ],
      ];
    } else if (options.path.endsWith('/channels/c1')) {
      answer = _stored;
    } else if (options.path.endsWith('/channels/')) {
      answer = [if (listed) _stored];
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

/// Picks Mentions Only for the channel, in the same two places.
final _muteOn = <String, Future<void> Function(WidgetTester)>{
  'page': (tester) async {
    await tester.tap(find.byIcon(Icons.more_vert).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mentions Only'));
  },
  'list': (tester) async => unawaited(
    tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .singleWhere((action) => action.label == 'Mentions Only')
        .onSelected(),
  ),
};

Future<(_Server, ProviderContainer)> _open(
  WidgetTester tester,
  Widget home, {
  Map<String, dynamic>? post,
  bool listed = true,
  User me = _me,
}) async {
  final server = _Server()
    ..post = post
    ..listed = listed;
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
  final session = NotifierProvider<_Session, Object>(_Session.new);
  final container = ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(api),
      uiRequestPortProvider.overrideWithValue(_Notices(server.notices)),
      openWebUiAuthSessionEpochProvider.overrideWith(
        (ref) => ref.watch(session),
      ),
      currentUserProvider.overrideWith((ref) async => me),
      currentUserProvider2.overrideWithValue(me),
      ...channelConnection(),
      userPermissionsProvider.overrideWith(
        (ref) async => const <String, dynamic>{},
      ),
    ],
  );
  addTearDown(container.dispose);
  server.endSession = () => container.read(session.notifier).replace();
  // Notes beside it, as the app keeps a channel's page out of sight there.
  final router = GoRouter(
    navigatorKey: NavigationService.navigatorKey,
    initialLocation: '/channel/c1',
    routes: [
      StatefulShellRoute.indexedStack(
        builder: (_, _, shell) => shell,
        branches: [
          StatefulShellBranch(
            initialLocation: '/channel/c1',
            routes: [
              GoRoute(
                path: Routes.channel,
                name: RouteNames.channel,
                builder: (_, _) => home,
              ),
              GoRoute(
                path: Routes.chat,
                builder: (_, _) => const Scaffold(body: Text('A chat')),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: Routes.notes,
                builder: (_, _) => const Scaffold(body: Text('All notes')),
              ),
            ],
          ),
        ],
      ),
    ],
  );
  addTearDown(router.dispose);
  attachRouterForTest(router);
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
  return (server, container);
}

/// The sign-in session, replaced as another account signs in.
class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void replace() => state = Object();
}

Future<void> _rename(
  WidgetTester tester,
  Future<void> Function(WidgetTester) openForm, {
  void Function()? whileAsked,
}) async {
  await openForm(tester);
  await tester.pumpAndSettle();
  await tester.enterText(
    find.widgetWithText(TextField, 'tide-pools').last,
    'rock-pools',
  );
  await tester.tap(find.widgetWithText(ConduitTextButton, 'Save'));
  if (whileAsked != null) {
    await tester.pumpAndSettle();
    whileAsked();
  }
  await _answered(tester);
}

/// Lets the request just made be answered, a failing one included.
Future<void> _answered(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.pump(const Duration(seconds: 2));
  await tester.pumpAndSettle();
}

const _post = <String, dynamic>{
  'id': 'm1',
  'channel_id': 'c1',
  'user_id': 'ash',
  'user': {'id': 'ash', 'name': 'Ash'},
  'content': 'Low tide at six',
  'created_at': 1780000000000000000,
  'updated_at': 1780000000000000000,
  'reactions': [
    {
      'name': '+1',
      'users': [
        {'id': 'wren', 'name': 'Wren'},
      ],
      'count': 1,
    },
  ],
};

Future<void> _onPost(WidgetTester tester, String action) async => unawaited(
  tester
      .widgetList<ConduitContextMenu>(find.byType(ConduitContextMenu))
      .expand((menu) => menu.actions)
      .firstWhere((entry) => entry.label == action)
      .onSelected(),
);

/// [action] of the message that says [words].
Future<void> _onMessage(
  WidgetTester tester,
  String words,
  String action,
) async {
  final chosen = tester
      .widget<ConduitContextMenu>(
        find
            .ancestor(
              of: find.textContaining(words, findRichText: true),
              matching: find.byType(ConduitContextMenu),
            )
            .first,
      )
      .actions
      .singleWhere((entry) => entry.label == action);
  unawaited(chosen.onSelected());
  chosen.takeKeyboard?.call();
}

Future<void> _confirm(WidgetTester tester, String item) async {
  await tester.tap(find.byIcon(Icons.more_vert).last);
  await tester.pumpAndSettle();
  await tester.tap(find.text(item).last);
  await tester.pumpAndSettle();
  await tester.tap(find.text('Confirm').last);
}

/// Delete in a message's menu, and yes to the question.
Future<void> _deletePost(WidgetTester tester) async {
  await _onPost(tester, 'Delete');
  await tester.pumpAndSettle();
  await tester.tap(find.text('Delete').last);
}

void main() {
  // `channelMessageActions` has the other cases.
  for (final (who, writer, role, offered) in [
    ('the writer', 'ash', 'user', ['Edit', 'Delete']),
    ('somebody else', 'wren', 'user', <String>[]),
    ('an admin', 'wren', 'admin', ['Delete']),
  ]) {
    testWidgets("a message's menu offers $who ${offered.join(' and ')}", (
      tester,
    ) async {
      await _open(
        tester,
        const ChannelPage(channelId: 'c1'),
        post: {..._post, 'user_id': writer},
        me: _me.copyWith(role: role),
      );
      final menu = tester
          .widgetList<ConduitContextMenu>(find.byType(ConduitContextMenu))
          .first;
      check([
        for (final action in menu.actions)
          if (['Edit', 'Delete'].contains(action.label)) action.label,
      ]).deepEquals(offered);
    });
  }

  for (final replies in [0, 2]) {
    testWidgets('a message ${replies > 0 ? 'with a thread ' : ''}is deleted only '
        'once that is confirmed', (tester) async {
      const page = ChannelPage(channelId: 'c1');
      final (server, _) = await _open(
        tester,
        page,
        post: {..._post, 'reply_count': replies},
      );
      await _onPost(tester, 'Delete');
      await tester.pumpAndSettle();
      expect(find.text('Delete this message?'), findsOneWidget);
      expect(
        find.textContaining('its thread goes, too'),
        replies > 0 ? findsOneWidget : findsNothing,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      check(server.deletes).equals(0);
      expect(find.textContaining('Low tide'), findsOneWidget);

      await _deletePost(tester);
      await tester.pump();
      expect(find.textContaining('Low tide'), findsNothing);
      await tester.pumpAndSettle();
      check(server.deletes).equals(1);
    });
  }

  testWidgets('a question answered after the session ended deletes nothing', (
    tester,
  ) async {
    const page = ChannelPage(channelId: 'c1');
    final (server, _) = await _open(tester, page, post: _post);
    await _onPost(tester, 'Delete');
    await tester.pumpAndSettle();
    server.endSession();
    await tester.pump();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    check(server.deletes).equals(0);
  });

  testWidgets('a refused edit of a message says so and keeps the words in its '
      'field', (tester) async {
    const page = ChannelPage(channelId: 'c1');
    final (server, _) = await _open(tester, page, post: _post);
    server.failing = '/m1/update';
    await _onPost(tester, 'Edit');
    await tester.pumpAndSettle();
    final field = find.widgetWithText(TextField, 'Low tide at six');
    await tester.enterText(field, 'Low tide at seven');
    final edited = find.widgetWithText(TextField, 'Low tide at seven');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    // Shown while the server is asked.
    expect(edited, findsNothing);
    expect(find.textContaining('Low tide at seven'), findsOneWidget);
    await _answered(tester);
    expect(find.text(_failure), findsOneWidget);
    expect(edited, findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 10));

    server.failing = null;
    await tester.tap(edited);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await _answered(tester);
    expect(edited, findsNothing);
    expect(find.textContaining('Low tide at seven'), findsOneWidget);
  });

  for (final another in [false, true]) {
    testWidgets('an edit saved while '
        "${another ? 'another message' : 'it'} is edited again "
        'leaves the editor and its words', (tester) async {
      const page = ChannelPage(channelId: 'c1');
      final (server, _) = await _open(tester, page, post: _post);
      final gate = server.editGate = Completer<void>();
      await _onMessage(tester, 'Low tide at six', 'Edit');
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Low tide at six'),
        'Low tide at seven',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();

      // The field went with the save: it is opened again.
      expect(find.widgetWithText(TextField, 'Low tide at seven'), findsNothing);
      await _onMessage(
        tester,
        another ? 'High tide at noon' : 'Low tide at seven',
        'Edit',
      );
      await tester.pumpAndSettle();
      final words = another ? 'High tide at one' : 'Low tide at seven sharp';
      await tester.enterText(
        find.widgetWithText(
          TextField,
          another ? 'High tide at noon' : 'Low tide at seven',
        ),
        words,
      );
      gate.complete();
      await tester.pumpAndSettle();

      expect(find.widgetWithText(TextField, words), findsOneWidget);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets("Edit in a message's menu takes the keyboard, at the end of the "
        'words', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      const page = ChannelPage(channelId: 'c1');
      await _open(tester, page, post: _post);
      for (final inBox in [false, true]) {
        if (inBox) {
          await tester.showKeyboard(find.byType(EditableText).last);
          await tester.pump();
        }
        final press = await tester.startGesture(
          tester.getCenter(
            find.textContaining('Low tide at six', findRichText: true).first,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        await press.up();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        final field = tester.widget<TextField>(
          find.widgetWithText(TextField, 'Low tide at six'),
        );
        expect(field.focusNode!.hasPrimaryFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        expect(
          field.controller!.selection,
          const TextSelection.collapsed(offset: 'Low tide at six'.length),
        );
        await tester.tap(find.byIcon(Icons.close).first);
        await tester.pumpAndSettle();
      }
    }, variant: TargetPlatformVariant.only(platform));
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets("Reply in a message's menu takes the keyboard, behind the words that "
        'are in the box; taking the reply away does not', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      const page = ChannelPage(channelId: 'c1');
      final (_, container) = await _open(tester, page, post: _post);
      // As a tap on the page does: else the box takes back what it loses so soon
      // after it was typed in.
      Future<void> putAway() async {
        container.read(composerAutofocusEnabledProvider.notifier).set(false);
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isFalse);
      }

      final box = find.byType(EditableText).last;
      EditableText field() => tester.widget<EditableText>(box);
      await tester.enterText(box, 'I saw it');
      for (final inBox in [false, true]) {
        field().controller.selection = const TextSelection.collapsed(offset: 1);
        if (!inBox) await putAway();
        final press = await tester.startGesture(
          tester.getCenter(
            find.textContaining('Low tide at six', findRichText: true).first,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        await press.up();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Reply'));
        await tester.pumpAndSettle();
        expect(find.text('Replying to Ash'), findsOneWidget);
        expect(field().focusNode.hasPrimaryFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        expect(field().controller.text, 'I saw it');
        expect(
          field().controller.selection,
          const TextSelection.collapsed(offset: 'I saw it'.length),
        );
      }

      await putAway();
      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pumpAndSettle();
      expect(find.text('Replying to Ash'), findsNothing);
      expect(tester.testTextInput.isVisible, isFalse);
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('an edit keeps its words when another is begun, and when the page '
      'is left', (tester) async {
    Finder field(String words) => find.widgetWithText(TextField, words);
    const page = ChannelPage(channelId: 'c1');
    final (server, _) = await _open(tester, page, post: _post);
    Future<void> go(String place) async {
      NavigationService.router.go(place);
      await tester.pumpAndSettle();
    }

    await _onMessage(tester, 'High tide at noon', 'Edit');
    await tester.pumpAndSettle();
    await _onMessage(tester, 'Low tide at six', 'Edit');
    await tester.pumpAndSettle();
    // Nothing was typed in the first.
    expect(field('High tide at noon'), findsNothing);
    await tester.enterText(field('Low tide at six'), 'Low tide, a story');
    await tester.pump();
    await _onMessage(tester, 'High tide at noon', 'Edit');
    await tester.pumpAndSettle();
    expect(field('Low tide, a story'), findsOneWidget);
    // The keyboard goes along: what is typed next is the second one's.
    tester.testTextInput.enterText('High tide at one');
    await tester.pump();
    expect(field('Low tide, a story'), findsOneWidget);
    expect(field('High tide at one'), findsOneWidget);

    await go(Routes.chat);
    expect(find.byType(ChannelPage), findsNothing);
    await go('/channel/c1');
    expect(field('Low tide, a story'), findsOneWidget);
    expect(field('High tide at one'), findsOneWidget);
    expect(tester.testTextInput.isVisible, isFalse);

    // Refused once the page is left, it is there again as well.
    server.failing = '/m1/update';
    await tester.tap(field('Low tide, a story'));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(field('Low tide, a story'), findsNothing);
    await go(Routes.chat);
    await tester.pump(const Duration(seconds: 3));
    server.failing = null;
    await go('/channel/c1');
    expect(field('Low tide, a story'), findsOneWidget);

    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byIcon(Icons.close).first);
      await tester.pumpAndSettle();
    }
    await go(Routes.chat);
    expect(find.byType(ChannelPage), findsNothing);
    await go('/channel/c1');
    expect(find.byIcon(Icons.close), findsNothing);
  });

  testWidgets("a thread beside its channel shows its first message's changes, "
      'and goes with it', (tester) async {
    const page = ChannelPage(channelId: 'c1');
    final (server, _) = await _open(tester, page, post: _post);
    await _onMessage(tester, 'Low tide', 'Thread');
    await tester.pumpAndSettle();
    Finder inThread(String words) => find.descendant(
      of: find.byType(ThreadPanel),
      matching: find.textContaining(words, findRichText: true),
    );
    expect(inThread('Low tide at six'), findsOneWidget);

    Future<void> edit() async {
      await _onPost(tester, 'Edit');
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Low tide at six'),
        'Low tide at seven',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(inThread('Low tide at seven'), findsOneWidget);
      await _answered(tester);
    }

    server.failing = '/m1/update';
    await edit();
    expect(inThread('Low tide at six'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close).first);
    await tester.pumpAndSettle(const Duration(seconds: 10));

    server.failing = null;
    await edit();
    expect(inThread('Low tide at seven'), findsOneWidget);

    server.failing = '/m1/delete';
    await _deletePost(tester);
    await _answered(tester);
    expect(inThread('Low tide at seven'), findsOneWidget);
    server.failing = null;
    await _deletePost(tester);
    await tester.pumpAndSettle();
    expect(find.byType(ThreadPanel), findsNothing);
  });

  for (final leaves in [false, true]) {
    for (final (what, path, act)
        in <(String, String, Future<void> Function(WidgetTester))>[
          (
            'reaction',
            '/reactions/add',
            (tester) => tester.tap(find.textContaining('👍').first),
          ),
          ('pin', '/m1/pin', (tester) => _onPost(tester, 'Pin')),
          ('delete', '/m1/delete', (tester) => _deletePost(tester)),
        ]) {
      testWidgets('a refused $what '
          '${leaves ? 'says nothing over another page' : 'says so'}', (
        tester,
      ) async {
        const page = ChannelPage(channelId: 'c1');
        final (server, _) = await _open(tester, page, post: _post);
        var asked = 0;
        server
          ..failing = path
          ..onFailure = () {
            asked++;
            if (leaves) NavigationService.router.go(Routes.notes);
          };
        final changed = switch (what) {
          'reaction' => () => find.text('👍 2').evaluate().isNotEmpty,
          'pin' =>
            () => find.byIcon(Icons.push_pin_outlined).evaluate().isNotEmpty,
          _ => () => find.textContaining('Low tide').evaluate().isEmpty,
        };
        expect(changed(), isFalse);
        await act(tester);
        await tester.pump();
        expect(changed(), isTrue);
        await _answered(tester);
        if (!leaves) expect(changed(), isFalse);
        check(asked).equals(1);
        expect(find.text(_failure), leaves ? findsNothing : findsOneWidget);
        await tester.pumpAndSettle(const Duration(seconds: 10));
      });
    }
  }

  for (final (item, path) in [
    ('Leave Channel', '/c1/members/active'),
    ('Delete Channel', '/c1/delete'),
  ]) {
    testWidgets('$item closes the page at once, and a refusal is said though '
        'the page is gone', (tester) async {
      const page = ChannelPage(channelId: 'c1');
      final (server, container) = await _open(tester, page, post: _post);
      server.failing = path;
      await _confirm(tester, item);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      List<String> listed() => [
        for (final channel in container.read(channelsListProvider).requireValue)
          channel.id,
      ];
      check(listed()).not((it) => it.contains('c1'));
      expect(find.text('A chat'), findsOneWidget);
      expect(server.notices, isEmpty);
      await _answered(tester);
      check(listed()).contains('c1');
      final what = item.split(' ').first.toLowerCase();
      check(server.notices.single).contains(what);
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });
  }

  for (final MapEntry(key: name, value: (home, openForm)) in _forms.entries) {
    testWidgets('a rename on the channel $name keeps the rest of the channel, '
        "and shows the server's answer", (tester) async {
      final (server, container) = await _open(tester, home);

      await _rename(tester, openForm);

      check(server.edits.single).isA<Map<String, dynamic>>().deepEquals({
        'name': 'rock-pools',
        'description': 'Low water',
        'is_private': true,
        'data': {'season': 'spring'},
        'meta': {'colour': 'teal'},
      });
      expect(find.textContaining('rock-pools-2'), findsOneWidget);
      expect(find.textContaining('tide-pools'), findsNothing);
      // What the answer leaves out stays.
      final listed = container.read(channelsListProvider).value!.single;
      check(listed.name).equals('rock-pools-2');
      check(listed.isManager).isTrue();
    });

    for (final (what, path) in [('read', '/c1'), ('saved', '/c1/update')]) {
      testWidgets('a rename on the channel $name shows at once, and says when '
          'the channel could not be $what, and keeps what was filled in', (
        tester,
      ) async {
        final (server, _) = await _open(tester, home);
        server.failing = path;

        await _rename(
          tester,
          openForm,
          whileAsked: () =>
              expect(find.textContaining('rock-pools'), findsOneWidget),
        );

        expect(find.text(_editFailed), findsOneWidget);
        expect(find.textContaining('tide-pools'), findsOneWidget);

        // As it was filled in, from the notice and from the menu, until it is
        // cancelled.
        final action = find.widgetWithText(TextButton, 'Edit Channel');
        Finder field(String words) => find.widgetWithText(TextField, words);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(field('rock-pools'), findsOneWidget);
        expect(field('Low water'), findsOneWidget);
        await tester.tap(find.widgetWithText(ConduitTextButton, 'Save'));
        await _answered(tester);
        await tester.pumpAndSettle(const Duration(seconds: 10));
        expect(action, findsNothing);

        await openForm(tester);
        await tester.pumpAndSettle();
        expect(field('rock-pools'), findsOneWidget);
        await tester.tap(find.widgetWithText(ConduitTextButton, 'Cancel'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        await openForm(tester);
        await tester.pumpAndSettle();
        expect(field('tide-pools'), findsOneWidget);
        await tester.tap(find.widgetWithText(ConduitTextButton, 'Cancel'));
        await tester.pumpAndSettle();
      });
    }

    testWidgets('the notice of a refused rename on the channel $name opens the '
        'channel as it is by then', (tester) async {
      final (server, container) = await _open(tester, home);
      server.failing = '/c1/update';
      await _rename(tester, openForm);
      server.failing = null;
      final list = container.read(channelsListProvider.notifier);
      unawaited(
        list.edit(
          container.read(channelsListProvider).requireValue.single,
          name: 'rock-pools-2',
          description: 'Low water',
        ),
      );
      await _answered(tester);
      check(server.edits).length.equals(1);

      await tester.tap(find.widgetWithText(TextButton, 'Edit Channel'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'rock-pools-2').last,
        'tide-pools',
      );
      await tester.tap(find.widgetWithText(ConduitTextButton, 'Save'));
      await _answered(tester);
      check(server.edits).length.equals(2);
      check((server.edits.last! as Map)['name']).equals('tide-pools');
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });

    testWidgets('a rename on the channel $name that fails for the account '
        'before says nothing', (tester) async {
      final (server, _) = await _open(tester, home);
      server
        ..failing = '/c1/update'
        ..onFailure = server.endSession;

      await _rename(tester, openForm);

      expect(find.text(_editFailed), findsNothing);
    });
  }

  for (final MapEntry(key: name, value: (home, openForm)) in _forms.entries) {
    testWidgets('Edit Channel on the notice of a refused rename on the channel '
        '$name opens the form as it was filled in from another page, too', (
      tester,
    ) async {
      final (server, _) = await _open(tester, home);
      server.failing = '/c1/update';
      await _rename(tester, openForm);
      expect(find.text(_editFailed), findsOneWidget);
      if (home is ChannelPage) {
        check(
          tester.getRect(find.byType(ChannelComposer)).bottom,
        ).isLessOrEqual(tester.getRect(find.byType(SnackBar)).top);
      }

      NavigationService.router.go(Routes.notes);
      await tester.pumpAndSettle();
      expect(find.text('All notes'), findsOneWidget);
      // Refused once more from there, it is said there.
      for (final fails in [true, false]) {
        await tester.tap(find.text('Edit Channel'));
        await tester.pumpAndSettle();
        final field = find.widgetWithText(TextField, 'rock-pools');
        expect(field, findsOneWidget);
        if (!fails) server.failing = null;
        await tester.tap(find.widgetWithText(ConduitTextButton, 'Save'));
        await _answered(tester);
        expect(find.text(_editFailed), fails ? findsOneWidget : findsNothing);
      }
      check(server.edits).length.equals(1);
      expect(find.text('All notes'), findsOneWidget);
    });

    testWidgets('the notice of a refused rename on the channel $name goes once '
        'the channel is deleted elsewhere', (tester) async {
      final (server, container) = await _open(tester, home);
      server.failing = '/c1/update';
      await _rename(tester, openForm);
      expect(find.text('Edit Channel'), findsOneWidget);
      // As the delete of it is told, and as the list is read again.
      container.read(channelsListProvider.notifier).removeChannel('c1');
      await tester.pump();
      await tester.pump();
      expect(find.text('Edit Channel'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });

    testWidgets('the notice of a refused rename on the channel $name goes with '
        'the session', (tester) async {
      final (server, _) = await _open(tester, home);
      server.failing = '/c1/update';
      await _rename(tester, openForm);
      expect(find.text(_editFailed), findsOneWidget);
      server.endSession();
      await tester.pump();
      await tester.pump();
      expect(find.text('Edit Channel'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });
  }

  testWidgets('the notice of a refused rename of a channel that the list '
      'does not have stays, and opens the form', (tester) async {
    final (home, openForm) = _forms['page']!;
    final (server, _) = await _open(tester, home, listed: false);
    server.failing = '/c1/update';
    await _rename(tester, openForm);
    await tester.tap(find.text('Edit Channel'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'rock-pools'), findsOneWidget);
  });

  for (final leaves in [false, true]) {
    for (final MapEntry(key: name, value: (home, openForm)) in _forms.entries) {
      if (leaves) {
        testWidgets('a rename on the channel $name that fails once another '
            'page is shown says nothing there', (tester) async {
          final (server, _) = await _open(tester, home);
          server
            ..failing = '/c1/update'
            ..onFailure = () => NavigationService.router.go(Routes.notes);

          await _rename(tester, openForm);

          expect(find.text('All notes'), findsOneWidget);
          expect(find.text(_editFailed), findsNothing);
        });
      }

      testWidgets(
        'notifying for mentions only on the channel $name that fails '
        '${leaves ? 'once another page is shown says nothing there' : 'says so'}',
        (tester) async {
          final (server, _) = await _open(tester, home);
          server.failing = '/c1/members/mute';
          if (leaves) {
            server.onFailure = () => NavigationService.router.go(Routes.notes);
          }

          await _muteOn[name]!(tester);
          await _answered(tester);

          expect(
            find.text(_mentionsFailed),
            leaves ? findsNothing : findsOneWidget,
          );
          await tester.pumpAndSettle(const Duration(seconds: 10));
        },
      );
    }

    testWidgets('a rename in the sidebar that fails '
        '${leaves ? 'once it is closed says nothing' : 'says so'}', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(400, 800);
      addTearDown(tester.view.reset);
      final (server, _) = await _open(
        tester,
        const ResponsiveDrawerLayout(
          drawer: Material(child: ChannelListTab()),
          child: Scaffold(body: Text('A chat')),
        ),
      );
      final sidebar = tester.state<ResponsiveDrawerLayoutState>(
        find.byType(ResponsiveDrawerLayout),
      )..open();
      await tester.pumpAndSettle();
      server.failing = '/c1/update';
      if (leaves) server.onFailure = sidebar.close;

      await _rename(tester, _forms['list']!.$2);

      check(sidebar.isOpen).equals(!leaves);
      expect(find.text(_editFailed), leaves ? findsNothing : findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });
  }
}
