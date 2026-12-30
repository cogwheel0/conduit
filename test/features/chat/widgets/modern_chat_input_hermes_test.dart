import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart'
    show composerRedirectOfferedProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  test('Hermes overflow follows local attachment availability', () {
    expect(
      shouldShowComposerOverflowButton(
        isHermesComposer: true,
        isDirectComposer: false,
        directSupportsImages: true,
      ),
      isFalse,
    );
    expect(
      shouldShowComposerOverflowButton(
        isHermesComposer: true,
        isDirectComposer: false,
        directSupportsImages: false,
        hermesHasLocalAttachmentActions: true,
      ),
      isTrue,
    );
  });

  test('a draft that can be kept as a note shows + on any backend', () {
    // Save as Note lives only in the + panel.
    for (final (hermes, direct, libreChat) in [
      (true, false, false),
      (false, true, false),
      (false, false, true),
    ]) {
      expect(
        shouldShowComposerOverflowButton(
          isHermesComposer: hermes,
          isDirectComposer: direct,
          directSupportsImages: false,
          isLibreChatComposer: libreChat,
          draftNoteAvailable: true,
        ),
        isTrue,
        reason: 'hermes: $hermes, direct: $direct, libreChat: $libreChat',
      );
    }
  });

  test('LibreChat overflow follows its uploads and tools', () {
    expect(
      shouldShowComposerOverflowButton(
        isHermesComposer: false,
        isDirectComposer: false,
        directSupportsImages: true,
        isLibreChatComposer: true,
      ),
      isFalse,
    );
    expect(
      shouldShowComposerOverflowButton(
        isHermesComposer: false,
        isDirectComposer: false,
        directSupportsImages: false,
        isLibreChatComposer: true,
        libreChatHasOverflowActions: true,
      ),
      isTrue,
    );
  });

  testWidgets('Hermes image capability reveals only local attachment actions', (
    tester,
  ) async {
    var photoCalls = 0;

    await _pumpComposer(
      tester,
      capabilities: const HermesCapabilities(inputImages: true),
      onFileAttachment: () {},
      onImageAttachment: () => photoCalls++,
      onCameraCapture: () {},
      onServerFileAttachment: () {},
      onWebAttachment: () {},
    );

    final textField = tester.widget<TextField>(find.byType(TextField));
    expect(textField.contentInsertionConfiguration, isNotNull);
    expect(find.byIcon(Icons.add), findsOneWidget);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    final sheet = tester.widget<ComposerAttachmentKeyboard>(
      find.byType(ComposerAttachmentKeyboard),
    );
    expect(sheet.localAttachmentsOnly, isTrue);
    expect(find.text('Files'), findsOneWidget);
    expect(find.text('Photos'), findsOneWidget);
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Server Files'), findsNothing);
    expect(find.text('Web Page'), findsNothing);
    expect(find.text('Tools'), findsNothing);

    await tester.tap(find.text('Photos'));
    await tester.pumpAndSettle();
    expect(photoCalls, 1);
  });

  testWidgets('a Hermes draft without attachments reaches Save as Note '
      'through +', (tester) async {
    await _pumpComposer(
      tester,
      capabilities: const HermesCapabilities(),
      notesEnabled: true,
    );
    // Nothing to attach and no draft: no +.
    expect(find.byIcon(Icons.add), findsNothing);

    await tester.enterText(find.byType(TextField), 'Paper lantern');
    await tester.pump();
    await tester.pump();
    expect(find.byIcon(Icons.add), findsOneWidget);
    // With nothing to attach, the button names what it offers.
    final handle = tester.ensureSemantics();
    expect(find.bySemanticsLabel('Save as Note'), findsOneWidget);
    expect(find.bySemanticsLabel('Add Attachment'), findsNothing);
    handle.dispose();

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('composer-save-draft-as-note'));
    expect(
      find.descendant(of: row, matching: find.text('Save as Note')),
      findsOneWidget,
    );
  });

  testWidgets('Hermes images fail closed when capability is absent', (
    tester,
  ) async {
    await _pumpComposer(
      tester,
      capabilities: const HermesCapabilities(),
      onImageAttachment: () {},
      onCameraCapture: () {},
    );

    final textField = tester.widget<TextField>(find.byType(TextField));
    expect(textField.contentInsertionConfiguration, isNull);
    expect(find.byIcon(Icons.add), findsNothing);
  });

  testWidgets(
    'Hermes images fail closed while capabilities load but local files remain',
    (tester) async {
      final capabilities = Completer<HermesCapabilities>();

      await _pumpComposer(
        tester,
        pendingCapabilities: capabilities.future,
        onFileAttachment: () {},
        onImageAttachment: () {},
        onCameraCapture: () {},
      );

      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.contentInsertionConfiguration, isNull);
      expect(find.byIcon(Icons.add), findsOneWidget);

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();

      expect(find.text('Files'), findsOneWidget);
      expect(find.text('Photos'), findsNothing);
      expect(find.text('Camera'), findsNothing);

      capabilities.complete(const HermesCapabilities(inputImages: true));
    },
  );

  testWidgets('Hermes suppresses OpenWebUI context suggestions', (
    tester,
  ) async {
    await _pumpComposer(
      tester,
      capabilities: const HermesCapabilities(inputImages: true),
    );

    await tester.enterText(find.byType(TextField), '#document');
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const ValueKey('prompt-overlay')), findsNothing);
  });

  testWidgets('Desktop local streams keep Stop enabled without running state', (
    tester,
  ) async {
    await _pumpComposer(
      tester,
      capabilities: const HermesCapabilities(),
      desktopGateway: true,
      isStreaming: true,
    );

    final stop = find.byKey(const ValueKey('primary-btn-stop'));
    expect(stop, findsOneWidget);
    expect(
      tester
          .getSemantics(stop)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
  });

  for (final offered in [true, false]) {
    testWidgets('with Redirect offered, Steer opens a menu of Steer and '
        'Redirect; without it, Steer is a plain pill (offered: $offered)', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await _pumpComposer(
        tester,
        capabilities: const HermesCapabilities(),
        desktopGateway: true,
        turnState: HermesDesktopTurnState.running,
        redirectOffered: offered,
      );
      await tester.enterText(find.byType(TextField), 'Plan two days instead');
      await tester.pump();

      final en = lookupAppLocalizations(const Locale('en'));
      final steer = find.byKey(const ValueKey('composer-hermes-steer'));
      expect(steer, findsOneWidget);
      expect(find.text(en.hermesTurnSendNext), findsOneWidget);
      expect(find.text(en.hermesTurnRedirect), findsNothing);
      expect(
        find.byKey(const ValueKey('composer-hermes-steer-menu-arrow')),
        offered ? findsOneWidget : findsNothing,
      );
      expect(
        tester.getSemantics(steer).getSemanticsData().hint,
        offered ? en.hermesTurnSteerMenuHint : en.hermesTurnSteerDetail,
      );
      // Its fill is a look, not a state.
      expect(tester.getSemantics(steer), isSemantics(hasToggledState: false));

      await tester.tap(steer);
      await tester.pumpAndSettle();
      expect(
        find.text(en.hermesTurnRedirect),
        offered ? findsOneWidget : findsNothing,
      );
      expect(
        find.text(en.hermesTurnRedirectDetail),
        offered ? findsOneWidget : findsNothing,
      );
      expect(
        find.text(en.hermesTurnSteerDetail),
        offered ? findsOneWidget : findsNothing,
      );
      semantics.dispose();
    });
  }

  for (final switched in [false, true]) {
    testWidgets("a pick in Steer's menu acts only for the chat that opened "
        'it (another chat on screen meanwhile: $switched)', (tester) async {
      final hermes = _BusyTurn();
    final service = hermes.service;
      addTearDown(service.close);
      await _pumpComposer(
        tester,
        capabilities: const HermesCapabilities(),
        desktopGateway: true,
        turnState: HermesDesktopTurnState.running,
        redirectOffered: true,
        isStreaming: true,
        overrides: [hermesApiServiceProvider.overrideWithValue(service)],
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ModernChatInput)),
      );
      void show(String session) {
        container
            .read(activeConversationProvider.notifier)
            .set(_hermesChat(session));
        container.read(hermesActiveSessionProvider.notifier).set(session);
      }

      show('stored-1');
      await tester.enterText(find.byType(TextField), 'Plan two days instead');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('composer-hermes-steer')));
      await tester.pumpAndSettle();
      if (switched) {
        // Another chat comes on screen with a draft of its own.
        show('stored-2');
        await tester.pump();
        await tester.enterText(find.byType(TextField), 'Book a table');
        await tester.pump();
      }
      final en = lookupAppLocalizations(const Locale('en'));
      await tester.tap(find.text(en.hermesTurnRedirect));
      await tester.pumpAndSettle();

      expect(hermes.sent, switched ? isEmpty : ['Plan two days instead']);
    });
  }

  testWidgets('words with a file stay in the box while a Hermes turn runs, and '
      'say why', (tester) async {
    final hermes = _BusyTurn();
    final service = hermes.service;
    addTearDown(service.close);
    await _pumpComposer(
      tester,
      capabilities: const HermesCapabilities(),
      desktopGateway: true,
      turnState: HermesDesktopTurnState.running,
      redirectOffered: true,
      isStreaming: true,
      overrides: [hermesApiServiceProvider.overrideWithValue(service)],
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ModernChatInput)),
    );
    container
        .read(activeConversationProvider.notifier)
        .set(_hermesChat('stored-1'));
    container.read(hermesActiveSessionProvider.notifier).set('stored-1');
    final folder = Directory.systemTemp.createTempSync('conduit_box_');
    addTearDown(() => folder.deleteSync(recursive: true));
    final file = File('${folder.path}/tides.txt')..writeAsStringSync('Hi!');
    final tray = container.read(attachedFilesProvider.notifier)
      ..addFiles([LocalAttachment(file: file, displayName: 'tides.txt')])
      ..updateFileState(
        file.path,
        FileUploadState(
          file: file,
          fileName: 'tides.txt',
          fileSize: 3,
          progress: 1,
          status: FileUploadStatus.completed,
          fileId: 'hermes-local:tides',
        ),
      );
    const words = 'What does the file say?';
    await tester.enterText(find.byType(TextField), words);
    await tester.pumpAndSettle();
    final why = find.text(
      lookupAppLocalizations(const Locale('en'))
          .chatDataControlsResponseRunning,
    );
    final sendNext = find.byKey(const ValueKey('composer-hermes-send-next'));
    Future<void> pressSend() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
    }

    await pressSend();
    expect(find.text(words), findsOneWidget);
    expect(container.read(attachedFilesProvider), hasLength(1));
    expect(find.byKey(const ValueKey('primary-btn-stop')), findsOneWidget);
    expect(why, findsOneWidget);
    expect(sendNext, findsNothing);

    tray.clearAll();
    await tester.pumpAndSettle();
    expect(why, findsNothing);
    expect(hermes.sent, isEmpty);
    await pressSend();
    expect(hermes.sent, [words]);
    expect(find.text(words), findsNothing);
  });

  for (final action in ['steer', 'send-next']) {
    for (final (answer, back) in [
      ('takes it', ''),
      ('refuses it', 'Plan two days instead'),
      ('does not say', 'Plan two days instead'),
    ]) {
      // Send Next never leaves it open: the row in the queue would tell.
      if (action == 'send-next' && answer == 'does not say') continue;
      for (final newer in ['', 'And book a table']) {
        testWidgets('the box is empty at the press of $action, and Hermes '
            '$answer${newer.isEmpty ? '' : ' once something new is typed'}', (
          tester,
        ) async {
          final hermes = _BusyTurn();
    final service = hermes.service;
          addTearDown(service.close);
          await _pumpComposer(
            tester,
            capabilities: const HermesCapabilities(),
            desktopGateway: true,
            turnState: HermesDesktopTurnState.running,
            isStreaming: true,
            overrides: [hermesApiServiceProvider.overrideWithValue(service)],
          );
          final container = ProviderScope.containerOf(
            tester.element(find.byType(ModernChatInput)),
          );
          container
              .read(activeConversationProvider.notifier)
              .set(_hermesChat('stored-1'));
          container.read(hermesActiveSessionProvider.notifier).set('stored-1');
          final field = find.byType(TextField);
          String box() => tester.widget<TextField>(field).controller!.text;

          await tester.enterText(field, 'Plan two days instead');
          await tester.pump();
          await tester.tap(find.byKey(ValueKey('composer-hermes-$action')));
          await tester.pump();
          expect(box(), isEmpty);
          await tester.pumpAndSettle();
          expect(hermes.sent, ['Plan two days instead']);

          if (newer.isNotEmpty) await tester.enterText(field, newer);
          switch (answer) {
            case 'takes it':
              hermes.answer(result: {'status': 'queued'});
            case 'refuses it':
              hermes.answer(error: {'code': 5000, 'message': 'No room.'});
            case _:
              // As long as an answer is waited for.
              await tester.pump(const Duration(minutes: 1));
          }
          // Unsure, the transcript is looked at a few times.
          final then = [back, newer].where((e) => e.isNotEmpty).join('\n\n');
          for (var i = 0; box() != then && i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 500));
          }
          await tester.pump(const Duration(milliseconds: 100));
          final en = lookupAppLocalizations(const Locale('en'));
          expect(
            find.text(en.errorMessage),
            answer == 'refuses it' ? findsOneWidget : findsNothing,
          );
          expect(
            find.text(en.hermesSteerUncertain),
            answer == 'does not say' ? findsOneWidget : findsNothing,
          );
          await tester.pumpAndSettle();
          expect(box(), then);
        });
      }
    }
  }

  // The narrowest phone (320 points) at the largest accessibility text size,
  // in every language: Steer and Send Next stay clear of Stop, with or
  // without Steer's menu arrow, and nothing overflows.
  for (final locale in AppLocalizations.supportedLocales) {
    for (final offered in [true, false]) {
      testWidgets('the busy row fits 320 points at the largest text size '
          '($locale, menu: $offered)', (tester) async {
        tester.view
          ..physicalSize = const Size(960, 2100)
          ..devicePixelRatio = 3;
        tester.platformDispatcher.textScaleFactorTestValue = 3.1;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await _pumpComposer(
          tester,
          capabilities: const HermesCapabilities(),
          desktopGateway: true,
          turnState: HermesDesktopTurnState.running,
          redirectOffered: offered,
          locale: locale,
        );
        await tester.enterText(find.byType(TextField), 'Plan two days');
        await tester.pump();

        final stop = tester.getRect(
          find.byKey(const ValueKey('primary-btn-stop')),
        );
        final controls = tester.getRect(
          find.byKey(const ValueKey('composer-busy-controls')),
        );
        expect(stop.right, lessThanOrEqualTo(320));
        expect(controls.right, lessThanOrEqualTo(stop.left));
        expect(
          find.byKey(const ValueKey('composer-hermes-steer')),
          findsOneWidget,
        );
      });
    }
  }
}

