import 'dart:async';
import 'dart:convert' show base64Decode;
import 'dart:io' show Directory;

import 'package:conduit/features/channels/widgets/channel_app_content.dart';
import 'package:conduit/features/channels/widgets/channel_message_content.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/services/message_link_opener.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/enhanced_image_attachment.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatLink;
import 'package:conduit_core/models/channel_app.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart'
    show CancelToken, DioException, RequestOptions, Response;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

const _shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');
const _link = '[summary.pdf](/api/v1/files/f-42/content)';

class _InactiveTts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

/// Opens a shared chat only once [opening] says so.
class _HeldShare extends ConversationSelection {
  final opening = Completer<SharedLinkOpening>();
  final asked = <String>[];

  @override
  Future<SharedLinkOpening> selectLink(ChatLink link) {
    asked.add('${link.url}');
    return opening.future;
  }

  @override
  void cancelShared() {
    if (!opening.isCompleted) opening.complete(SharedLinkOpening.canceled);
  }
}

class _Storage extends Fake implements OptimizedStorageService {}

class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation initial;

  @override
  Conversation? build() => initial;
}

/// A one-pixel PNG.
const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9'
    'awAAAABJRU5ErkJggg==';

class _Api extends ApiService {
  _Api({this.info = const {}, this.content = 'JVBERi0='})
    : super(
        serverConfig: const ServerConfig(
          id: 'account',
          name: 'files',
          url: 'https://owui.example.test',
        ),
        workerManager: WorkerManager(),
      );

  /// What the file's record says beside its id and stored name.
  final Map<String, dynamic> info;
  final String content;
  final reads = <String>[];
  void Function()? duringRead;

  /// Runs as the file's record is answered.
  void Function()? afterInfo;

  /// The status every read of a file, a channel or its message is refused
  /// with.
  int? refusal;

  /// Whether the first read of a channel or its message waits for
  /// [firstRead], made by that read: a completer of the test's own zone does
  /// nothing in [WidgetTester.runAsync].
  bool holdsFirstRead = false;
  late final firstRead = Completer<void>();

  Future<Map<String, dynamic>> _channelRead(String what) async {
    reads.add(what);
    duringRead?.call();
    if (holdsFirstRead && reads.length == 1) await firstRead.future;
    _refuse();
    return {'id': what};
  }

  void _refuse() {
    if (refusal case final status?) {
      final request = RequestOptions(path: '/api/v1');
      throw DioException.badResponse(
        statusCode: status,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: status),
      );
    }
  }

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => _channelRead('channel $channelId');

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async => _channelRead('message $channelId $messageId');

  /// Replaced by a rebuild: it sends nothing more.
  bool closed = false;

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    reads.add('info $fileId');
    afterInfo?.call();
    _refuse();
    return {'id': fileId, 'filename': 'tide-table.pdf', ...info};
  }

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    if (closed) throw StateError('the client is closed');
    reads.add('content $fileId');
    expect(authSnapshot, isNotNull);
    duringRead?.call();
    return content;
  }
}

final _session = NotifierProvider<_Session, Object>(_Session.new);

class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  /// Another account signs in.
  void change() => state = Object();
}

