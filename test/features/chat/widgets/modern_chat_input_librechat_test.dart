import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:conduit/features/chat/widgets/model_suggestion_overlay.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_prompts.dart'
    show kLibreChatPromptMetaKey;
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _otherModel = Model(id: 'other-model', name: 'Other model');

final Model _libreChatModel = libreChatCatalog(
  startupConfig: const <String, dynamic>{},
  endpoints: const <String, dynamic>{
    'Sample': <String, dynamic>{'order': 0},
  },
  models: const <String, List<String>>{
    'Sample': <String>['sample-model'],
  },
).single;

final Model _directModel = DirectModelRegistry().replaceProfileModels(
  DirectConnectionProfile(
    id: 'direct-profile',
    name: 'Local',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://127.0.0.1:11434',
  ),
  [DirectRemoteModel(id: 'llama')],
).single;

final class _Selected extends SelectedModel {
  _Selected(this.initial);

  final Model initial;

  @override
  Model? build() => initial;
}

final class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => [_libreChatModel, _otherModel];
}

final class _Tray extends AttachedFilesNotifier {
  _Tray(this.files);

  final List<FileUploadState> files;

  @override
  List<FileUploadState> build() => files;
}

final _en = AppLocalizationsEn();
final _overlay = find.byType(ModelSuggestionOverlay);

/// What the composer sent, in the test running.
final _sent = <String>[];

/// `@` switches the chat's model; a LibreChat turn takes no mention, and a
/// LibreChat chat goes on only with LibreChat's models.
void main() {
  testWidgets('@ lists no models while a LibreChat model is selected', (
    tester,
  ) async {
    await _pumpComposer(tester, _libreChatModel);

    await tester.enterText(find.byType(TextField), '@oth');
    await tester.pump(const Duration(milliseconds: 300));

    expect(_overlay, findsNothing);
    expect(find.text(_otherModel.name), findsNothing);
  });

  testWidgets('an open model list closes when a LibreChat model is chosen', (
    tester,
  ) async {
    final container = await _pumpComposer(tester, _otherModel);

    await tester.enterText(find.byType(TextField), '@sam');
    await tester.pump(const Duration(milliseconds: 300));
    expect(_overlay, findsOneWidget);

    container.read(selectedModelProvider.notifier).set(_libreChatModel);
    await tester.pump(const Duration(milliseconds: 300));

    expect(_overlay, findsNothing);
  });

  testWidgets('@ says which model is in use, apart from the row that is '
      'highlighted', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pumpComposer(tester, _otherModel);
    await tester.enterText(find.byType(TextField), '@');
    await tester.pump(const Duration(milliseconds: 300));

    SemanticsNode row(Model model) => tester.getSemantics(
      find.descendant(of: _overlay, matching: find.text(model.name)),
    );
    final inUse = row(_otherModel);
    final highlighted = row(_libreChatModel);
    expect(inUse.label, contains(_en.accountsAddressInUse));
    expect(inUse.flagsCollection.isSelected, Tristate.isFalse);
    expect(highlighted.label, isNot(contains(_en.accountsAddressInUse)));
    expect(highlighted.flagsCollection.isSelected, Tristate.isTrue);
    semantics.dispose();
  });

  testWidgets('a LibreChat model chosen from @ is switched to with no '
      'mention', (tester) async {
    final container = await _pumpComposer(tester, _otherModel);

    await tester.enterText(find.byType(TextField), 'Hi @sam');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.descendant(of: _overlay, matching: find.text(_libreChatModel.name)),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(container.read(selectedModelProvider), _libreChatModel);
    // Chosen by the user, as from the picker: a refresh keeps it.
    expect(container.read(isManualModelSelectionProvider), isTrue);
    // Nothing of the @query is left to be sent as an Open WebUI mention.
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'Hi ',
    );
    expect(_overlay, findsNothing);
  });

  testWidgets('a prompt whose command was replaced meanwhile goes at the '
      'caret', (tester) async {
    await _fillPromptAfterTextChanged(tester);

    expect(tester.takeException(), isNull);
    final composer = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(TextField),
    );
    expect(
      tester.widget<TextField>(composer.first).controller!.text,
      'HiPlan 3 days',
    );
  });

  testWidgets('a prompt whose command became another of the same length '
      'goes at the caret', (tester) async {
    // `/tr` became `/tx` where it stood.
    await _fillPromptAfterTextChanged(tester, replacement: 'Note /tx');

    expect(tester.takeException(), isNull);
    final composer = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(TextField),
    );
    expect(
      tester.widget<TextField>(composer.first).controller!.text,
      'Note /txPlan 3 days',
    );
  });

  testWidgets('a prompt whose command is still there replaces it', (
    tester,
  ) async {
    await _fillPromptAfterTextChanged(tester, replacement: 'Note /tr');

    expect(tester.takeException(), isNull);
    final composer = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(TextField),
    );
    expect(
      tester.widget<TextField>(composer.first).controller!.text,
      'Note Plan 3 days',
    );
  });

  testWidgets('@ lists no models in a LibreChat chat', (tester) async {
    final chat = withChatStorageProvenance(
      Conversation(
        id: 'librechat-chat',
        title: 'Sample chat',
        createdAt: DateTime.utc(2026, 10, 18),
        updatedAt: DateTime.utc(2026, 10, 18),
      ),
      ChatStorageKind.libreChat,
    );
    await _pumpComposer(tester, _otherModel, active: chat);

    await tester.enterText(find.byType(TextField), '@sam');
    await tester.pump(const Duration(milliseconds: 300));

    expect(_overlay, findsNothing);
    // The chat's database watch closes on a timer once the tree is gone.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  for (final (backend, model, channel) in [
    ('LibreChat', _libreChatModel, false),
    ('a Direct model', _directModel, false),
    ('LibreChat', _libreChatModel, true),
    ('a Direct model', _directModel, true),
  ]) {
    testWidgets('a model mentioned before switching to $backend goes out as '
        '${channel ? 'a mention in a channel' : 'the text shown'}', (
      tester,
    ) async {
      _sent.clear();
      final container = await _pumpComposer(
        tester,
        _otherModel,
        channel: channel,
      );

      await tester.enterText(find.byType(TextField), 'Ask @oth');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find.descendant(of: _overlay, matching: find.text(_otherModel.name)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      // Then one is picked whose backend takes no mention.
      container.read(selectedModelProvider.notifier).set(model);
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await tester.pump();
      expect(_sent, [
        channel
            ? 'Ask <@M:${_otherModel.id}|${_otherModel.name}>'
            : 'Ask @${_otherModel.name}',
      ]);
    });
  }

  // A message can be files alone, as on every backend's own client.
  testWidgets('finished files are sent without words', (tester) async {
    _sent.clear();
    await _pumpComposer(
      tester,
      _otherModel,
      overrides: [
        attachedFilesProvider.overrideWith(
          () => _Tray([
            FileUploadState(
              file: File('/synthetic/tray/receipt.png'),
              fileName: 'receipt.png',
              fileSize: 3,
              progress: 1,
              status: FileUploadStatus.completed,
              fileId: 'file-1',
              isImage: true,
            ),
          ]),
        ),
      ],
    );

    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();
    expect(_sent, ['']);
  });
}

