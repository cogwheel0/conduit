import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('skill suggestions insert and send the OpenWebUI mention token', (
    tester,
  ) async {
    final api = _SkillApi((_) async => _skills(_codeReview));
    final sent = <String>[];
    await _pumpComposer(tester, api: api, onSend: sent.add);

    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(api.queries, ['code']);
    expect(find.text('Code Review'), findsOneWidget);
    expect(find.text('code-review'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('skill-suggestion-code-review')),
    );
    await tester.pump();
    expect(_composerText(tester), '\$Code Review ');

    await tester.enterText(find.byType(TextField), '\$Code Review check this');
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();

    expect(sent, ['<\$code-review|Code Review> check this']);

    await tester.enterText(find.byType(TextField), '\$');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(_composerText(tester), '\$Code Review ');
  });

  testWidgets('a skill picked before switching to a Direct model goes out as '
      'the text shown, which is said', (tester) async {
    final sent = <String>[];
    await _pumpComposer(
      tester,
      api: _SkillApi((_) async => _skills(_codeReview)),
      onSend: sent.add,
    );
    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('skill-suggestion-code-review')),
    );
    await tester.pump();
    ProviderScope.containerOf(tester.element(find.byType(ModernChatInput)))
        .read(selectedModelProvider.notifier)
        .set(_direct());
    await tester.pump();
    await tester.pump();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ModernChatInput)),
    )!;
    expect(
      find.text(l10n.composerSkillsLeftOut('Code Review')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();
    expect(sent, ['\$Code Review']);
  });

  testWidgets('a skill that stays behind in the new chat of the servers is not '
      'said to go to a Hermes agent, and is there on the way back', (
    tester,
  ) async {
    await _pumpComposer(
      tester,
      api: _SkillApi((_) async => _skills(_codeReview)),
    );
    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('skill-suggestion-code-review')),
    );
    await tester.pump();
    final context = tester.element(find.byType(ModernChatInput));
    final said = find.text(
      AppLocalizations.of(context)!.composerSkillsLeftOut('Code Review'),
    );
    Future<void> use(Model model) async {
      ProviderScope.containerOf(context)
          .read(selectedModelProvider.notifier)
          .set(model);
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
    }

    // The agent's new chat has unsent words of its own.
    await use(hermesSyntheticModel());
    expect(_composerText(tester), isEmpty);
    expect(said, findsNothing);

    await use(const Model(id: 'server-model', name: 'Server Model'));
    expect(_composerText(tester), '\$Code Review ');
    expect(said, findsNothing);

    // A Direct model is written to in the same new chat.
    await use(_direct());
    expect(_composerText(tester), '\$Code Review ');
    expect(said, findsOneWidget);
  });

  testWidgets('a skill left out is not said once its turn comes and the model '
      'can use it again', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => PlatformUiCapabilities.debugPlatformOverride = null);
    await _pumpComposer(
      tester,
      api: _SkillApi((_) async => _skills(_codeReview)),
    );
    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('skill-suggestion-code-review')),
    );
    await tester.pump();
    final context = tester.element(find.byType(ModernChatInput));
    final said = find.text(
      AppLocalizations.of(context)!.composerSkillsLeftOut('Code Review'),
    );
    Future<void> use(Model model) async {
      ProviderScope.containerOf(context)
          .read(selectedModelProvider.notifier)
          .set(model);
      await tester.pump();
      await tester.pump();
    }

    for (final back in [true, false]) {
      AdaptiveSnackBar.show(
        context,
        message: 'Another notice',
        whileMeant: () => true,
      );
      await tester.pump();
      await use(_direct());
      expect(said, findsNothing, reason: 'its turn is to come');
      if (back) {
        await use(const Model(id: 'server-model', name: 'Server Model'));
      }
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Another notice'), findsNothing);
      expect(said, back ? findsNothing : findsOneWidget);
    }
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('a skill of the chat\'s terminal comes behind the server\'s, and '
      'goes out as its mention', (tester) async {
    final there = Completer<Object?>();
    final api = _SkillApi((_) async => _skills(_codeReview))
      ..dio.httpClientAdapter = _Terminal(there.future);
    api.dio.interceptors.clear();
    final sent = <String>[];
    await _pumpComposer(tester, api: api, onSend: sent.add, more: _onQuay(api));

    await tester.enterText(find.byType(TextField), '\$');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    // Nothing waits for the machine.
    expect(find.text('Code Review'), findsOneWidget);

    there.complete(const [
      {'id': 'terminal:deploy%20it', 'name': 'Deploy it'},
    ]);
    await tester.pumpAndSettle();
    expect(find.text('Code Review'), findsOneWidget);
    expect(find.text('Terminal'), findsOneWidget);
    await tester.tap(find.text('Deploy it'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();
    expect(sent, ['<\$terminal:deploy%20it|Deploy it>']);
  });

  for (final (chat, model) in [
    ('an Open WebUI', const Model(id: 'server-model', name: 'Server Model')),
    ('a Hermes', hermesSyntheticModel()),
  ]) {
    testWidgets('a channel after $chat chat on a terminal offers the server\'s '
        'skills alone', (tester) async {
      final machine = _Terminal(
        Future.value(const [
          {'id': 'terminal:deploy%20it', 'name': 'Deploy it'},
        ]),
      );
      final api = _SkillApi((_) async => _skills(_codeReview))
        ..dio.httpClientAdapter = machine;
      api.dio.interceptors.clear();
      final posted = <String>[];
      await _pumpComposer(
        tester,
        api: api,
        model: model,
        onPost: (text) async {
          posted.add(text);
          return true;
        },
        more: _onQuay(api),
      );

      await tester.enterText(find.byType(TextField), '\$');
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      expect(find.text('Deploy it'), findsNothing);
      expect(machine.asked, isNot(contains(endsWith('/quay/skills'))));
      await tester.tap(find.text('Code Review'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await tester.pump();
      expect(posted, ['<\$code-review|Code Review>']);
    });
  }

  testWidgets('newer skill searches win when responses finish out of order', (
    tester,
  ) async {
    final first = Completer<WorkspacePagedResponse<WorkspaceSkillSummary>>();
    final second = Completer<WorkspacePagedResponse<WorkspaceSkillSummary>>();
    final api = _SkillApi(
      (query) => query == 'first' ? first.future : second.future,
    );
    await _pumpComposer(tester, api: api);

    await tester.enterText(find.byType(TextField), '\$first');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), '\$second');
    await tester.pump(const Duration(milliseconds: 300));

    second.complete(
      _skills(
        const WorkspaceSkillSummary(
          id: 'second',
          name: 'Second Skill',
          userId: 'user',
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Second Skill'), findsOneWidget);

    first.complete(
      _skills(
        const WorkspaceSkillSummary(
          id: 'first',
          name: 'First Skill',
          userId: 'user',
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Second Skill'), findsOneWidget);
    expect(find.text('First Skill'), findsNothing);
  });

  testWidgets('inactive skills are not selectable', (tester) async {
    final api = _SkillApi(
      (_) async => const WorkspacePagedResponse(
        items: [
          _codeReview,
          WorkspaceSkillSummary(
            id: 'disabled',
            name: 'Disabled Skill',
            userId: 'user',
            isActive: false,
          ),
        ],
        total: 2,
      ),
    );
    await _pumpComposer(tester, api: api);

    await tester.enterText(find.byType(TextField), '\$');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(find.text('Code Review'), findsOneWidget);
    expect(find.text('Disabled Skill'), findsNothing);
  });

  testWidgets('editing the end of a skill name removes its identity', (
    tester,
  ) async {
    final api = _SkillApi((_) async => _skills(_codeReview));
    final sent = <String>[];
    await _pumpComposer(tester, api: api, onSend: sent.add);

    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('skill-suggestion-code-review')),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), '\$Code ReviewX ');
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();

    expect(sent, ['\$Code ReviewX']);
  });

  testWidgets('deleting the skill delimiter preserves its identity', (
    tester,
  ) async {
    final api = _SkillApi((_) async => _skills(_codeReview));
    final sent = <String>[];
    await _pumpComposer(tester, api: api, onSend: sent.add);

    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('skill-suggestion-code-review')),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), '\$Code Review');
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();

    expect(sent, ['<\$code-review|Code Review>']);
  });

  testWidgets('retyping the skill delimiter preserves its identity', (
    tester,
  ) async {
    final api = _SkillApi((_) async => _skills(_codeReview));
    final sent = <String>[];
    await _pumpComposer(tester, api: api, onSend: sent.add);

    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('skill-suggestion-code-review')),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), '\$Code Review');
    await tester.enterText(find.byType(TextField), '\$Code Review ');
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();

    expect(sent, ['<\$code-review|Code Review>']);
  });

  testWidgets('Enter sends while skill suggestions are still loading', (
    tester,
  ) async {
    final pending = Completer<WorkspacePagedResponse<WorkspaceSkillSummary>>();
    final api = _SkillApi((_) => pending.future);
    final sent = <String>[];
    await _pumpComposer(tester, api: api, onSend: sent.add);

    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(sent, ['\$code']);
    pending.complete(_skills(_codeReview));
    await tester.pump();
  });

  testWidgets('model changes during debounce clear the skill overlay', (
    tester,
  ) async {
    final registry = DirectModelRegistry();
    final directModel = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'direct',
        name: 'Direct',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      ),
      [DirectRemoteModel(id: 'llama3')],
    ).single;
    const serverModel = Model(id: 'server-model', name: 'Server Model');
    final api = _SkillApi((_) async => _skills(_codeReview));
    await _pumpComposer(
      tester,
      api: api,
      model: serverModel,
      directRegistry: registry,
    );

    await tester.enterText(find.byType(TextField), '\$code');
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ModernChatInput)),
    );
    container.read(selectedModelProvider.notifier).set(directModel);
    await tester.pump(const Duration(milliseconds: 300));
    container.read(selectedModelProvider.notifier).set(serverModel);
    await tester.pump();

    expect(api.queries, isEmpty);
    expect(find.byKey(const ValueKey('prompt-overlay')), findsNothing);
  });

  testWidgets('direct chats suppress OpenWebUI skill suggestions', (
    tester,
  ) async {
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'direct',
        name: 'Direct',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      ),
      [DirectRemoteModel(id: 'llama3')],
    ).single;
    final api = _SkillApi((_) async => _skills(_codeReview));

    await _pumpComposer(
      tester,
      api: api,
      model: model,
      directRegistry: registry,
    );
    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));

    expect(api.queries, isEmpty);
    expect(find.byKey(const ValueKey('prompt-overlay')), findsNothing);
  });

  testWidgets('signed-out chats suppress OpenWebUI skill suggestions', (
    tester,
  ) async {
    final api = _SkillApi((_) async => _skills(_codeReview));
    await _pumpComposer(tester, api: api, authenticated: false);

    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));

    expect(api.queries, isEmpty);
    expect(find.byKey(const ValueKey('prompt-overlay')), findsNothing);
  });

  testWidgets('Hermes chats suppress OpenWebUI skill suggestions', (
    tester,
  ) async {
    final api = _SkillApi((_) async => _skills(_codeReview));
    await _pumpComposer(
      tester,
      api: api,
      model: hermesSyntheticModel(),
      hermes: true,
    );

    await tester.enterText(find.byType(TextField), '\$code');
    await tester.pump(const Duration(milliseconds: 300));

    expect(api.queries, isEmpty);
    expect(find.byKey(const ValueKey('prompt-overlay')), findsNothing);
  });
}