void main() {
  late Directory temp;
  late List<String> shared;
  late Completer<void> sharing;
  late ProviderContainer container;
  late _Api client;

  /// Whether the server takes the account's session; the token is kept.
  late bool sessionTaken;

  setUp(() {
    // Another file's router, closed since, can still be attached.
    NavigationService.detachRouter();
    sessionTaken = true;
    temp = Directory.systemTemp.createTempSync('linked-file-test');
    shared = [];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathChannel, (_) async => temp.path);
    messenger.setMockMethodCallHandler(_shareChannel, (call) async {
      final paths = (call.arguments as Map)['paths'] as List;
      shared.addAll(paths.map((path) => '$path'.split('/').last));
      sharing.complete();
      return 'shared';
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathChannel, null);
    messenger.setMockMethodCallHandler(_shareChannel, null);
    temp.deleteSync(recursive: true);
  });

  Future<void> pumpPage(
    WidgetTester tester,
    _Api api,
    Widget child, {
    _HeldShare? share,
  }) async {
    client = api;
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) async => api.serverConfig),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        isAuthenticatedProvider2.overrideWithValue(sessionTaken),
        isAuthLoadingProvider2.overrideWithValue(false),
        authTokenProvider3.overrideWithValue('token'),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
        openWebUiAccountsProvider.overrideWith(
          (ref) async => [
            for (final (id, url) in [
              ('account', 'https://public.example.test/chat'),
              ('another', 'https://other.example.test'),
            ])
              OpenWebUiAccountEntry(
                account: OpenWebUiAccount(id: id, serverId: 'server-$id'),
                server: OpenWebUiServer(
                  id: 'server-$id',
                  name: id,
                  endpoints: [OpenWebUiEndpoint(id: 'route', url: url)],
                ),
                summary: const OpenWebUiAccountSummary(),
                isActive: id == 'account',
                hasSession: true,
              ),
          ],
        ),
        if (share != null)
          conversationSelectionProvider.overrideWith(() => share),
        textToSpeechControllerProvider.overrideWith(_InactiveTts.new),
        streamingHapticsEnabledProvider.overrideWithValue(false),
        appSettingsProvider.overrideWith(_Settings.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        reviewerModeProvider.overrideWithValue(false),
        activeConversationProvider.overrideWith(
          () => _Active(
            withChatStorageProvenance(
              Conversation(
                id: 'tides',
                title: 'Tides',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
              ),
              ChatStorageKind.openWebUi,
            ),
          ),
        ),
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
          home: Scaffold(body: SingleChildScrollView(child: child)),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
  }

  /// Opens [url] as a tap does, to the end: the file is shared, its viewer
  /// is open, or nothing comes of it.
  Future<void> openLink(
    WidgetTester tester,
    _Api api, {
    String? url,
    Future<void> Function(Future<void> Function(String url) tap)? afterTap,
    _HeldShare Function()? share,
  }) async {
    late BuildContext context;
    late WidgetRef ref;
    await pumpPage(
      tester,
      api,
      Consumer(
        builder: (c, r, _) {
          context = c;
          ref = r;
          return const SizedBox(width: 10, height: 10);
        },
      ),
      share: share?.call(),
    );
    await tester.runAsync(() async {
      sharing = Completer<void>();
      Future<void> tap(String url) =>
          openMessageLink(context, ref, url, scope: 'test');
      final opening = tap(url ?? '/api/v1/files/f-42/content');
      await afterTap?.call(tap);
      await opening;
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// Taps the link in [child] and waits for its file to be shared.
  Future<void> tapToShare(WidgetTester tester, _Api api, Widget child) async {
    await pumpPage(tester, api, child);
    TapGestureRecognizer? recognizer;
    for (final text in tester.widgetList<RichText>(find.byType(RichText))) {
      text.text.visitChildren((span) {
        if (span is TextSpan &&
            span.text == 'summary.pdf' &&
            span.recognizer is TapGestureRecognizer) {
          recognizer = span.recognizer! as TapGestureRecognizer;
        }
        return true;
      });
    }
    await tester.runAsync(() {
      sharing = Completer<void>();
      recognizer!.onTap!();
      return sharing.future;
    });
  }

  testWidgets('a file link in an answer is shared', (tester) async {
    final api = _Api();
    await tapToShare(
      tester,
      api,
      AssistantMessageWidget(
        message: ChatMessage(
          id: 'answer',
          role: 'assistant',
          content: _link,
          timestamp: DateTime.utc(2026),
          model: 'model-1',
          metadata: const {'responseDone': true},
        ),
        animateOnMount: false,
      ),
    );
    expect(api.reads, ['info f-42', 'content f-42']);
    expect(shared, ['tide-table.pdf']);
  });

  testWidgets('a file link in a channel message is shared', (tester) async {
    await tapToShare(
      tester,
      _Api(),
      const ChannelMessageContent(content: _link),
    );
    expect(shared, ['tide-table.pdf']);
  });

  testWidgets('a file is shared under the name the server shows', (
    tester,
  ) async {
    await openLink(
      tester,
      _Api(
        info: {
          'meta': {'name': 'Tide Table.pdf'},
        },
      ),
    );
    expect(shared, ['Tide Table.pdf']);
  });

  for (final (url, reads) in [
    ('https://public.example.test/chat/api/v1/files/f-42', true),
    ('https://public.example.test/api/v1/files/f-42', false),
    ('https://other.example.test/api/v1/files/f-42', false),
  ]) {
    testWidgets('$url is ${reads ? '' : 'not '}the account\'s file', (
      tester,
    ) async {
      final api = _Api();
      await openLink(tester, api, url: url);
      expect(api.reads, reads ? ['info f-42', 'content f-42'] : isEmpty);
    });
  }

  for (final path in ['/c/chat-1', '/s/share-1']) {
    testWidgets('$path is a chat on the account\'s own server', (tester) async {
      final share = _HeldShare()..opening.complete(SharedLinkOpening.canceled);
      await openLink(tester, _Api(), url: path, share: () => share);
      expect(share.asked, ['https://owui.example.test$path']);
    });
  }

  testWidgets('an image with no stored type opens in the viewer, and closes '
      'when another account signs in', (tester) async {
    final api = _Api(
      info: {
        'filename': 'chart.png',
        'meta': {'content_type': null},
      },
      content: _png,
    );
    await openLink(tester, api);
    // Read once, with the tap's credentials; the viewer reads nothing.
    expect(api.reads, ['info f-42', 'content f-42']);
    expect(shared, isEmpty);
    final viewer = find.byType(FullScreenImageViewer);
    expect(viewer, findsOneWidget);
    final shown = tester
        .widget<Image>(
          find.descendant(of: viewer, matching: find.byType(Image)),
        )
        .image;
    final source = shown is ResizeImage ? shown.imageProvider : shown;
    expect((source as MemoryImage).bytes, base64Decode(_png));

    container.read(_session.notifier).change();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(viewer, findsNothing);
  });

  testWidgets('a file that is gone says that it could not be opened', (
    tester,
  ) async {
    await openLink(tester, _Api()..refusal = 404);
    expect(shared, isEmpty);
    expect(find.text("The file couldn't be opened."), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('a file is read through the client rebuilt since its record '
      'was', (tester) async {
    final (api, rebuilt) = (_Api(), _Api());
    api.afterInfo = () {
      api.closed = true;
      client = rebuilt;
      container.invalidate(apiServiceProvider);
    };
    await openLink(tester, api);
    expect(rebuilt.reads, ['content f-42']);
    expect(shared, ['tide-table.pdf']);
  });

  for (final (name, info) in [
    ('file', const <String, dynamic>{}),
    ('image', const <String, dynamic>{'filename': 'chart.png'}),
  ]) {
    testWidgets('a linked $name read while the account changed is not shown', (
      tester,
    ) async {
      final api = _Api(info: info, content: _png);
      api.duringRead = () => container.read(_session.notifier).change();
      await openLink(tester, api);
      expect(api.reads, ['info f-42', 'content f-42']);
      expect(shared, isEmpty);
      expect(find.byType(FullScreenImageViewer), findsNothing);
    });
  }

  group('a channel link', () {
    late GoRouter router;

    setUp(() {
      router = GoRouter(
        initialLocation: '/chat',
        routes: [
          GoRoute(path: '/chat', builder: (_, _) => const SizedBox()),
          GoRoute(path: '/channel/:id', builder: (_, _) => const SizedBox()),
        ],
      );
      NavigationService.attachRouter(router);
      addTearDown(router.dispose);
      addTearDown(NavigationService.detachRouter);
    });

    /// The channel and thread the app was sent to; null when it stayed.
    (String, String?)? opened() {
      final uri = router.routeInformationProvider.value.uri;
      return uri.pathSegments.firstOrNull == 'channel'
          ? (uri.pathSegments.last, uri.queryParameters['thread'])
          : null;
    }

    for (final (url, read, target) in [
      ('/channels/c-1', 'channel c-1', ('c-1', null)),
      (
        'https://public.example.test/chat/channels/c-1?thread=m-7&message=m-9',
        'message c-1 m-7',
        ('c-1', 'm-7'),
      ),
      ('https://other.example.test/channels/c-1', null, null),
    ]) {
      testWidgets('$url opens ${target ?? 'nothing here'}', (tester) async {
        final api = _Api();
        await openLink(tester, api, url: url);
        expect(api.reads, [?read]);
        expect(opened(), target);
      });
    }

    testWidgets('to a thread that is gone says so and stays', (tester) async {
      await openLink(
        tester,
        _Api()..refusal = 404,
        url: '/channels/c-1?thread=m-7',
      );
      expect(opened(), isNull);
      expect(
        find.text("This channel or message isn't available to you."),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('read while the account changed opens and says nothing', (
      tester,
    ) async {
      final api = _Api()..refusal = 404;
      api.duringRead = () => container.read(_session.notifier).change();
      await openLink(tester, api, url: '/channels/c-1');
      expect(api.reads, ['channel c-1']);
      expect(opened(), isNull);
      expect(
        find.text("This channel or message isn't available to you."),
        findsNothing,
      );
    });

    testWidgets('of a session refused but kept opens without asking, but not '
        'once another account is in charge', (tester) async {
      sessionTaken = false;
      final api = _Api();
      // The core answers at once here; the account changes before that is
      // taken.
      await openLink(
        tester,
        api,
        url: '/channels/c-1',
        afterTap: (_) async => container.read(_session.notifier).change(),
      );
      expect(opened(), isNull);
      await openLink(tester, api, url: '/channels/c-1');
      expect(opened(), ('c-1', null));
      expect(api.reads, isEmpty);
    });

    for (final (refusal, later, reads, target) in [
      (null, '/channels/c-1?thread=m-8', ['message c-1 m-8'], ('c-1', 'm-8')),
      (404, '/channels/c-1?thread=m-8', ['message c-1 m-8'], ('c-1', 'm-8')),
      (null, 'https://other.example.test/page', <String>[], null),
      (404, 'https://other.example.test/page', <String>[], null),
    ]) {
      testWidgets('${refusal == null ? 'read' : 'refused'} after $later was '
          'tapped changes nothing any more', (tester) async {
        final api = _Api()..holdsFirstRead = true;
        await openLink(
          tester,
          api,
          url: '/channels/c-1?thread=m-7',
          afterTap: (tap) async {
            await tap(later);
            api
              ..refusal = refusal
              ..firstRead.complete();
          },
        );
        expect(api.reads, ['message c-1 m-7', ...reads]);
        expect(opened(), target);
        expect(
          find.text("This channel or message isn't available to you."),
          findsNothing,
        );
      });
    }

    for (final chat in ['s/share-1', 'c/chat-1']) {
      testWidgets('tapped while the chat of /$chat is being opened is what '
          'opens', (tester) async {
        final api = _Api()..holdsFirstRead = true;
        late _HeldShare share;
        await openLink(
          tester,
          api,
          url: 'https://public.example.test/chat/$chat',
          share: () => share = _HeldShare(),
          afterTap: (tap) async {
            final channel = tap('/channels/c-1');
            // The shared chat's answer comes before the channel's.
            if (!share.opening.isCompleted) {
              share.opening.complete(SharedLinkOpening.opened);
            }
            await share.opening.future;
            api.firstRead.complete();
            await channel;
          },
        );
        expect(await share.opening.future, SharedLinkOpening.canceled);
        expect(opened(), ('c-1', null));
      });
    }

    testWidgets("opens from an app card's title and its button", (
      tester,
    ) async {
      await pumpPage(
        tester,
        _Api(),
        const ChannelAppReplyBody(
          stateScopeId: 'card',
          reply: AppChannelReply(
            embeds: [AppEmbed(title: 'Plot B4', url: '/channels/c-1')],
            actions: [
              AppAction(label: 'Discuss', url: '/channels/c-1?thread=m-7'),
            ],
          ),
        ),
      );
      for (final (label, target) in [
        ('Plot B4', ('c-1', null)),
        ('Discuss', ('c-1', 'm-7')),
      ]) {
        await tester.tap(find.text(label));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(opened(), target);
      }
    });
  });
}
