import 'package:checks/checks.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _why = 'Unable to connect to server. Please check your connection.';

final _online = NotifierProvider<_Online, bool>(_Online.new);
final _signedIn = NotifierProvider<_Online, bool>(_Online.new);
final _session = NotifierProvider<_Session, Object>(_Session.new);

// Channels are not kept on the device. Without a connection their page says
// so, and loads by itself once there is one.
void main() {
  late _Server server;
  late ProviderContainer container;

  setUp(() async {
    server = _Server();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
        socketServiceProvider.overrideWithValue(null),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        currentUserProvider.overrideWith((ref) async => null),
        isAuthenticatedProvider2.overrideWith((ref) => ref.watch(_signedIn)),
      ],
    );
  });

  Future<void> settle(WidgetTester tester) async {
    for (var frame = 0; frame < 5; frame++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  void connect(bool online) {
    server.down = !online;
    container.read(_online.notifier).set(online);
  }

  /// Opens the channel, from a link to a thread in it with [thread].
  Future<void> open(WidgetTester tester, {String? thread}) async {
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChannelPage(channelId: 'c1', openThreadId: thread),
        ),
      ),
    );
    await settle(tester);
  }

  testWidgets('a channel opened without a connection says so under its name, '
      'and loads with its thread once there is one', (tester) async {
    await container.read(channelsListProvider.future);
    connect(false);
    await open(tester, thread: 'root');
    expect(find.text(_why), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('harbour'), findsOneWidget);

    connect(true);
    await settle(tester);
    expect(find.text(_why), findsNothing);
    expect(find.text('Low tide at six.'), findsWidgets);
    expect(find.byType(ThreadPanel), findsOneWidget);
  });

  testWidgets('a first read that fails says so while it is tried again, and '
      'Retry loads the channel', (tester) async {
    server.down = true;
    await open(tester);
    expect(find.text(_why), findsOneWidget);
    server.down = false;
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(find.text('Low tide at six.'), findsOneWidget);
  });

  testWidgets("a later read that fails leaves the messages, but not another "
      "account's", (tester) async {
    await open(tester);
    connect(false);
    container.invalidate(channelMessagesProvider);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsOneWidget);
    expect(find.text(_why), findsNothing);

    container.read(_session.notifier).change();
    await settle(tester);
    expect(find.text('Low tide at six.'), findsNothing);
    expect(find.text(_why), findsOneWidget);
  });

  testWidgets('a channel the server refuses is not available, which Retry '
      "can't help, unless a proxy or a lost sign-in refused it", (
    tester,
  ) async {
    const gone = "This channel or message isn't available to you.";
    for (final (status, page, signedIn, said) in [
      (404, false, true, gone),
      (403, false, true, gone),
      (401, false, true, gone),
      (401, true, true, null),
      (401, false, false, null),
      (500, false, true, null),
    ]) {
      server.refusal = (status: status, page: page);
      container.read(_signedIn.notifier).set(signedIn);
      container.invalidate(channelMessagesProvider);
      await open(tester);
      final reason = '$status, page: $page, signed in: $signedIn';
      expect(
        find.text(said ?? 'Something went wrong. Please try again.'),
        findsOneWidget,
        reason: reason,
      );
      expect(
        find.text('Retry'),
        said == null ? findsOneWidget : findsNothing,
        reason: reason,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('a message sent without a connection stays in the box, and the '
      'page says why', (tester) async {
    await open(tester);
    connect(false);
    await tester.enterText(find.byType(EditableText).first, 'High tide?');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')).first);
    await settle(tester);
    check(server.posts).equals(1);
    expect(find.text(_why), findsOneWidget);
    final box = tester.widget<EditableText>(find.byType(EditableText).first);
    check(box.controller.text).equals('High tide?');
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a thread that could not be read says so, and loads once there '
      'is a connection', (tester) async {
    server.threadDown = true;
    await open(tester, thread: 'root');
    final said = find.descendant(
      of: find.byType(ThreadPanel),
      matching: find.text(_why),
    );
    expect(said, findsOneWidget);
    connect(false);
    await settle(tester);
    server.threadDown = false;
    connect(true);
    await settle(tester);
    expect(said, findsNothing);
    expect(find.text('No replies yet'), findsOneWidget);
  });
}

final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool online) => state = online;
}

final class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void change() => state = Object();
}

Map<String, dynamic> _message(String id, String content) => {
  'id': id,
  'channel_id': 'c1',
  'user_id': 'u1',
  'content': content,
  'created_at': 1,
  'user': {'id': 'u1', 'name': 'Robin'},
};

final class _Server extends ApiService {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 'garden',
          name: 'Garden',
          url: 'https://garden.example.test',
        ),
        workerManager: WorkerManager(),
      );

  static const _channel = {
    'id': 'c1',
    'name': 'harbour',
    'user_id': 'u1',
    'write_access': true,
  };

  bool down = false;
  bool threadDown = false;

  /// The status it answers a read of the channel with, and whether that is a
  /// web page.
  ({int status, bool page})? refusal;
  int posts = 0;

  T _answer<T>(T answer, {bool refused = false}) => down || refused
      ? throw DioException.connectionError(
          requestOptions: RequestOptions(),
          reason: 'down',
        )
      : answer;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async =>
      _answer(([_channel], true));

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => _answer(_channel);

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async {
    if (refusal case (:final status, :final page)) {
      throw DioException.badResponse(
        statusCode: status,
        requestOptions: RequestOptions(),
        response: Response(
          requestOptions: RequestOptions(),
          statusCode: status,
          headers: Headers.fromMap({
            Headers.contentTypeHeader: [
              page ? 'text/html' : Headers.jsonContentType,
            ],
          }),
        ),
      );
    }
    return _answer([_message('root', 'Low tide at six.')]);
  }

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async => _answer(_message(messageId, 'Low tide at six.'));

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async =>
      _answer([_message(messageId, 'Low tide at six.')], refused: threadDown);

  @override
  Future<Map<String, dynamic>> postChannelMessage(
    String channelId, {
    required String content,
    String? tempId,
    String? replyToId,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    posts += 1;
    return _answer(_message('m2', content));
  }
}