const _codeReview = WorkspaceSkillSummary(
  id: 'code-review',
  name: 'Code Review',
  userId: 'user',
);

WorkspacePagedResponse<WorkspaceSkillSummary> _skills(
  WorkspaceSkillSummary skill,
) => WorkspacePagedResponse(items: [skill], total: 1);

String _composerText(WidgetTester tester) =>
    tester.widget<TextField>(find.byType(TextField)).controller!.text;

/// The chat's terminal is a machine of the server's.
List<Override> _onQuay(_SkillApi api) => [
  terminalSkillsSupportedProvider.overrideWithValue(true),
  terminalServiceProvider.overrideWithValue(TerminalService(api)),
  selectedTerminalIdProvider.overrideWithValue('quay'),
  terminalAvailableServersProvider.overrideWith(
    (ref) async => [
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'quay',
        baseUrl: Uri.parse('https://example.com/api/v1/terminals/quay'),
        systemServerId: 'quay',
      ),
    ],
  ),
];

/// With [onPost] it is a channel's box.
Future<void> _pumpComposer(
  WidgetTester tester, {
  required _SkillApi api,
  Model model = const Model(id: 'server-model', name: 'Server Model'),
  ValueChanged<String>? onSend,
  Future<bool> Function(String)? onPost,
  DirectModelRegistry? directRegistry,
  bool hermes = false,
  bool authenticated = true,
  List<Override> more = const [],
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        selectedModelProvider.overrideWith(() => _SeededSelectedModel(model)),
        apiServiceProvider.overrideWithValue(api),
        authTokenProvider3.overrideWithValue('token'),
        isAuthenticatedProvider2.overrideWithValue(authenticated),
        appSettingsProvider.overrideWith(_SendOnEnterSettings.new),
        isChatStreamingProvider.overrideWithValue(false),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
        if (directRegistry != null) ...[
          directModelRegistryProvider.overrideWithValue(directRegistry),
          directModelDiscoveryProvider.overrideWith(_FixedDiscovery.new),
        ],
        if (hermes)
          hermesCapabilitiesProvider.overrideWith(
            (_) async => const HermesCapabilities(skills: true),
          ),
        ...more,
      ],
      child: MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ModernChatInput(
            onSendMessage: onSend ?? (_) {},
            onPostDraft: onPost,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

final class _SendOnEnterSettings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(sendOnEnter: true);
}

final class _SeededSelectedModel extends SelectedModel {
  _SeededSelectedModel(this.model);

  final Model model;

  @override
  Model build() => model;
}

final class _FixedDiscovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

/// Answers the terminal's requests once [answer] is there.
final class _Terminal implements HttpClientAdapter {
  _Terminal(this.answer);
  final Future<Object?> answer;
  final asked = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.path);
    return ResponseBody.fromString(
      jsonEncode(options.path.endsWith('/skills') ? await answer : const {}),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _SkillApi extends ApiService {
  _SkillApi(this.search)
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final Future<WorkspacePagedResponse<WorkspaceSkillSummary>> Function(
    String? query,
  )
  search;
  final queries = <String?>[];

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};

  @override
  Future<WorkspacePagedResponse<WorkspaceSkillSummary>> getWorkspaceSkills({
    String? query,
    String? viewOption,
    int page = 1,
  }) {
    queries.add(query);
    return search(query);
  }
}

Model _direct() => DirectModelRegistry().replaceProfileModels(
  DirectConnectionProfile(
    id: 'direct-profile',
    name: 'Local',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://127.0.0.1:11434',
  ),
  [DirectRemoteModel(id: 'llama')],
).single;
