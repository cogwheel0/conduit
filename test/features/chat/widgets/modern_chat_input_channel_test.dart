import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/model_suggestion_overlay.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/chat/widgets/prompt_suggestion_overlay.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/prompts/providers/prompts_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _tide = Model(id: 'tide', name: 'Tide');
final _direct = DirectModelRegistry().replaceProfileModels(
  DirectConnectionProfile(
    id: 'direct-profile',
    name: 'Local',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://127.0.0.1:11434',
  ),
  [DirectRemoteModel(id: 'llama')],
).single;
final _libreChat = libreChatCatalog(
  startupConfig: const <String, dynamic>{},
  endpoints: const <String, dynamic>{
    'Sample': <String, dynamic>{'order': 0},
  },
  models: const <String, List<String>>{
    'Sample': <String>['sample-model'],
  },
).single;
final _hermes = hermesSyntheticModel();

final class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model model;

  @override
  Model? build() => model;
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => [_tide, _direct, _libreChat, _hermes];
}

final class _Prompts extends PromptsList {
  @override
  Future<List<Prompt>> build() async => const [
    Prompt(command: '/rota', title: 'Rota', content: 'Who waters today?'),
  ];
}

final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

final class _Tray extends AttachedFilesNotifier {
  @override
  List<FileUploadState> build() => [
    FileUploadState(
      file: File('/nowhere/plan.pdf'),
      fileName: 'plan.pdf',
      fileSize: 1,
      progress: 0.5,
      status: FileUploadStatus.uploading,
    ),
  ];
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() =>
      const AppSettings(sendOnEnter: true, quickPills: ['web']);
}

/// A channel's box and a thread's are Open WebUI's, whatever is open in the chat
/// behind them.
void main() {
  for (final (chat, model) in [
    ('an Open WebUI', _tide),
    ('a Hermes', _hermes),
    ('a Direct', _direct),
    ('a LibreChat', _libreChat),
  ]) {
    late ProviderContainer container;
    late List<String> posted;

    Future<void> open(WidgetTester tester) async {
      posted = [];
      container = ProviderContainer(
        overrides: [
          selectedModelProvider.overrideWith(() => _Selected(model)),
          modelsProvider.overrideWith(_Models.new),
          promptsListProvider.overrideWith(_Prompts.new),
          toolsListProvider.overrideWith(_Tools.new),
          attachedFilesProvider.overrideWith(_Tray.new),
          appSettingsProvider.overrideWith(_Settings.new),
          apiServiceProvider.overrideWithValue(null),
          authTokenProvider3.overrideWithValue('token'),
          isAuthenticatedProvider2.overrideWithValue(true),
          isChatStreamingProvider.overrideWithValue(false),
          webSearchAvailableProvider.overrideWithValue(true),
          imageGenerationAvailableProvider.overrideWithValue(false),
          hermesCapabilitiesProvider.overrideWith(
            (_) async => const HermesCapabilities(skills: true),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                onPostDraft: (text) async {
                  posted.add(text);
                  return true;
                },
                overflowButtonBuilder: (_) => const Text('its own +'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> type(WidgetTester tester, String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    testWidgets('a channel\'s box has its own + after $chat chat, and nothing '
        'of that chat\'s', (tester) async {
      await open(tester);
      check(find.text('its own +').evaluate()).length.equals(1);
      check(find.byKey(const ValueKey('composer-quick-pills')).evaluate())
          .isEmpty();
      // The chat's file is not this message's: none is sent alone, and words
      // do not wait for it.
      check(find.byKey(const ValueKey('primary-btn-send')).evaluate())
          .isEmpty();
      await type(tester, 'High water at six');
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await tester.pump();
      check(posted).deepEquals(['High water at six']);
    });

    testWidgets('a model named in a channel after $chat chat stays out of that '
        'chat', (tester) async {
      await open(tester);
      await type(tester, '@');
      final offered = tester
          .widget<ModelSuggestionOverlay>(find.byType(ModelSuggestionOverlay))
          .filteredModels(container.read(modelsProvider).value!);
      check(offered).deepEquals([_tide]);
      await tester.tap(find.text('Tide'));
      await tester.pump();
      check(container.read(selectedModelProvider)).equals(model);
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await tester.pump();
      check(posted).deepEquals(['<@M:tide|Tide>']);
    });

    testWidgets(
      '/ lists Open WebUI\'s prompts and # nothing in a channel after '
      '$chat chat',
      (tester) async {
        await open(tester);
        await type(tester, '/');
        check(find.byType(PromptSuggestionOverlay).evaluate()).length.equals(1);
        check(find.text('/rota').evaluate()).length.equals(1);
        await type(tester, '#');
        check(find.text(AppLocalizationsEn().browseKnowledgeBase).evaluate())
            .isEmpty();
        await type(tester, '#five');
        await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
        await tester.pump();
        check(posted).deepEquals(['#five']);
      },
    );
  }
}
