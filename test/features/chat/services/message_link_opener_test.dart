import 'dart:io' show Directory;

import 'package:conduit/features/channels/widgets/channel_message_content.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/enhanced_image_attachment.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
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

class _Api extends ApiService {
  _Api({this.contentType = 'application/pdf'})
    : super(
        serverConfig: const ServerConfig(
          id: 'files',
          name: 'files',
          url: 'https://owui.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final String contentType;
  final reads = <String>[];
  void Function()? duringRead;

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    reads.add('info $fileId');
    return {
      'id': fileId,
      'filename': 'tide-table.pdf',
      'meta': {'content_type': contentType},
    };
  }

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    reads.add('content $fileId');
    duringRead?.call();
    return 'JVBERi0='; // %PDF-
  }
}

final _liveApi = NotifierProvider<_LiveApi, ApiService?>(_LiveApi.new);

class _LiveApi extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  void use(ApiService? api) => state = api;
}

void main() {
  late List<String> shared;
  late ProviderContainer container;

  setUp(() {
    shared = [];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathChannel, (_) async {
      return Directory.systemTemp.createTempSync('linked-file-test').path;
    });
    messenger.setMockMethodCallHandler(_shareChannel, (call) async {
      final paths = (call.arguments as Map)['paths'] as List;
      shared.addAll(paths.map((path) => '$path'.split('/').last));
      return 'shared';
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_pathChannel, null);
      messenger.setMockMethodCallHandler(_shareChannel, null);
    });
  });

  Future<void> tapLink(
    WidgetTester tester,
    _Api api,
    Widget child, {
    ChatStorageKind storage = ChatStorageKind.openWebUi,
  }) async {
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => ref.watch(_liveApi)),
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
              storage,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(_liveApi.notifier).use(api);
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
    recognizer!.onTap!();
    // Writing the file and decoding it off the isolate take real time.
    for (var i = 0; i < 100 && shared.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Widget answer({String model = 'model-1'}) => AssistantMessageWidget(
    message: ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: _link,
      timestamp: DateTime.utc(2026),
      model: model,
      metadata: const {'responseDone': true},
    ),
    animateOnMount: false,
  );

  testWidgets('a file link in an answer is shared under its own name', (
    tester,
  ) async {
    final api = _Api();
    await tapLink(tester, api, answer());
    expect(api.reads, ['info f-42', 'content f-42']);
    expect(shared, ['tide-table.pdf']);
  });

  testWidgets('a file link in a channel message is shared', (tester) async {
    final api = _Api();
    await tapLink(tester, api, const ChannelMessageContent(content: _link));
    expect(shared, ['tide-table.pdf']);
  });

  testWidgets('a link to an image opens the viewer', (tester) async {
    await tapLink(tester, _Api(contentType: 'image/png'), answer());
    expect(find.byType(FullScreenImageViewer), findsOneWidget);
    expect(shared, isEmpty);
  });

  testWidgets('a file read while the account changed is not shared', (
    tester,
  ) async {
    final api = _Api();
    api.duringRead = () => container.read(_liveApi.notifier).use(null);
    await tapLink(tester, api, answer());
    expect(api.reads, ['info f-42', 'content f-42']);
    expect(shared, isEmpty);
  });

  for (final (name, storage, model) in [
    ('LibreChat', ChatStorageKind.libreChat, 'model-1'),
    ('Direct', ChatStorageKind.directLocal, 'model-1'),
    (
      'Direct, kept by the account',
      ChatStorageKind.openWebUi,
      DirectModelId.encode('profile', 'model-1'),
    ),
  ]) {
    testWidgets('a file link in a $name reply reads nothing', (tester) async {
      final api = _Api();
      await tapLink(tester, api, answer(model: model), storage: storage);
      expect(api.reads, isEmpty);
    });
  }
}
