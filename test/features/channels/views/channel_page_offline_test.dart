import 'dart:async';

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
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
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
  late Map<String, dynamic> permissions;

  setUp(() async {
    server = _Server();
    permissions = const {};
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
        socketServiceProvider.overrideWithValue(null),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        currentUserProvider.overrideWith((ref) async => null),
        userPermissionsProvider.overrideWith((ref) async => permissions),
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
          // The page and a thread's sheet are on a navigator of their own.
          home: Navigator(
            onDidRemovePage: (_) {},
            pages: [
              MaterialPage<void>(
                child: ChannelPage(channelId: 'c1', openThreadId: thread),
              ),
            ],
          ),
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
      'Retry loads the channel and its thread', (tester) async {
    server.down = true;
    await open(tester, thread: 'root');
    expect(find.text(_why), findsOneWidget);
    server.down = false;
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(find.text('Low tide at six.'), findsWidgets);
    expect(find.byType(ThreadPanel), findsOneWidget);
  });

  testWidgets('a thread no longer asked for does not open once there is a '
      'connection', (tester) async {
    connect(false);
    await open(tester, thread: 'root');
    await open(tester);
    connect(true);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsOneWidget);
    expect(find.byType(ThreadPanel), findsNothing);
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
    for (final (status, page, signedIn, channels, said) in [
      (404, false, true, true, gone),
      (403, false, true, true, gone),
      (401, false, true, false, gone),
      // A token that ran out, in the same words.
      (401, false, true, true, null),
      (401, true, true, false, null),
      (401, false, false, false, null),
      (500, false, true, true, null),
    ]) {
      permissions = {
        'features': {'channels': channels},
      };
      container.invalidate(userPermissionsProvider);
      server.refusal = (status: status, page: page);
      container.read(_signedIn.notifier).set(signedIn);
      container.invalidate(channelMessagesProvider);
      await open(tester);
      final reason =
          '$status, page: $page, signed in: $signedIn, channels: $channels';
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

  testWidgets('what the account may no longer read goes from the page', (
    tester,
  ) async {
    await open(tester);
    server.refusal = (status: 403, page: false);
    container.invalidate(channelMessagesProvider);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsNothing);
    final gone = find.text("This channel or message isn't available to you.");
    expect(gone, findsOneWidget);

    // Nor does it come back with the connection going, or a read failing.
    connect(false);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsNothing);
    server.refusal = null;
    container.invalidate(channelMessagesProvider);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsNothing);
    connect(true);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsOneWidget);
  });

  testWidgets('a channel refused while its messages could not be read hides '
      'them, and leaves the open channel of another page alone', (
    tester,
  ) async {
    await open(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    const other = Channel(id: 'c2', name: 'marsh');
    container.read(activeChannelProvider.notifier).set(other);
    server
      ..messagesDown = true
      ..refusesDetails = true;
    await open(tester);
    expect(find.text('Low tide at six.'), findsNothing);
    // The refusal is told, not the messages' lost connection.
    expect(find.text(_why), findsNothing);
    expect(
      find.text("This channel or message isn't available to you."),
      findsOneWidget,
    );
    expect(find.text('Retry'), findsNothing);
    check(container.read(activeChannelProvider)).equals(other);
  });

  testWidgets('a channel refused after its messages were read hides them', (
    tester,
  ) async {
    final held = server.holdDetails = Completer<void>();
    server.refusesDetails = true;
    await open(tester);
    expect(find.text('Low tide at six.'), findsOneWidget);
    held.complete();
    await settle(tester);
    expect(find.text('Low tide at six.'), findsNothing);
    expect(
      find.text("This channel or message isn't available to you."),
      findsOneWidget,
    );
  });

  testWidgets('a refusal of the messages alone takes the replies and the '
      "bar's actions too, and nothing posted live brings any back", (
    tester,
  ) async {
    await open(tester, thread: 'root');
    final more = find.byIcon(Icons.more_vert);
    expect(more, findsOneWidget);
    expect(find.text('No replies yet'), findsOneWidget);
    server.refusal = (status: 403, page: false);
    container.invalidate(channelMessagesProvider);
    await settle(tester);
    void nothingShows() {
      expect(find.text('Low tide at six.'), findsNothing);
      expect(find.text('No replies yet'), findsNothing);
      expect(more, findsNothing);
    }

    nothingShows();
    final live = ChannelMessage.fromJson(_message('m2', 'High tide at noon.'));
    container.read(channelMessagesProvider('c1').notifier).prependMessage(live);
    await settle(tester);
    nothingShows();
    expect(find.text('High tide at noon.'), findsNothing);
  });

  testWidgets('permissions that come after a 401 still count once a later read '
      'times out', (tester) async {
    permissions = {
      'features': {'channels': true},
    };
    await open(tester);
    server.refusal = (status: 401, page: false);
    container.invalidate(channelMessagesProvider);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsOneWidget);
    server
      ..refusal = null
      ..messagesDown = true;
    container.invalidate(channelMessagesProvider);
    await settle(tester);
    permissions = {
      'features': {'channels': false},
    };
    container.invalidate(userPermissionsProvider);
    await settle(tester);
    expect(find.text('Low tide at six.'), findsNothing);
    expect(
      find.text("This channel or message isn't available to you."),
      findsOneWidget,
    );
  });

  testWidgets('an empty channel says when it could not be read again', (
    tester,
  ) async {
    server.messages = const [];
    await open(tester);
    expect(find.text(_why), findsNothing);
    server.down = true;
    container.invalidate(channelMessagesProvider);
    await settle(tester);
    expect(find.text(_why), findsOneWidget);
  });

  testWidgets('the bar names this channel, not the one open before, nor one '
      "of another account's list", (tester) async {
    await container.read(channelsListProvider.future);
    container
        .read(activeChannelProvider.notifier)
        .set(const Channel(id: 'c2', name: 'marsh', userCount: 7));
    connect(false);
    await open(tester);
    expect(find.text('harbour'), findsOneWidget);
    expect(find.text('marsh'), findsNothing);
    expect(
      find.byKey(const ValueKey('channel-page-members-button')),
      findsNothing,
    );

    container.read(_session.notifier).change();
    await settle(tester);
    expect(find.text('harbour'), findsNothing);
  });

  testWidgets('once the connection is back, what was still being read is read '
      'again, and so is what failed under older messages', (tester) async {
    server.hold = Completer<void>();
    await open(tester, thread: 'root');
    connect(false);
    await settle(tester);
    server.hold = null;
    connect(true);
    await settle(tester);
    expect(find.byType(ThreadPanel), findsOneWidget);

    final (:channel, :thread) = server.reads;
    connect(false);
    container
      ..invalidate(channelMessagesProvider)
      ..invalidate(threadMessagesProvider);
    // Past the tries it makes by itself.
    await tester.pump(const Duration(minutes: 1));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
    expect(find.text('Low tide at six.'), findsWidgets);
    final before = server.reads;
    final details = server.details;
    connect(true);
    await settle(tester);
    check(server.reads.channel).isGreaterThan(before.channel);
    check(server.reads.thread).isGreaterThan(before.thread);
    // Reading the details counts the channel as read: they were there.
    check(server.details).equals(details);
    check(before.channel).isGreaterThan(channel);
    check(before.thread).isGreaterThan(thread);
  });

  testWidgets('a message sent without a connection says that it was not sent, '
      'and why', (tester) async {
    await open(tester);
    connect(false);
    await tester.enterText(find.byType(EditableText).first, 'High tide?');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')).first);
    await settle(tester);
    check(server.posts).equals(1);
    expect(find.text(_why), findsOneWidget);
    final box = tester.widget<EditableText>(find.byType(EditableText).first);
    check(box.controller.text).isEmpty();
    expect(find.text('High tide?'), findsOneWidget);
    expect(find.text('Not sent'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
  });

  // What an earlier run left is in the same list.
  for (final inThread in [false, true]) {
    testWidgets('what was not sent stands under why ${inThread ? 'a thread' : 'the channel'} '
        'cannot be read, and with the messages once it can', (tester) async {
      if (inThread) {
        server.threadDown = true;
      } else {
        connect(false);
      }
      await open(tester, thread: inThread ? 'root' : null);
      final part = inThread
          ? find.byType(ThreadPanel)
          : find.byType(ChannelPage);
      Finder inPart(String text) =>
          find.descendant(of: part, matching: find.text(text));
      expect(inPart(_why), findsOneWidget);
      server.down = true;
      unawaited(
        container
            .read(channelSendsProvider.notifier)
            .send('c1', content: 'High tide?', parentId: inThread ? 'root' : null)
            .sent
            .then((_) {}, onError: (_) {}),
      );
      await settle(tester);
      expect(inPart('High tide?'), findsOneWidget);
      expect(inPart('Not sent'), findsOneWidget);
      expect(inPart(_why), findsOneWidget);
      check(tester.getTopLeft(inPart(_why)).dy)
          .isLessThan(tester.getTopLeft(inPart('High tide?')).dy);

      server.threadDown = false;
      connect(false);
      await settle(tester);
      connect(true);
      await settle(tester);
      expect(inPart(_why), findsNothing);
      expect(inPart('High tide?'), findsOneWidget);
      expect(inPart('Not sent'), findsOneWidget);
      expect(inPart('Low tide at six.'), findsWidgets);
    });
  }

  for (final inThread in [false, true]) {
    testWidgets('Copy on what was not sent in ${inThread ? 'a thread' : 'a channel'} '
        'gives a mention by its name', (tester) async {
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await open(tester, thread: inThread ? 'root' : null);
      server.down = true;
      unawaited(
        container
            .read(channelSendsProvider.notifier)
            .send(
              'c1',
              content: 'High tide, <@U:u7|Robin>?',
              parentId: inThread ? 'root' : null,
            )
            .sent
            .then((_) {}, onError: (_) {}),
      );
      await settle(tester);
      await tester.longPress(find.text('High tide, @Robin?'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      check(copied).equals('High tide, @Robin?');
    });
  }

  for (final inThread in [false, true]) {
    testWidgets('Delete on what was not sent in ${inThread ? 'a thread' : 'a channel'} '
        'can be undone', (tester) async {
      // A phone's: there a thread is a sheet.
      tester.view.physicalSize = const Size(400, 800) * 3;
      addTearDown(tester.view.reset);
      await open(tester, thread: inThread ? 'root' : null);
      server.down = true;
      unawaited(
        container
            .read(channelSendsProvider.notifier)
            .send(
              'c1',
              content: 'High tide at noon.',
              parentId: inThread ? 'root' : null,
            )
            .sent
            .then((_) {}, onError: (_) {}),
      );
      await settle(tester);
      final unsent = find.text('High tide at noon.');
      for (final undone in [true, false]) {
        await tester.longPress(unsent);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Delete'));
        await settle(tester);
        expect(unsent, findsNothing);
        // The notice comes up, over a thread's sheet too.
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('Message deleted').hitTestable(), findsOneWidget);
        if (undone) await tester.tap(find.text('Undo'));
        await settle(tester);
        expect(unsent, undone ? findsOneWidget : findsNothing);
      }
      await tester.pumpAndSettle(const Duration(seconds: 10));
      expect(find.text('Undo'), findsNothing);
      expect(unsent, findsNothing);
    });
  }

  testWidgets('what was not sent does not stand in a channel the server refuses', (
    tester,
  ) async {
    connect(false);
    await open(tester);
    unawaited(
      container
          .read(channelSendsProvider.notifier)
          .send('c1', content: 'High tide?')
          .sent
          .then((_) {}, onError: (_) {}),
    );
    await settle(tester);
    expect(find.text('High tide?'), findsOneWidget);
    server.refusal = (status: 403, page: false);
    connect(true);
    await settle(tester);
    expect(find.text('High tide?'), findsNothing);
    expect(
      find.text("This channel or message isn't available to you."),
      findsOneWidget,
    );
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
  bool messagesDown = false;
  bool refusesDetails = false;
  Completer<void>? holdDetails;

  /// How often the channel's details were asked for.
  int details = 0;
  List<Map<String, dynamic>> messages = [_message('root', 'Low tide at six.')];

  /// Holds back the first message of a thread while set.
  Completer<void>? hold;

  /// How often each was asked for.
  ({int channel, int thread}) reads = (channel: 0, thread: 0);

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
  }) async {
    details += 1;
    await holdDetails?.future;
    if (refusesDetails) throw _refusal(403);
    return _answer(_channel);
  }

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async {
    reads = (channel: reads.channel + 1, thread: reads.thread);
    if (refusal case (:final status, :final page)) {
      throw _refusal(status, page: page);
    }
    return _answer(messages, refused: messagesDown);
  }

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async {
    await hold?.future;
    return _answer(_message(messageId, 'Low tide at six.'));
  }

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async {
    reads = (channel: reads.channel, thread: reads.thread + 1);
    return _answer([
      _message(messageId, 'Low tide at six.'),
    ], refused: threadDown);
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
  }) async {
    posts += 1;
    return _answer(_message('m2', content));
  }
}

DioException _refusal(int status, {bool page = false}) =>
    DioException.badResponse(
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
