import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit/features/hermes/widgets/hermes_message_interactions.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// An answer Tailscale holds back stays in its card, which says why, and goes
/// with the next try.
void main() {
  final l10n = AppLocalizationsEn();
  final questions = hermesClarifyQuestions(const [
    {
      'qid': 'q0',
      'question': 'Which colour?',
      'choices': ['Teal', 'Amber'],
    },
    {'qid': 'q1', 'question': 'Anything else?'},
  ]);

  for (final form in [true, false]) {
    testWidgets('what was answered in a ${form ? 'form' : 'question'} stays '
        'when it is held back, and is sent by the next try', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = _Gateway();
      TailscaleRouteRefused? refusal = const TailscaleRouteRefused(
        TailscaleRefusalReason.needsLogin,
        always: true,
      );
      final service = HermesDesktopApiService(
        config: _config,
        dio: Dio()..httpClientAdapter = _Status(),
        gatewayStartRetryDelays: const [],
        rpc: HermesDesktopRpcClient(
          channelFactory: (_, _, {httpClient}) {
            if (refusal case final refusal?) throw witnessed(refusal);
            return gateway.channel;
          },
        ),
      );
      final message = ChatMessage(
        id: 'question',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2030),
        metadata: {
          'transport': kHermesTransport,
          kHermesDecisionMeta: {
            'state': 'pending',
            'kind': HermesDecisionKind.clarification.name,
            'requestId': 'request-1',
            'runtimeId': 'runtime-1',
            'storedSessionId': 'stored-1',
            'prompt': 'Which colour?',
            if (form) 'questions': [for (final q in questions) q.toJson()],
            'expiresAt': DateTime.now()
                .add(const Duration(hours: 1))
                .toUtc()
                .toIso8601String(),
          },
        },
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            hermesApiServiceProvider.overrideWithValue(service),
            hermesConfigProvider.overrideWith(_Config.new),
            activeConversationProvider.overrideWith(_Chat.new),
            chatMessagesProvider.overrideWith(_Messages.new),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: HermesComposerPromptOverlay(message: message),
              ),
            ),
          ),
        ),
      );
      Future<void> submit() async {
        final send = find.text(l10n.hermesSendResponse);
        await tester.ensureVisible(send);
        await tester.tap(send);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
      }

      if (form) {
        await tester.tap(find.text('Amber'));
        await tester.pump();
      }
      await tester.enterText(find.byType(EditableText).last, 'A light one');
      await tester.pump();
      await submit();

      expect(find.text(l10n.tailscaleAlwaysNotConnected), findsOneWidget);
      expect(find.text(l10n.hermesClarifySendFailed), findsNothing);
      expect(find.text('A light one'), findsOneWidget);
      expect(gateway.answers, isEmpty);

      refusal = null;
      await submit();
      expect(gateway.answers.single, contains('A light one'));
      if (form) expect(gateway.answers.single, contains('Amber'));
      expect(find.text(l10n.tailscaleAlwaysNotConnected), findsNothing);
      expect(find.text(l10n.hermesResponseSent), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      service.close();
      await tester.pump();
    });
  }
}

final _config = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  mode: HermesBackendMode.desktopGateway,
  desktopCredentials: HermesDesktopCredentials(legacyToken: 'synthetic'),
);

final class _Channel extends Mock implements WebSocketChannel {}

final class _Sink extends Mock implements WebSocketSink {}

/// A gateway that takes whatever it is sent.
final class _Gateway {
  _Gateway() {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => _tell({
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': {}},
        }),
      );
      return _incoming.stream;
    });
    final sink = _Sink();
    when(() => channel.sink).thenReturn(sink);
    when(sink.close).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((call) {
      final text = call.positionalArguments.single as String;
      final frame = jsonDecode(text) as Map;
      if (text.contains('request-1')) answers.add(text);
      if (frame['id'] == null) return;
      scheduleMicrotask(
        () => _tell({
          'id': frame['id'],
          'result': frame['method'] == 'session.resume'
              ? {
                  'session_id': 'runtime-1',
                  'stored_session_id': 'stored-1',
                  'running': false,
                }
              : const {},
        }),
      );
    });
  }

  final channel = _Channel();
  final _incoming = StreamController<dynamic>.broadcast();
  final answers = <String>[];

  void _tell(Map<String, Object?> frame) =>
      _incoming.add(jsonEncode({'jsonrpc': '2.0', ...frame}));
}

/// The dashboard's status: no sign-in asked for.
final class _Status implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    '{"auth_required":false}',
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => _config;
}

final class _Chat extends ActiveConversationNotifier {
  @override
  Conversation? build() => markNativeHermesConversation(Conversation(
    id: 'chat',
    title: 'Chat',
    createdAt: DateTime(2030),
    updatedAt: DateTime(2030),
    metadata: const {'hermesSessionId': 'stored-1'},
  ));
}

final class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];
}
