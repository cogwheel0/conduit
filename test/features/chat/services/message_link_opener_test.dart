import 'dart:async';
import 'dart:convert' show base64Decode;
import 'dart:io' show Directory;

import 'package:conduit/features/channels/widgets/channel_message_content.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/services/message_link_opener.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/enhanced_image_attachment.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');
const _link = '[summary.pdf](/api/v1/files/f-42/content)';

class _InactiveTts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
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

  setUp(() {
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

  Future<void> pumpPage(WidgetTester tester, _Api api, Widget child) async {
    client = api;
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) async => api.serverConfig),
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
  Future<void> openLink(WidgetTester tester, _Api api, {String? url}) async {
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
    );
    await tester.runAsync(() {
      sharing = Completer<void>();
      return openMessageLink(
        context,
        ref,
        url ?? '/api/v1/files/f-42/content',
        scope: 'test',
      );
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
}
