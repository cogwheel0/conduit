import 'dart:async';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageHeldByServerMetadataKey;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit/features/chat/widgets/enhanced_attachment.dart';
import 'package:conduit/features/chat/widgets/enhanced_image_attachment.dart';
import 'package:conduit/features/chat/widgets/user_message_bubble.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/skeleton_loader.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/services.dart' show MethodChannel, SystemChannels;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';

void main() {
  Widget buildHarness(
    ChatMessage message, {
    List<Override> overrides = const [],
  }) {
    return ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: UserMessageBubble(
              message: message,
              isUser: true,
              onDelete: () {},
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('shows the names of picked models and skills as plain text', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      buildHarness(
        ChatMessage(
          id: 'user-1',
          role: 'user',
          content: r'Ask <@M:tide|**Tide**> with <$sk1|Tidy>',
          timestamp: DateTime(2026, 12, 26),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(r'Ask @**Tide** with $Tidy'), findsOneWidget);
  });

  testWidgets('renders attached note cards from message files', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      id: 'user-1',
      role: 'user',
      content: '',
      timestamp: DateTime.utc(2026, 3, 28, 10),
      files: const [
        <String, dynamic>{
          'type': 'note',
          'id': 'note-1',
          'name': 'Sprint Plan',
        },
      ],
    );

    await tester.pumpWidget(buildHarness(message));
    await tester.pump();

    expect(find.text('Sprint Plan'), findsOneWidget);
    expect(find.byIcon(Icons.sticky_note_2_outlined), findsOneWidget);
  });

  testWidgets(
    'renders Hermes local file descriptors without backend or network access',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final api = _FakeAttachmentInfoApiService(
        onGetFileInfo: (_) => throw StateError('must not fetch local metadata'),
      );
      const filename = 'quarterly-research-notes-with-a-long-name.pdf';
      final message = ChatMessage(
        id: 'hermes-local-file-message',
        role: 'user',
        content: '',
        timestamp: DateTime.utc(2026, 7, 13, 10),
        files: const [
          <String, dynamic>{
            'type': 'file',
            'source': 'hermes_local',
            'id': 'local-opaque-1',
            'url': 'hermes-local:local-opaque-1',
            'name': filename,
            'filename': filename,
            'size': 2048,
            'content_type': 'application/pdf',
          },
        ],
      );

      await tester.pumpWidget(
        buildHarness(
          message,
          overrides: [apiServiceProvider.overrideWithValue(api)],
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('hermes-local-file-local-opaque-1')),
        findsOneWidget,
      );
      expect(find.text(filename), findsOneWidget);
      expect(find.text('2.0 KB'), findsOneWidget);
      expect(find.byType(EnhancedAttachment), findsNothing);
      expect(find.byType(EnhancedImageAttachment), findsNothing);
      expect(api.fileInfoCalls, 0);
      expect(api.fileContentCalls, 0);

      await tester.tap(find.text(filename));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(api.fileInfoCalls, 0);
      expect(api.fileContentCalls, 0);
    },
  );

  testWidgets('renders LibreChat documents by name without Open WebUI', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      id: 'librechat-file-message',
      role: 'user',
      content: '',
      timestamp: DateTime.utc(2026, 7, 13, 10),
      files: const [
        <String, dynamic>{
          'type': 'file',
          'url': '/uploads/user1/report.pdf',
          'name': 'report.pdf',
          'size': 4096,
          'content_type': 'application/pdf',
          'libreChatFileId': 'lc-file-1',
        },
        <String, dynamic>{
          'type': 'file',
          'url': '/uploads/user1/notes.txt',
          'name': 'notes.txt',
          'content_type': 'text/plain',
          'libreChatFileId': 'lc-file-2',
        },
      ],
    );

    await tester.pumpWidget(buildHarness(message));
    await tester.pump();

    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.text('Service unavailable'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a message the server holds says it waits, until its answer '
      'comes', (WidgetTester tester) async {
    // Open WebUI 0.13.4 holds a message sent while another reply in the chat
    // runs, and answers it under new ids once that reply ends.
    final held = ChatMessage(
      id: 'user-held',
      role: 'user',
      content: 'And the pantry?',
      timestamp: DateTime.utc(2026, 3, 28, 10),
      metadata: const {kMessageHeldByServerMetadataKey: true},
    );

    await tester.pumpWidget(buildHarness(held));
    await tester.pump();

    expect(find.byKey(const Key('user-message-held-caption')), findsOneWidget);
    expect(
      find.text('Waiting for the current reply to finish'),
      findsOneWidget,
    );

    final answered = ChatMessage(
      id: 'user-answered',
      role: 'user',
      content: 'And the pantry?',
      timestamp: DateTime.utc(2026, 3, 28, 10),
    );
    await tester.pumpWidget(buildHarness(answered));
    await tester.pump();

    expect(find.byKey(const Key('user-message-held-caption')), findsNothing);
    expect(find.text('Waiting for the current reply to finish'), findsNothing);
  });

  testWidgets('uses a tail-less borderless user bubble surface', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      id: 'user-2',
      role: 'user',
      content: 'Short user prompt',
      timestamp: DateTime.utc(2026, 3, 28, 10),
    );

    await tester.pumpWidget(buildHarness(message));
    await tester.pump();

    final bubble = tester.widget<Container>(
      find.byKey(const Key('user-message-bubble-surface')),
    );
    final decoration = bubble.decoration! as BoxDecoration;

    expect(
      bubble.padding,
      const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm + Spacing.xxs,
      ),
    );
    expect(
      decoration.borderRadius,
      const BorderRadius.all(Radius.circular(AppBorderRadius.chatBubble)),
    );
    expect(decoration.border, isNull);
  });

  testWidgets('wrapped user text uses longest-line width basis', (
    WidgetTester tester,
  ) async {
    const content =
        'This user message is long enough to wrap to another line in the bubble.';
    final message = ChatMessage(
      id: 'user-3',
      role: 'user',
      content: content,
      timestamp: DateTime.utc(2026, 3, 28, 10),
    );

    await tester.pumpWidget(buildHarness(message));
    await tester.pump();

    final textWidget = tester.widget<Text>(find.text(content));
    expect(textWidget.textWidthBasis, TextWidthBasis.longestLine);
  });

  testWidgets('failed Hermes inline edit reports the error to the user', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      id: 'hermes-edit-user',
      role: 'user',
      content: 'Original prompt',
      timestamp: DateTime.utc(2026, 7, 13, 10),
    );
    final assistant = ChatMessage(
      id: 'hermes-edit-assistant',
      role: 'assistant',
      content: 'Original answer',
      timestamp: DateTime.utc(2026, 7, 13, 10, 1),
    );
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_edit-session',
              title: 'Hermes edit',
              createdAt: DateTime.utc(2026, 7, 13, 10),
              updatedAt: DateTime.utc(2026, 7, 13, 10, 1),
              messages: <ChatMessage>[message, assistant],
              metadata: const <String, dynamic>{'backend': 'hermes'},
            ),
          ),
        );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: UserMessageBubble(
              message: message,
              isUser: true,
              onDelete: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final contextMenu = tester.widget<ConduitContextMenu>(
      find.byType(ConduitContextMenu),
    );
    await contextMenu.actions.first.onSelected();
    await tester.pump();
    await tester.enterText(find.byType(AdaptiveTextField), 'Edited prompt');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(
      find.text('Something went wrong. Please try again.'),
      findsOneWidget,
    );
  });

  testWidgets('files sent to Hermes show by name, not as server files', (
    WidgetTester tester,
  ) async {
    final api = _FakeAttachmentInfoApiService(
      onGetFileInfo: (_) => throw StateError('must not fetch Hermes files'),
    );
    final message = ChatMessage(
      id: 'hermes-desktop-file-message',
      role: 'user',
      content: 'Summarize these.',
      timestamp: DateTime.utc(2026, 7, 13, 10),
      // The ids of files staged on the device, which no server knows.
      attachmentIds: const ['local-opaque-1', 'local-opaque-2'],
      files: const [
        <String, dynamic>{
          'type': 'file',
          'source': 'hermes_desktop_file',
          'name': 'field-report.pdf',
          'content_type': 'application/pdf',
        },
        <String, dynamic>{
          'type': 'file',
          'source': 'hermes_responses_file',
          'name': 'field-notes.pdf',
          'content_type': 'application/pdf',
        },
      ],
    );

    await tester.pumpWidget(
      buildHarness(
        message,
        overrides: [apiServiceProvider.overrideWithValue(api)],
      ),
    );
    await tester.pump();

    expect(find.text('field-report.pdf'), findsOneWidget);
    expect(find.text('field-notes.pdf'), findsOneWidget);
    expect(find.byType(EnhancedAttachment), findsNothing);
    expect(api.fileInfoCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a document sent to a Direct model shows its name and size, asks '
      'no server and is no button', (tester) async {
    final semantics = tester.ensureSemantics();
    final api = _FakeAttachmentInfoApiService(
      onGetFileInfo: (_) => throw StateError('no server has it'),
    );
    await tester.pumpWidget(
      buildHarness(
        ChatMessage(
          id: 'sent-document',
          role: 'user',
          content: 'When is low tide?',
          timestamp: DateTime.utc(2026, 7, 13, 10),
          attachmentIds: const ['direct-local:tides-1'],
          files: const [
            {
              'type': 'file',
              'source': 'direct_local',
              'url': 'direct-local:tides-1',
              'name': 'tides.txt',
              'size': 2048,
            },
          ],
        ),
        overrides: [apiServiceProvider.overrideWithValue(api)],
      ),
    );
    await tester.pump();

    expect(find.text('tides.txt'), findsOneWidget);
    expect(find.textContaining('2'), findsOneWidget);
    expect(api.fileInfoCalls, 0);
    final row = tester.getSemantics(
      find.bySemanticsLabel(RegExp(r'^tides\.txt, Document, ')),
    );
    expect(row, isNot(isSemantics(isButton: true)));
    semantics.dispose();
  });

  testWidgets('a document of the device known by its id alone asks no server '
      'and is no button', (tester) async {
    final semantics = tester.ensureSemantics();
    final api = _FakeAttachmentInfoApiService(
      onGetFileInfo: (_) => throw StateError('no server has it'),
    );
    await tester.pumpWidget(
      buildHarness(
        ChatMessage(
          id: 'sent-document',
          role: 'user',
          content: 'When is low tide?',
          timestamp: DateTime.utc(2026, 7, 13, 10),
          attachmentIds: const ['direct-local:tides-1'],
        ),
        overrides: [apiServiceProvider.overrideWithValue(api)],
      ),
    );
    await tester.pump();

    expect(api.fileInfoCalls, 0);
    expect(
      tester.getSemantics(find.bySemanticsLabel('Document')),
      isNot(isSemantics(isButton: true)),
    );
    semantics.dispose();
  });

  testWidgets('an uploaded file shows the name the message knows until the '
      'server answers, and when it cannot', (tester) async {
    // The tap's haptic is answered at once.
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    for (final answers in [true, false]) {
      final info = Completer<Map<String, dynamic>>();
      final api = _FakeAttachmentInfoApiService(
        onGetFileInfo: (_) => info.future,
      );
      await tester.pumpWidget(
        buildHarness(
          ChatMessage(
            id: 'uploaded-$answers',
            role: 'user',
            content: 'When is low tide?',
            timestamp: DateTime.utc(2026, 7, 13, 10),
            files: [
              {'type': 'file', 'url': 'file-$answers', 'name': 'tides.txt'},
            ],
          ),
          overrides: [apiServiceProvider.overrideWithValue(api)],
        ),
      );
      expect(find.text('tides.txt'), findsOneWidget);
      expect(find.byType(SkeletonLoader), findsNothing);
      expect(find.textContaining('2.0 KB'), findsNothing);

      answers
          ? info.complete({
              'filename': 'tides.txt',
              'meta': {'size': 2048},
            })
          : null;
      await tester.pump();
      // Nor when it can't be opened, with room for why at large text.
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      if (!answers) {
        await tester.tap(find.text('tides.txt'));
        await tester.pumpAndSettle();
        info.completeError(StateError('gone'));
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      expect(find.text('tides.txt'), findsOneWidget);
      expect(
        find.textContaining('2.0 KB'),
        answers ? findsOneWidget : findsNothing,
      );
      expect(
        find.text('This file could not be loaded.'),
        answers ? findsNothing : findsOneWidget,
      );
    }
  });

  testWidgets('a web page asks no server and opens its address, and only on '
      'the web', (tester) async {
    final launched = <Object?>[];
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'launch') launched.add((call.arguments as Map)['url']);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    for (final url in ['https://tides.example/low', 'intent://tides.example']) {
      final api = _FakeAttachmentInfoApiService(
        onGetFileInfo: (_) => throw StateError('no file'),
      );
      await tester.pumpWidget(
        buildHarness(
          ChatMessage(
            id: 'page-$url',
            role: 'user',
            content: 'When is low tide?',
            timestamp: DateTime.utc(2026, 7, 13, 10),
            files: [
              {
                'type': 'text',
                'name': url,
                'url': url,
                'file': {
                  'meta': {'name': 'Tide tables', 'source': url},
                },
              },
            ],
          ),
          overrides: [apiServiceProvider.overrideWithValue(api)],
        ),
      );
      await tester.tap(find.text('Tide tables'));
      await tester.pump();
      expect(api.fileInfoCalls + api.fileContentCalls, 0);
    }
    expect(launched, ['https://tides.example/low']);
  });

  testWidgets('a video whose name does not say so keeps its place until the '
      'server answers', (tester) async {
    for (final declared in <Map<String, dynamic>>[
      {'content_type': 'video/mp4'},
      {
        'file': {
          'meta': {'content_type': 'video/mp4'},
        },
      },
    ]) {
      await tester.pumpWidget(
        buildHarness(
          ChatMessage(
            id: 'video-${declared.keys.single}',
            role: 'user',
            content: 'Look',
            timestamp: DateTime.utc(2026, 7, 13, 10),
            files: [
              {'type': 'file', 'url': 'file-1', 'name': 'render', ...declared},
            ],
          ),
          overrides: [
            apiServiceProvider.overrideWithValue(
              _FakeAttachmentInfoApiService(
                onGetFileInfo: (_) =>
                    Completer<Map<String, dynamic>>().future,
              ),
            ),
          ],
        ),
      );
      expect(find.byType(SkeletonLoader), findsOneWidget);
      expect(find.text('render'), findsNothing);
    }
  });

  testWidgets('legacy non-image attachment ids stay on generic file cards', (
    WidgetTester tester,
  ) async {
    final infoCompleter = Completer<Map<String, dynamic>>();
    final api = _FakeAttachmentInfoApiService(
      onGetFileInfo: (_) => infoCompleter.future,
    );
    final message = ChatMessage(
      id: 'user-file-1',
      role: 'user',
      content: '',
      timestamp: DateTime.utc(2026, 3, 28, 10),
      attachmentIds: const ['legacy-file-id'],
    );

    await tester.pumpWidget(
      buildHarness(
        message,
        overrides: [apiServiceProvider.overrideWithValue(api)],
      ),
    );

    expect(find.byType(EnhancedAttachment), findsOneWidget);
    expect(find.byType(EnhancedImageAttachment), findsNothing);
    expect(find.byType(SkeletonLoader), findsOneWidget);

    infoCompleter.complete({
      'filename': 'brief.pdf',
      'content_type': 'application/pdf',
      'size': 1024,
    });
    await tester.pump();

    expect(find.text('brief.pdf'), findsOneWidget);
    expect(find.byType(EnhancedImageAttachment), findsNothing);
  });

  // A library item never decides whether a message's uploads show from its
  // files or from its attachment ids: it is drawn beside whichever does.
  // Each message is what the app holds: Open WebUI's history parsed (a
  // `file_id` entry with no type is an attachment id only), or the
  // message Conduit shows while its own send is on the way.
  final libraryBeside = <String, (ChatMessage, int, int)>{
    'a legacy file id beside a canvas': (
      ChatMessage(
        id: 'legacy-and-canvas',
        role: 'user',
        content: '',
        timestamp: DateTime.utc(2026, 12, 21, 10),
        attachmentIds: const ['legacy-1'],
        files: const [
          <String, dynamic>{
            'id': 'cv-1',
            'type': 'canvas',
            'name': 'Tide chart sketch',
            'status': 'processed',
          },
        ],
      ),
      1,
      0,
    ),
    'an upload beside a knowledge base, while it sends': (
      ChatMessage(
        id: 'upload-and-collection',
        role: 'user',
        content: 'compare',
        timestamp: DateTime.utc(2026, 12, 21, 10),
        attachmentIds: const ['upload-1'],
        files: const [
          <String, dynamic>{
            'type': 'collection',
            'id': 'kb-1',
            'name': 'Tide chart sketch',
          },
        ],
      ),
      1,
      0,
    ),
    'an image and a file beside a canvas': (
      ChatMessage(
        id: 'mixed',
        role: 'user',
        content: '',
        timestamp: DateTime.utc(2026, 12, 21, 10),
        attachmentIds: const ['legacy-1', 'img-1', 'doc-1'],
        files: const [
          <String, dynamic>{'type': 'image', 'url': 'img-1'},
          <String, dynamic>{
            'id': 'cv-1',
            'type': 'canvas',
            'name': 'Tide chart sketch',
            'status': 'processed',
          },
          <String, dynamic>{
            'type': 'file',
            'id': 'doc-1',
            'url': 'doc-1',
            'name': 'ferry.pdf',
          },
        ],
      ),
      1,
      1,
    ),
  };
  for (final MapEntry(key: label, value: (message, files, images))
      in libraryBeside.entries) {
    testWidgets('$label: both show', (WidgetTester tester) async {
      final api = _FakeAttachmentInfoApiService(
        onGetFileInfo: (_) => Completer<Map<String, dynamic>>().future,
      );
      await tester.pumpWidget(
        buildHarness(
          message,
          overrides: [apiServiceProvider.overrideWithValue(api)],
        ),
      );

      expect(find.text('Tide chart sketch'), findsOneWidget);
      expect(find.byType(EnhancedAttachment), findsNWidgets(files));
      expect(find.byType(EnhancedImageAttachment), findsNWidgets(images));
      expect(tester.takeException(), isNull);
    });
  }

  for (final attachmentCount in <int>[2, 3]) {
    testWidgets(
      'renders $attachmentCount uploaded attachments without a type error',
      (WidgetTester tester) async {
        final message = ChatMessage(
          id: 'user-images-$attachmentCount',
          role: 'user',
          content: "what's this",
          timestamp: DateTime.utc(2026, 7, 3, 19, 29),
          attachmentIds: List<String>.generate(
            attachmentCount,
            (index) => 'image-${index + 1}',
          ),
        );

        await tester.pumpWidget(buildHarness(message));

        expect(tester.takeException(), isNull);
        expect(find.byType(EnhancedAttachment), findsNWidgets(attachmentCount));
      },
    );
  }
}

class _FakeAttachmentInfoApiService extends ApiService {
  _FakeAttachmentInfoApiService({required this.onGetFileInfo})
    : super(
        serverConfig: const ServerConfig(
          id: 'test-server',
          name: 'Test Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final Future<Map<String, dynamic>> Function(String fileId) onGetFileInfo;
  int fileInfoCalls = 0;
  int fileContentCalls = 0;

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) {
    fileInfoCalls++;
    return onGetFileInfo(fileId);
  }

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    fileContentCalls++;
    throw StateError('must not download local descriptor bytes');
  }
}