/// A prompt's dialog is up while dictation replaces the composer's text.
Future<void> _fillPromptAfterTextChanged(
  WidgetTester tester, {
  String replacement = 'Hi',
}) async {
  await _pumpComposer(
    tester,
    _libreChatModel,
    overrides: [
      libreChatPromptsProvider.overrideWithBuild(
        (ref, _) async => const [
          // As LibreChat's own prompts are marked, so its fill runs.
          Prompt(
            command: '/trip',
            title: 'Trip',
            content: 'Plan {{days}} days',
            meta: <String, dynamic>{kLibreChatPromptMetaKey: true},
          ),
        ],
      ),
    ],
  );
  final composer = find.descendant(
    of: find.byType(ModernChatInput),
    matching: find.byType(TextField),
  );
  await tester.enterText(composer.first, 'Note /tr');
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.text('Trip').last);
  await tester.pumpAndSettle();

  tester.widget<TextField>(composer.first).controller!.text = replacement;
  await tester.pump();
  await tester.enterText(
    find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextFormField),
    ),
    '3',
  );
  await tester.tap(find.text('Continue'));
  await tester.pumpAndSettle();
}

Future<ProviderContainer> _pumpComposer(
  WidgetTester tester,
  Model model, {
  Conversation? active,
  bool channel = false,
  List<Override> overrides = const [],
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        selectedModelProvider.overrideWith(() => _Selected(model)),
        activeConversationProvider.overrideWith(() => _Active(active)),
        modelsProvider.overrideWith(_Models.new),
        isChatStreamingProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        ...overrides,
      ],
      child: MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ModernChatInput(
            onSendMessage: _sent.add,
            onPostDraft: channel
                ? (text) async {
                    _sent.add(text);
                    return true;
                  }
                : null,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(
    tester.element(find.byType(ModernChatInput)),
  );
}
