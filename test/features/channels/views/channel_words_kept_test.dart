import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_changes.dart';
import 'package:conduit_core/features/channels/providers/channel_drafts.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// What is typed in a channel or a thread is there again when that is, also after the
// app was ended.
void main() {
  late _Server server;
  late AppDatabase database;

  setUp(() {
    server = _Server();
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(pumpEventQueue);
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  /// One start of the app, signed in to the account of [on].
  ProviderContainer start({AppDatabase? on}) => ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(server),
      appDatabaseProvider.overrideWithValue(on ?? database),
      openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
      socketServiceProvider.overrideWithValue(null),
      isOnlineProvider.overrideWithValue(true),
      currentUserProvider.overrideWith(
        (ref) async => const User(
          id: 'ash',
          username: 'ash',
          email: 'ash@example.test',
          role: 'user',
        ),
      ),
      userPermissionsProvider.overrideWith((ref) async => const {}),
      isAuthenticatedProvider2.overrideWithValue(true),
    ],
  );

  Future<void> open(
    WidgetTester tester,
    ProviderContainer app,
    String channel, {
    String? thread,
  }) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: app,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChannelPage(
            key: ValueKey('$channel/$thread'),
            channelId: channel,
            openThreadId: thread,
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
  }

  Finder box({bool inThread = false}) => find
      .descendant(
        of: find.byType(inThread ? ThreadPanel : ChannelPage),
        matching: find.byType(EditableText),
      )
      .first;
  String words(WidgetTester tester, {bool inThread = false}) => tester
      .widget<EditableText>(box(inThread: inThread))
      .controller
      .text;
  Future<void> type(
    WidgetTester tester,
    String text, {
    bool inThread = false,
  }) async {
    await tester.enterText(box(inThread: inThread), text);
    await settle(tester);
  }

  Future<void> send(WidgetTester tester) async {
    await tester.showKeyboard(box());
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle(tester);
  }

  Future<void> reply(WidgetTester tester) async {
    await tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .singleWhere((action) => action.label == 'Reply')
        .onSelected();
    await settle(tester);
  }

  /// The app ends: what it has not stored by now is lost.
  Future<void> end(WidgetTester tester, ProviderContainer app) async {
    await leave(tester);
    app.dispose();
    // Notices and retries of its own.
    await tester.pump(const Duration(seconds: 30));
  }

  for (final inThread in [false, true]) {
    final thread = inThread ? 'root' : null;
    testWidgets('what is typed in a ${inThread ? 'thread' : 'channel'} is there again, '
        'in that one alone', (tester) async {
      var app = start();
      await open(tester, app, 'c1', thread: thread);
      await type(tester, 'Low tide at six', inThread: inThread);
      await leave(tester);

      await open(tester, app, 'c2', thread: thread);
      check(words(tester)).isEmpty();
      if (inThread) check(words(tester, inThread: true)).isEmpty();
      await leave(tester);
      await open(tester, app, 'c1', thread: 'root');
      check(words(tester, inThread: inThread)).equals('Low tide at six');
      check(words(tester, inThread: !inThread)).isEmpty();
      await end(tester, app);

      app = start();
      await open(tester, app, 'c1', thread: 'root');
      check(words(tester, inThread: inThread)).equals('Low tide at six');
      check(words(tester, inThread: !inThread)).isEmpty();
      await end(tester, app);
    });
  }

  testWidgets('another account finds none of it', (tester) async {
    final other = AppDatabase(NativeDatabase.memory());
    addTearDown(other.close);
    var app = start();
    await open(tester, app, 'c1');
    await type(tester, 'Low tide at six');
    await end(tester, app);

    app = start(on: other);
    await open(tester, app, 'c1');
    check(words(tester)).isEmpty();
    await end(tester, app);

    app = start();
    await open(tester, app, 'c1');
    check(words(tester)).equals('Low tide at six');
    await end(tester, app);
  });

  for (final taken in [true, false]) {
    testWidgets('a message that was sent is not in the box again, '
        '${taken ? 'taken' : 'or not'}', (tester) async {
      var app = start();
      await open(tester, app, 'c1');
      await reply(tester);
      await type(tester, 'Low tide at six');
      final recordings = database.composerRecordingsDao;
      await recordings.create(
        id: 'r1',
        scope: 'channel:c1',
        chatId: 'c1',
        createdAt: 1,
      );
      server.takes = taken;
      await send(tester);
      check(server.posted).deepEquals([('Low tide at six', 'root')]);
      check(words(tester)).isEmpty();
      await end(tester, app);

      app = start();
      await open(tester, app, 'c1');
      check(words(tester)).isEmpty();
      expect(find.textContaining('Replying to'), findsNothing);
      check(
        await tester.runAsync(
          () => database
              .customSelect(
                "SELECT (SELECT count(*) FROM composer_drafts WHERE scope = 'channel:c1') "
                "+ (SELECT count(*) FROM composer_recordings) AS n",
              )
              .getSingle(),
        ),
      ).isNotNull().has((row) => row.read<int>('n'), 'kept').equals(0);
      await end(tester, app);
    });
  }

  const deleted = "The message you're replying to was deleted";
  const alone =
      'The message you replied to was deleted, so yours was sent on its own.';
  for (final (what, goes, said) in <
    (
      String,
      Future<void> Function(WidgetTester tester, ProviderContainer app),
      bool,
    )
  >[
    (
      'deleted here',
      (tester, app) => app
          .read(channelChangesProvider.notifier)
          .delete('c1', 'root'),
      true,
    ),
    (
      'deleted here, which the server refuses',
      (tester, app) async {
        server.deletes = false;
        await app
            .read(channelChangesProvider.notifier)
            .delete('c1', 'root')
            .then((_) {}, onError: (_) {});
      },
      false,
    ),
    (
      'heard to be deleted',
      (tester, app) async {
        await app.read(channelDraftsProvider).threadGone('c1', 'root');
        app.read(channelMessagesProvider('c1').notifier).removeMessage('root');
      },
      true,
    ),
    (
      'gone as the channel is read again',
      (tester, app) async {
        server
          ..page = []
          ..gone = true;
        app.read(channelMessagesProvider('c1').notifier).readAgain();
      },
      true,
    ),
    (
      'further up than what is read again',
      (tester, app) async {
        server.page = [];
        app.read(channelMessagesProvider('c1').notifier).readAgain();
      },
      false,
    ),
  ]) {
    testWidgets('the line over the box ${said ? 'says so' : 'stays'}, and the '
        'words too, once their message is $what', (tester) async {
      final app = start();
      await open(tester, app, 'c1');
      await reply(tester);
      await type(tester, 'Yes, at six');
      await tester.runAsync(() => goes(tester, app));
      await settle(tester);
      expect(
        find.text('Replying to Robin'),
        said ? findsNothing : findsOneWidget,
      );
      expect(find.text(deleted), said ? findsOneWidget : findsNothing);
      check(words(tester)).equals('Yes, at six');
      await send(tester);
      check(server.posted).deepEquals([('Yes, at six', said ? null : 'root')]);
      expect(find.text(deleted), findsNothing);
      expect(find.text(alone), findsNothing);
      await end(tester, app);
    });
  }

  for (final (what, change, answers) in <(String, void Function(_Server), bool)>[
    ('is there', (_) {}, true),
    ('is further up than what was read', (server) => server.page = [], true),
    ('cannot be asked for', (server) => server.down = true, true),
    (
      'is gone',
      (server) => server
        ..page = []
        ..gone = true,
      false,
    ),
  ]) {
    testWidgets('the words answer the message they did, where that $what: $answers', (
      tester,
    ) async {
      var app = start();
      await open(tester, app, 'c1');
      await reply(tester);
      await type(tester, 'Yes, at six');
      await end(tester, app);

      change(server);
      app = start();
      await open(tester, app, 'c1');
      check(words(tester)).equals('Yes, at six');
      // The keyboard stays away until the box is touched.
      check(tester.widget<EditableText>(box()).focusNode.hasFocus).isFalse();
      expect(
        find.text('Replying to Robin'),
        answers ? findsOneWidget : findsNothing,
      );
      expect(find.text(deleted), answers ? findsNothing : findsOneWidget);
      server.down = false;
      await send(tester);
      check(server.posted).deepEquals([('Yes, at six', answers ? 'root' : null)]);
      await end(tester, app);
    });
  }

  // The server refuses an answer to a message that is gone.
  testWidgets('words sent while it is asked whether their message is there', (
    tester,
  ) async {
    var app = start();
    await open(tester, app, 'c1');
    await reply(tester);
    await type(tester, 'Yes, at six');
    await end(tester, app);

    final asked = server.asked = Completer<void>();
    server
      ..page = []
      ..gone = true;
    app = start();
    await open(tester, app, 'c1');
    expect(find.text('Replying to Robin'), findsOneWidget);
    await send(tester);
    check(words(tester)).isEmpty();
    expect(find.textContaining('Yes, at six'), findsOneWidget);
    check(server.posted).isEmpty();
    asked.complete();
    await settle(tester);
    check(server.posted).deepEquals([('Yes, at six', null)]);
    expect(find.text(alone), findsOneWidget);
    await tester.pump(const Duration(seconds: 12));
    await tester.pumpAndSettle();
    await end(tester, app);
  });

  testWidgets('a channel that is read-only for a while keeps its words', (
    tester,
  ) async {
    var app = start();
    await open(tester, app, 'c1');
    await type(tester, 'Low tide at six');
    await end(tester, app);

    // Its row in the list says so, as where the user comes from there.
    server.writable = false;
    app = start();
    await tester.runAsync(() => app.read(channelsListProvider.future));
    await open(tester, app, 'c1');
    expect(find.text('Read-only'), findsOneWidget);
    expect(find.byType(EditableText), findsNothing);
    await end(tester, app);

    server.writable = true;
    app = start();
    await open(tester, app, 'c1');
    check(words(tester)).equals('Low tide at six');
    await end(tester, app);
  });

  testWidgets('a message chosen to answer and nothing typed is not there again', (
    tester,
  ) async {
    var app = start();
    await open(tester, app, 'c1');
    await reply(tester);
    await end(tester, app);
    app = start();
    await open(tester, app, 'c1');
    await type(tester, 'Low tide');
    await end(tester, app);
    app = start();
    await open(tester, app, 'c1');
    check(words(tester)).equals('Low tide');
    expect(find.textContaining('Replying to'), findsNothing);
    await end(tester, app);
  });
}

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

  static Map<String, dynamic> _message(String channel) => {
    'id': 'root',
    'channel_id': channel,
    'user_id': 'u1',
    'content': 'When is low tide?',
    'created_at': 1,
    'user': {'id': 'u1', 'name': 'Robin'},
  };

  List<String> page = ['root'];
  bool gone = false;
  bool down = false;
  bool takes = true;
  bool deletes = true;
  bool writable = true;

  /// Answers whether a message is there only once this is complete.
  Completer<void>? asked;
  final posted = <(String, String?)>[];

  Never _fails([int? status]) => throw DioException(
    requestOptions: RequestOptions(),
    type: status == null
        ? DioExceptionType.connectionError
        : DioExceptionType.badResponse,
    response: status == null
        ? null
        : Response(requestOptions: RequestOptions(), statusCode: status),
  );

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async => (
    [
      for (final id in ['c1', 'c2']) await getChannel(id),
    ],
    true,
  );

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    Object? authSnapshot,
  }) async => {
    'id': channelId,
    'name': 'harbour-$channelId',
    'user_id': 'u1',
    'write_access': writable,
  };

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => down
      ? _fails()
      : [if (page.isNotEmpty && skip == 0) _message(channelId)];

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async {
    await asked?.future;
    return down
        ? _fails()
        : gone
        ? _fails(404)
        : _message(channelId);
  }

  @override
  Future<void> deleteChannelMessage(
    String channelId,
    String messageId,
  ) async {
    if (!deletes) _fails(403);
  }

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => [_message(channelId)];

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
    posted.add((content, replyToId));
    if (!takes) _fails(403);
    return {
      'id': 'm${posted.length}',
      'channel_id': channelId,
      'user_id': 'ash',
      'content': content,
      'created_at': 2,
    };
  }
}