class _DesktopHermesConfigController extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
  );
}

Future<void> _pumpComposer(
  WidgetTester tester, {
  HermesCapabilities? capabilities,
  Future<HermesCapabilities>? pendingCapabilities,
  VoidCallback? onFileAttachment,
  VoidCallback? onServerFileAttachment,
  VoidCallback? onImageAttachment,
  VoidCallback? onCameraCapture,
  VoidCallback? onWebAttachment,
  bool desktopGateway = false,
  HermesDesktopTurnState turnState = HermesDesktopTurnState.unsupportedGateway,
  bool redirectOffered = false,
  Locale? locale,
  bool isStreaming = false,
  bool notesEnabled = false,
  List<Override> overrides = const [],
}) async {
  assert((capabilities == null) != (pendingCapabilities == null));

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
        if (desktopGateway) ...[
          hermesConfigProvider.overrideWith(_DesktopHermesConfigController.new),
          hermesDesktopTurnStateProvider.overrideWith(
            (_) => Stream.value(turnState),
          ),
        ],
        composerRedirectOfferedProvider.overrideWithValue(redirectOffered),
        composerDraftContextProvider.overrideWith(
          (ref) => ephemeralComposerDraftContext(
            scope: 'hermes',
            chatId: ref.watch(activeConversationProvider)?.id ?? '',
            session: 'pier',
          ),
        ),
        for (final writes in [
          isChatStreamingProvider,
          isOwnChatStreamingProvider,
        ])
          writes.overrideWithValue(isStreaming),
        hermesCapabilitiesProvider.overrideWith(
          (ref) => pendingCapabilities ?? Future.value(capabilities!),
        ),
        apiServiceProvider.overrideWithValue(null),
        webSearchAvailableProvider.overrideWithValue(true),
        imageGenerationAvailableProvider.overrideWithValue(true),
        ...overrides,
        if (notesEnabled) ...[
          notesFeatureEnabledProvider.overrideWith(
            _EnabledNotesFeatureNotifier.new,
          ),
          appSettingsProvider.overrideWithValue(
            const AppSettings(showComposerNotesButton: true),
          ),
        ],
      ],
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ModernChatInput(
            onSendMessage: (_) {},
            onFileAttachment: onFileAttachment,
            onServerFileAttachment: onServerFileAttachment,
            onImageAttachment: onImageAttachment,
            onCameraCapture: onCameraCapture,
            onWebAttachment: onWebAttachment,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  if (pendingCapabilities == null) {
    await tester.pumpAndSettle();
  }
}

