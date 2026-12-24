import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _apiOwner = NotifierProvider<_ApiOwner, ApiService?>(_ApiOwner.new);
final _authEpoch = NotifierProvider<_AuthEpoch, Object>(_AuthEpoch.new);
final _online = NotifierProvider<_Online, bool>(_Online.new);

// A tapped thread notification while a channel page is already up: the
// router keeps that page (its key is the route's path pattern), so the new
// target arrives through didUpdateWidget, not initState. Whichever target
// came last wins, and a read for a channel or session left opens nothing.
void main() {
  late _ThreadApi api;
  late ProviderContainer container;

  setUp(() {
    api = _ThreadApi();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => ref.watch(_apiOwner)),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_authEpoch),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        socketServiceProvider.overrideWithValue(null),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
      ],
    );
    addTearDown(container.dispose);
    container.read(_apiOwner.notifier).set(api);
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

  Future<void> settle(WidgetTester tester, {int frames = 5}) async {
    for (var i = 0; i < frames; i++) {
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

  testWidgets('on a phone, one thread sheet at most: the same thread tapped '
      'again keeps it, another replaces it, with what was opened over it, '
      'even before it is shown', (tester) async {
    tester.view
      ..physicalSize = const Size(400, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Iterable<ThreadPanel> sheets() => tester.widgetList<ThreadPanel>(
      find.byType(ThreadPanel, skipOffstage: false),
    );
    api.messages = [
      {..._message('root-5', 'channel-1'), 'reply_count': 1},
    ];

    await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: '1'));
    await settle(tester);
    check(sheets().map((p) => p.parentMessage.id)).deepEquals(['root-1']);

    await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: '2'));
    await settle(tester);
    check(sheets().map((p) => p.parentMessage.id)).deepEquals(['root-1']);

    await tester.pumpWidget(page('channel-1', thread: 'root-2', tap: '3'));
    // The first sheet's exit, then the second's entry.
    await settle(tester, frames: 20);
    check(sheets().map((p) => p.parentMessage.id)).deepEquals(['root-2']);

    // A modal opened over the sheet, such as the reaction picker, goes with
    // it: left open, it would sit under the new sheet.
    unawaited(
      showModalBottomSheet<void>(
        context: tester.element(find.byType(ThreadPanel)),
        builder: (_) => const Text('Opened over the thread'),
      ),
    );
    await settle(tester);
    await tester.pumpWidget(page('channel-1', thread: 'root-3', tap: '4'));
    await settle(tester, frames: 20);
    check(find.text('Opened over the thread').evaluate()).isEmpty();
    check(sheets().map((p) => p.parentMessage.id)).deepEquals(['root-3']);
    shown(tester)!.onClose();
    await settle(tester, frames: 20);
    check(sheets()).isEmpty();

    // A target's read and a tap on another thread land in one frame: the
    // first sheet is not shown yet when the second replaces it.
    final held = api.hold('root-4');
    await tester.pumpWidget(page('channel-1', thread: 'root-4', tap: '5'));
    await settle(tester);
    held.complete(_message('root-4', 'channel-1'));
    await tester.tap(find.text('1 reply'));
    await settle(tester, frames: 20);
    check(sheets().map((p) => p.parentMessage.id)).deepEquals(['root-5']);

    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
  });

  testWidgets('on a phone, a thread sheet asked for or open in a channel, '
      'session or account left never shows under the next one', (tester) async {
    tester.view
      ..physicalSize = const Size(400, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Iterable<ThreadPanel> sheets() => tester.widgetList<ThreadPanel>(
      find.byType(ThreadPanel, skipOffstage: false),
    );
    api.messages = [
      {..._message('root-1', 'channel-1'), 'reply_count': 1},
    ];
    await tester.pumpWidget(page('channel-1'));
    await settle(tester);

    // Asked for, and the channel changes before it is shown.
    await tester.tap(find.text('1 reply'));
    await tester.pumpWidget(page('channel-2'));
    await settle(tester, frames: 20);
    check(sheets()).isEmpty();

    // Shown, and the channel changes under it.
    await tester.pumpWidget(page('channel-1'));
    await settle(tester);
    await tester.tap(find.text('1 reply'));
    await settle(tester, frames: 20);
    check(sheets().map((p) => p.channelId)).deepEquals(['channel-1']);
    await tester.pumpWidget(page('channel-2'));
    await settle(tester, frames: 20);
    check(sheets()).isEmpty();

    // Shown, and the session or account changes under the same channel id.
    for (final change in <void Function()>[
      () => container.read(_authEpoch.notifier).rotate(),
      () => container.read(_apiOwner.notifier).set(api = _ThreadApi()),
    ]) {
      api.messages = [
        {..._message('root-1', 'channel-2'), 'reply_count': 1},
      ];
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(page('channel-2'));
      await settle(tester);
      await tester.tap(find.text('1 reply'));
      await settle(tester, frames: 20);
      check(sheets().map((p) => p.channelId)).deepEquals(['channel-2']);
      change();
      await settle(tester, frames: 20);
      check(sheets()).isEmpty();
    }

    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
  });

  testWidgets('a thread read that returns after the channel changed, or '
      'after its channel was opened without a thread, opens nothing', (
    tester,
  ) async {
    final held = api.hold('root-1');
    await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: '1'));
    await settle(tester);
    await tester.pumpWidget(page('channel-2'));
    await settle(tester);

    held.complete(_message('root-1', 'channel-1'));
    await settle(tester);
    check(shown(tester)).isNull();

    final withdrawn = api.hold('root-3');
    await tester.pumpWidget(page('channel-2', thread: 'root-3', tap: '2'));
    await settle(tester);
    await tester.pumpWidget(page('channel-2'));
    await settle(tester);

    withdrawn.complete(_message('root-3', 'channel-2'));
    await settle(tester);
    check(shown(tester)).isNull();

    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
  });

  testWidgets('a thread opened by hand while a tapped one is still being read '
      'stays open', (tester) async {
    api.messages = [
      {..._message('root-2', 'channel-1'), 'reply_count': 1},
    ];
    final held = api.hold('root-1');
    await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: '1'));
    await settle(tester);

    await tester.tap(find.text('1 reply'));
    await settle(tester);
    check(shown(tester))
        .isNotNull()
        .has((p) => p.parentMessage.id, 'parent')
        .equals('root-2');

    held.complete(_message('root-1', 'channel-1'));
    await settle(tester);
    check(shown(tester))
        .isNotNull()
        .has((p) => p.parentMessage.id, 'parent')
        .equals('root-2');

    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
  });

  testWidgets('a thread that is gone, or not open to the account, says so, and '
      'a server that fails does not', (tester) async {
    final said = find.text("This channel or message isn't available to you.");
    for (final (index, (status, says)) in const [
      (null, true),
      (404, true),
      (403, true),
      (500, false),
    ].indexed) {
      final held = api.hold('root-1');
      await tester.pumpWidget(
        page('channel-1', thread: 'root-1', tap: '$index'),
      );
      await settle(tester);
      if (status == null) {
        held.complete(null);
      } else {
        held.completeError(_refused(status));
      }
      await settle(tester);
      expect(said, says ? findsOneWidget : findsNothing, reason: '$status');
      check(shown(tester)).isNull();
      // Its time on screen, which starts once it is all there.
      await settle(tester, frames: 20);
      await tester.pump(const Duration(seconds: 10));
      await settle(tester, frames: 20);
      expect(said, findsNothing);
    }
  });

  testWidgets('a refused thread is said on the page and for the account that '
      'asked, over no other thread, and not beside a refused channel', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<Completer<Map<String, dynamic>?>> asked(String tap) async {
      final held = api.hold('root-1');
      await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: tap));
      await settle(tester);
      return held;
    }

    Future<void> leave() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    }

    final said = find.byType(SnackBar);

    // The whole channel is closed: its page says it.
    var held = await asked('1');
    api.channelRefusal = _refused(403);
    held.completeError(_refused(403));
    await settle(tester);
    expect(said, findsNothing);
    check(container.read(channelRefusedProvider('channel-1'))).isTrue();
    api.channelRefusal = null;
    await leave();

    // Another page lies over it.
    held = await asked('2');
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
    );
    await settle(tester, frames: 20);
    held.completeError(_refused(404));
    await settle(tester);
    expect(said, findsNothing);
    navigator.pop();
    await settle(tester, frames: 20);
    expect(said, findsNothing);
    await leave();

    // Another thread's sheet is open: it closes.
    await tester.pumpWidget(page('channel-1', thread: 'root-2', tap: '3'));
    await settle(tester);
    check(shown(tester)).isNotNull();
    held = await asked('4');
    held.completeError(_refused(404));
    await settle(tester, frames: 20);
    check(shown(tester)).isNull();
    expect(said, findsOneWidget);
    await leave();

    // The account changed, and no frame has come since.
    held = await asked('5');
    container.read(_authEpoch.notifier).rotate();
    held.completeError(_refused(404));
    await settle(tester);
    expect(said, findsNothing);
    await leave();
  });

  testWidgets('a thread refused with its channel is not asked for again once '
      'the connection is back, and one the server could not say of is', (
    tester,
  ) async {
    for (final (status, again) in const [(403, false), (500, true)]) {
      final held = api.hold('root-1');
      await tester.pumpWidget(
        page('channel-1', thread: 'root-1', tap: '$status'),
      );
      await settle(tester);
      api.channelRefusal = _refused(status);
      held.completeError(_refused(403));
      await settle(tester);

      api
        ..channelRefusal = null
        ..hold('root-1').complete(_message('root-1', 'channel-1'));
      container.read(_online.notifier).set(false);
      await settle(tester);
      container.read(_online.notifier).set(true);
      await settle(tester);
      check(shown(tester) != null, because: '$status').equals(again);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    }
  });

  testWidgets('a thread read that returns after the session or account '
      'changed opens nothing', (tester) async {
    for (final change in <void Function()>[
      () => container.read(_authEpoch.notifier).rotate(),
      () => container.read(_apiOwner.notifier).set(api = _ThreadApi()),
    ]) {
      final held = api.hold('root-1');
      await tester.pumpWidget(page('channel-1', thread: 'root-1', tap: '1'));
      await settle(tester);
      change();
      await settle(tester);

      held.complete(_message('root-1', 'channel-1'));
      await settle(tester);
      check(shown(tester)).isNull();

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    }
  });
}

class _ApiOwner extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  void set(ApiService? value) => state = value;
}

class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool value) => state = value;
}

class _AuthEpoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void rotate() => state = Object();
}

Map<String, dynamic> _message(String id, String channelId) => {
  'id': id,
  'channel_id': channelId,
  'user_id': 'user-1',
  'content': 'Plans for the offsite',
  'user': {'id': 'user-1', 'name': 'Alice', 'email': 'alice@example.test'},
};

DioException _refused(int status) => DioException.badResponse(
  statusCode: status,
  requestOptions: RequestOptions(),
  response: Response(requestOptions: RequestOptions(), statusCode: status),
);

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
  List<Map<String, dynamic>> messages = const [];
  DioException? channelRefusal;

  /// Holds the read of message [id] until completed.
  Completer<Map<String, dynamic>?> hold(String id) =>
      _held[id] = Completer<Map<String, dynamic>?>();

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => switch (channelRefusal) {
    final refusal? => throw refusal,
    _ => {'id': channelId, 'name': 'Channel $channelId'},
  };

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => messages;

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