final class _EnabledNotesFeatureNotifier extends NotesFeatureEnabledNotifier {
  @override
  bool build() => true;
}

/// A Hermes session's own chat.
Conversation _hermesChat(String session) => markNativeHermesConversation(
  Conversation(
    id: 'local:hermes_$session',
    title: 'Weekend plan',
    createdAt: DateTime.utc(2026, 12, 1),
    updatedAt: DateTime.utc(2026, 12, 1),
    metadata: {'hermesSessionId': session},
  ),
);

/// A gateway with a turn that runs: what is sent into it or behind it, which it
/// answers when told to.
final class _BusyTurn {
  _BusyTurn() {
    when(() => _channel.ready).thenAnswer((_) async {});
    when(() => _channel.sink).thenReturn(_sink);
    when(() => _sink.close()).thenAnswer((_) async {});
    when(() => _channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => _say({
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, Object?>{}},
        }),
      );
      return _frames.stream;
    });
    when(() => _sink.add(any())).thenAnswer((invocation) {
      final frame = jsonDecode('${invocation.positionalArguments.single}');
      if (frame case {
        'method': 'prompt.submit' || 'session.steer' || 'session.redirect',
        'params': {'text': final String text},
      }) {
        sent.add(text);
        _asked = frame['id'];
      } else if (frame case {'id': final Object id}) {
        scheduleMicrotask(
          () => _say({
            'id': id,
            'result': {
              'session_id': 'runtime-1',
              'stored_session_id': 'stored-1',
              'running': true,
            },
          }),
        );
      }
    });
  }

  final sent = <String>[];
  Object? _asked;
  final _channel = _Channel();
  final _sink = _Sink();
  final _frames = StreamController<dynamic>.broadcast();

  void _say(Map<String, Object?> frame) =>
      _frames.add(jsonEncode({'jsonrpc': '2.0', ...frame}));

  /// Answers what was sent with a [result] or an [error].
  void answer({Map<String, Object?>? result, Map<String, Object?>? error}) =>
      _say({'id': _asked, 'result': ?result, 'error': ?error});

  late final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = _Status(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => _channel,
    ),
  );
}

class _Channel extends Mock implements WebSocketChannel {}

class _Sink extends Mock implements WebSocketSink {}

/// A gateway that is up, with chats that hold nothing yet.
final class _Status implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({
      'version': '0.20.1',
      'auth_required': false,
      'gateway_running': true,
      'messages': const <Object>[],
    }),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}
