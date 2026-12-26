import 'dart:async';
import 'dart:ui' show SemanticsAction;

import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_items.dart';
import 'package:conduit/features/chat/widgets/composer_prominent_button.dart';
import 'package:conduit/features/chat/widgets/expanded_text_editor.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/web_search/services/direct_web_search_mode.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart';
import 'package:conduit/shared/widgets/horizontal_overflow_fade.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:checks/checks.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'recording transcription appends without replacing a selected draft',
    () {
      const original = TextEditingValue(
        text: 'Keep the whole draft.',
        selection: TextSelection(baseOffset: 0, extentOffset: 20),
      );
      final appended = composerTextValueAfterTranscription(
        original,
        'Add a blue tile.',
      );
      expect(appended.text, 'Keep the whole draft. Add a blue tile.');
      expect(
        appended.selection,
        TextSelection.collapsed(offset: appended.text.length),
      );
      expect(composerTextValueAfterTranscription(original, ''), original);
      expect(
        composerTextValueAfterTranscription(
          const TextEditingValue(text: 'Keep this newline.\n'),
          'Next line.',
        ).text,
        'Keep this newline.\nNext line.',
      );
    },
  );

  test(
    'composer insertion replaces selection and preserves surrounding draft',
    () {
      const current = TextEditingValue(
        text: 'before OLD after',
        selection: TextSelection(baseOffset: 7, extentOffset: 10),
        composing: TextRange(start: 7, end: 10),
      );

      final inserted = composerTextValueAfterInsertion(current, 'MCP');

      expect(inserted.text, 'before MCP after');
      expect(inserted.selection, const TextSelection.collapsed(offset: 10));
      expect(inserted.composing, TextRange.empty);
    },
  );

  test('MCP insertion enforces the final UTF-8 composer limit', () {
    expect(
      directMcpInsertionFitsComposer(
        const TextEditingValue(text: 'draft'),
        'x' * (256 * 1024 - 5),
      ),
      isTrue,
    );
    expect(
      directMcpInsertionFitsComposer(
        const TextEditingValue(text: 'draft'),
        'é' * (128 * 1024),
      ),
      isFalse,
    );
  });

  test('MCP content native action is Direct-only', () {
    Iterable<String> actionIds(bool directMode) =>
        buildIosKeyboardAttachmentActions(
          l10n: AppLocalizationsEn(),
          attachmentAvailability: const ComposerOverflowAttachmentAvailability(
            mcpContent: true,
          ),
          hermesMode: false,
          directMode: directMode,
          webSearchAvailable: false,
          webSearchEnabled: false,
          imageGenerationAvailable: false,
          imageGenerationEnabled: false,
          availableTools: const [],
          selectedToolIds: const [],
          availableFilters: const [],
          selectedFilterIds: const [],
        ).map((action) => action.id);

    expect(
      actionIds(
        false,
      ).where((actionId) => actionId == ComposerOverflowActionIds.mcpContent),
      isEmpty,
    );
    expect(actionIds(true).single, ComposerOverflowActionIds.mcpContent);
  });

  test('Apple direct bindings expose local MCP tools', () {
    expect(
      directBindingSupportsLocalMcp(
        const DirectModelBinding(
          profileId: kApplePccProfileId,
          adapterKey: kApplePccAdapterKey,
          remoteModelId: kApplePccRemoteModelId,
        ),
      ),
      isTrue,
    );
    expect(
      directBindingSupportsLocalMcp(
        const DirectModelBinding(
          profileId: 'openai',
          adapterKey: kOpenAiCompatibleAdapterKey,
          remoteModelId: 'model',
        ),
      ),
      isTrue,
    );
  });

  test('direct send policy keeps on-device search beside MCP tools', () {
    // On-device search is another local tool, so it coexists with MCP.
    final apple = normalizeDirectToolSelectionForBinding(
      binding: const DirectModelBinding(
        profileId: kApplePccProfileId,
        adapterKey: kApplePccAdapterKey,
        remoteModelId: kApplePccRemoteModelId,
      ),
      webSearchMode: DirectWebSearchMode.onDevice,
      enableWebSearch: true,
      localMcpToolIds: const ['local_mcp:home'],
    );
    expect(apple.localMcpToolIds, ['local_mcp:home']);
    expect(apple.enableWebSearch, isTrue);

    // A provider-hosted search tool can't share a request with local tools.
    final openRouter = normalizeDirectToolSelectionForBinding(
      binding: const DirectModelBinding(
        profileId: 'openrouter',
        adapterKey: kOpenAiCompatibleAdapterKey,
        remoteModelId: 'model',
      ),
      webSearchMode: DirectWebSearchMode.providerHosted,
      enableWebSearch: true,
      localMcpToolIds: const ['local_mcp:home'],
    );
    expect(openRouter.localMcpToolIds, ['local_mcp:home']);
    expect(openRouter.enableWebSearch, isFalse);

    final noTools = normalizeDirectToolSelectionForBinding(
      binding: const DirectModelBinding(
        profileId: 'ollama',
        adapterKey: kOllamaAdapterKey,
        remoteModelId: 'gemma',
      ),
      webSearchMode: DirectWebSearchMode.unavailable,
      enableWebSearch: true,
      localMcpToolIds: const [],
    );
    expect(noTools.enableWebSearch, isFalse);
  });

  test('native composer glass uses non-animated cursor opacity', () {
    check(composerCursorOpacityAnimates(usesNativePlatformView: true))
        .equals(false);
    check(composerCursorOpacityAnimates(usesNativePlatformView: false))
        .equals(true);
  });

  test('iOS composer uses the native system menu whenever supported', () {
    check(
      composerUsesNativeSystemSelectionMenu(
        isIOS: true,
        systemMenuSupported: true,
      ),
    ).isTrue();
    check(
      composerUsesNativeSystemSelectionMenu(
        isIOS: true,
        systemMenuSupported: false,
      ),
    ).isFalse();
    check(
      composerUsesNativeSystemSelectionMenu(
        isIOS: false,
        systemMenuSupported: true,
      ),
    ).isFalse();
  });

  test(
    'native composer edit items remain stable across selection rebuilds',
    () {
      const defaults = <IOSSystemContextMenuItem>[
        IOSSystemContextMenuItemCopy(),
        IOSSystemContextMenuItemSelectAll(),
      ];

      final first = buildComposerSystemContextMenuItems(
        defaultItems: defaults,
        ensurePaste: true,
      );
      final second = buildComposerSystemContextMenuItems(
        defaultItems: defaults,
        ensurePaste: true,
      );

      expect(first, orderedEquals(second));
      expect(first.whereType<IOSSystemContextMenuItemCustom>(), isEmpty);
      expect(first[0], isA<IOSSystemContextMenuItemCopy>());
      expect(first[1], isA<IOSSystemContextMenuItemPaste>());
      expect(first[2], isA<IOSSystemContextMenuItemSelectAll>());
    },
  );

  test('native toolbar menu adapters preserve values, order, and state', () {
    String? selected;
    final action = buildConduitNativeToolbarMenuAction<String>(
      iosSymbol: 'ellipsis',
      accessibilityLabel: 'More',
      tintColor: Colors.black,
      items: const [
        AdaptivePopupMenuItem<String>(
          value: 'edit',
          label: 'Edit',
          icon: 'pencil',
          checked: true,
        ),
        AdaptivePopupMenuItem<String>(
          value: 'delete',
          label: 'Delete',
          icon: 'trash',
          enabled: false,
          isDestructive: true,
        ),
      ],
      onSelected: (value) => selected = value,
    );

    check(action).isNotNull();
    check(action!.menuItems.map((item) => item.label))
        .deepEquals(['Edit', 'Delete']);
    check(action.menuItems[0].isChecked).isTrue();
    check(action.menuItems[1].enabled).isFalse();
    check(action.menuItems[1].isDestructive).isTrue();
    action.menuItems[0].onSelected();
    check(selected).equals('edit');
  });

  test('native toolbar groups accept three shared actions', () {
    final actions = List.generate(
      3,
      (index) => ConduitNativeToolbarAction(
        iosSymbol: 'circle',
        accessibilityLabel: 'Action $index',
        onPressed: () {},
      ),
    );

    check(ConduitNativeToolbarActionGroup(actions: actions).actions).length
        .equals(3);
  });

  test('composer measurement style matches recording typography', () {
    final recordingStyle = ModernChatInput.debugComposerInputTextStyle(
      isRecording: true,
    );
    final idleStyle = ModernChatInput.debugComposerInputTextStyle(
      isRecording: false,
    );

    check(recordingStyle.fontWeight).equals(FontWeight.w500);
    check(recordingStyle.fontStyle).equals(FontStyle.italic);
    check(idleStyle.fontWeight).equals(FontWeight.w400);
    check(idleStyle.fontStyle).equals(FontStyle.normal);
  });

  test('OpenWebUI explicit attachment capability denials fail closed', () {
    final model = Model.fromJson({
      'id': 'text-only',
      'name': 'Text only',
      'info': {
        'meta': {
          'capabilities': {'vision': false, 'file_upload': false},
        },
      },
    });
    final container = ProviderContainer(
      overrides: [selectedModelProvider.overrideWithValue(model)],
    );
    addTearDown(container.dispose);

    expect(container.read(visionCapableModelsProvider), isEmpty);
    expect(container.read(fileUploadCapableModelsProvider), isEmpty);
  });

  test('direct file picking exposes local documents and supported images', () {
    final registry = DirectModelRegistry();
    final directModel = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'cloud',
        name: 'Ollama Cloud',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'https://ollama.com',
      ),
      [DirectRemoteModel(id: 'gemma3', isMultimodal: true)],
    ).single;

    final extensions = localFilePickerExtensionsForModel(directModel)!;
    expect(extensions, contains('png'));
    expect(extensions, contains('heic'));
    expect(extensions, contains('txt'));
    expect(extensions, contains('docx'));
    expect(extensions, isNot(contains('pdf')));
  });

  test('text-only direct file picking exposes documents but not images', () {
    final registry = DirectModelRegistry();
    final directModel = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'local',
        name: 'Local Ollama',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      ),
      [DirectRemoteModel(id: 'llama3', isMultimodal: false)],
    ).single;

    final extensions = localFilePickerExtensionsForModel(directModel)!;
    expect(extensions, contains('txt'));
    expect(extensions, contains('docx'));
    expect(extensions, isNot(contains('png')));
    expect(extensions, isNot(contains('heic')));
    expect(extensions, isNot(contains('pdf')));
  });

  test('OpenRouter direct file picking exposes bounded PDF inputs', () {
    final registry = DirectModelRegistry();
    final directModel = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'openrouter',
        name: 'OpenRouter',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: kOpenRouterApiBaseUrl,
      ),
      [DirectRemoteModel(id: 'anthropic/claude-sonnet-4')],
    ).single;

    final extensions = localFilePickerExtensionsForModel(directModel)!;

    expect(extensions, contains('pdf'));
    expect(directModel.capabilities?['web_search'], isTrue);
    expect(
      directModel.capabilities?['image_generation'],
      isTrue,
      reason: 'The OpenRouter Image API works with text-only parent models.',
    );
  });

  test('attachment panel matches the full IME footprint', () {
    expect(
      fallbackAttachmentPanelHeight(
        keyboardHeight: 300,
        bottomSafeInset: 24,
        retainedSafeAreaOverlap: 2,
        availableHeight: 800,
      ),
      278,
    );
    expect(
      fallbackAttachmentPanelHeight(
        keyboardHeight: 0,
        bottomSafeInset: 24,
        retainedSafeAreaOverlap: 2,
        availableHeight: 800,
      ),
      282,
    );
  });

  testWidgets('direct overflow does not load OpenWebUI user settings', (
    tester,
  ) async {
    final registry = DirectModelRegistry();
    final directModel = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'local-settings',
        name: 'Local Ollama',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      ),
      [DirectRemoteModel(id: 'llava', isMultimodal: true)],
    ).single;
    final api = _CountingUserSettingsApi();
    addTearDown(api.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(
            _FixedDiscoveryController.new,
          ),
          selectedModelProvider.overrideWithValue(directModel),
          apiServiceProvider.overrideWithValue(api),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(
            body: ComposerAttachmentKeyboard(onImageAttachment: _noop),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(api.userSettingsCalls, 0);
  });

  testWidgets("a server that moved personal connections to Tether offers its "
      "devices' tools and terminals, and no personal tool server", (
    tester,
  ) async {
    const device = '3f1c9a52-7d4e-4b8a-9c21-5e6f7a8b9c0d';
    final api = _CountingUserSettingsApi()
      ..settings = <String, dynamic>{
        'ui': <String, dynamic>{
          'toolServers': <dynamic>[
            <String, dynamic>{
              'url': 'https://saved-tools.example',
              'path': 'openapi.json',
              'config': <String, dynamic>{'enable': true},
              'info': <String, dynamic>{'name': 'Saved tide tools'},
            },
          ],
        },
      };
    addTearDown(api.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directModelRegistryProvider.overrideWithValue(DirectModelRegistry()),
          selectedModelProvider.overrideWithValue(
            const Model(id: 'server-model', name: 'Server model'),
          ),
          apiServiceProvider.overrideWithValue(api),
          personalConnectionsAccessProvider.overrideWithValue(
            const PersonalConnectionsAccess.blocked(
              PersonalConnectionsBlock.movedToTether,
            ),
          ),
          toolsListProvider.overrideWith(_DeviceTools.new),
          terminalAvailableServersProvider.overrideWith(
            (ref) async => [
              TerminalServerInfo(
                kind: TerminalServerKind.system,
                selectionId: 'tether:$device',
                systemServerId: 'tether:$device',
                baseUrl: Uri.parse('https://owui.example/api/v1/terminals/d'),
                name: 'Studio Mac',
              ),
            ],
          ),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: ComposerAttachmentKeyboard()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final l10n = AppLocalizationsEn();
    expect(find.text(l10n.composerYourDevices), findsOneWidget);
    expect(find.text('Studio Mac · Garage tools'), findsOneWidget);
    expect(find.text('Studio Mac'), findsOneWidget);
    expect(find.textContaining('saved-tools.example'), findsNothing);
  });

  for (final (state, tools) in <(String, ToolsList Function())>[
    ('fails', _FailingTools.new),
    ('is still loading', _LoadingTools.new),
  ]) {
    testWidgets("a device's terminal stays offered, still selected, while the "
        'tool list $state', (tester) async {
      const device = '3f1c9a52-7d4e-4b8a-9c21-5e6f7a8b9c0d';
      final api = _CountingUserSettingsApi();
      addTearDown(api.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(
              DirectModelRegistry(),
            ),
            selectedModelProvider.overrideWithValue(
              const Model(id: 'server-model', name: 'Server model'),
            ),
            apiServiceProvider.overrideWithValue(api),
            personalConnectionsAccessProvider.overrideWithValue(
              const PersonalConnectionsAccess.blocked(
                PersonalConnectionsBlock.movedToTether,
              ),
            ),
            toolsListProvider.overrideWith(tools),
            terminalAvailableServersProvider.overrideWith(
              (ref) async => [
                TerminalServerInfo(
                  kind: TerminalServerKind.system,
                  selectionId: 'tether:$device',
                  systemServerId: 'tether:$device',
                  baseUrl: Uri.parse('https://owui.example/api/v1/terminals/d'),
                  name: 'Studio Mac',
                ),
              ],
            ),
            selectedTerminalIdProvider.overrideWithValue('tether:$device'),
            userPermissionsProvider.overrideWith((ref) async => const {}),
            webSearchAvailableProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: ComposerAttachmentKeyboard()),
          ),
        ),
      );
      // The loading indicator never settles.
      await tester.pump();
      await tester.pump();

      final l10n = AppLocalizationsEn();
      expect(find.text(l10n.composerYourDevices), findsOneWidget);
      check(
        tester
            .widget<ToggleTile>(find.widgetWithText(ToggleTile, 'Studio Mac'))
            .selected,
      ).isTrue();
    });
  }

  testWidgets('saved tool servers stay offered while the server has not yet '
      'said whether it takes them, and follow its answer', (tester) async {
    final api = _CountingUserSettingsApi()
      ..settings = <String, dynamic>{
        'ui': <String, dynamic>{
          'toolServers': <dynamic>[
            <String, dynamic>{
              'url': 'https://saved-tools.example',
              'path': 'openapi.json',
              'config': <String, dynamic>{'enable': true},
              'info': <String, dynamic>{'name': 'Saved tide tools'},
            },
          ],
        },
      };
    addTearDown(api.dispose);
    // The saved servers are listed last, below the panel's usual height.
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final config = Completer<BackendConfig?>();
    final container = ProviderContainer(
      overrides: [
        directModelRegistryProvider.overrideWithValue(DirectModelRegistry()),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'server-model', name: 'Server model'),
        ),
        apiServiceProvider.overrideWithValue(api),
        backendConfigProvider.overrideWith(() => _HeldConfig(config.future)),
        personalConnectionsAccessProvider.overrideWith(
          (ref) => ref.watch(_accessProvider),
        ),
        toolsListProvider.overrideWith(_DeviceTools.new),
        terminalAvailableServersProvider.overrideWith(
          (ref) async => const <TerminalServerInfo>[],
        ),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: ComposerAttachmentKeyboard(height: 2400)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // The server's config is still on its way, so the refusal is not its.
    expect(find.textContaining('saved-tools.example'), findsWidgets);

    config.complete(const BackendConfig(serverId: 'test'));
    await tester.pumpAndSettle();
    expect(find.textContaining('saved-tools.example'), findsNothing);

    container
        .read(_accessProvider.notifier)
        .set(const PersonalConnectionsAccess.allowed());
    await tester.pumpAndSettle();
    expect(find.textContaining('saved-tools.example'), findsWidgets);
  });

  testWidgets('Apple direct overflow loads local MCP tools', (tester) async {
    final registry = DirectModelRegistry();
    final appleModel = registry.replaceProfileModels(
      DirectConnectionProfile.applePrivateCloudCompute(),
      [DirectRemoteModel(id: kApplePccRemoteModelId)],
    ).single;
    var toolLoads = 0;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directModelRegistryProvider.overrideWithValue(registry),
          selectedModelProvider.overrideWithValue(appleModel),
          directMcpToolsProvider.overrideWith((ref) async {
            toolLoads++;
            return const [Tool(id: 'local_mcp:home', name: 'Home MCP')];
          }),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: ComposerAttachmentKeyboard()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(toolLoads, 1);
    expect(find.text('Home MCP'), findsOneWidget);
  });

  testWidgets(
    'server-owned direct-like model keeps OpenWebUI attachment actions',
    (tester) async {
      const serverModel = Model(
        id: 'direct:server:bW9kZWw',
        name: 'Server-owned direct-like model',
        metadata: {'backend': 'direct'},
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(
              DirectModelRegistry(),
            ),
            directModelDiscoveryProvider.overrideWith(
              _FixedDiscoveryController.new,
            ),
            selectedModelProvider.overrideWithValue(serverModel),
            apiServiceProvider.overrideWithValue(null),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                onFileAttachment: () {},
                onServerFileAttachment: () {},
                onImageAttachment: () {},
                onCameraCapture: () {},
                onWebAttachment: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        directModelAcceptsImageInput(serverModel, DirectModelRegistry()),
        isTrue,
      );
      expect(
        tester
            .widget<TextField>(find.byType(TextField))
            .contentInsertionConfiguration,
        isNotNull,
      );

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();

      final sheet = tester.widget<ComposerAttachmentKeyboard>(
        find.byType(ComposerAttachmentKeyboard),
      );
      expect(sheet.onFileAttachment, isNotNull);
      expect(sheet.onServerFileAttachment, isNotNull);
      expect(sheet.onWebAttachment, isNotNull);
      expect(sheet.onImageAttachment, isNotNull);
      expect(sheet.onCameraCapture, isNotNull);
      expect(find.byType(BottomSheet), findsNothing);
      expect(
        find.byKey(const ValueKey('composer-attachment-keyboard')),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.close), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byType(ComposerAttachmentKeyboard), findsNothing);
      expect(find.byIcon(Icons.add), findsOneWidget);

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.close), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();

      expect(find.byType(ComposerAttachmentKeyboard), findsNothing);
      expect(find.byIcon(Icons.add), findsOneWidget);
    },
  );

  testWidgets('the attach panel is as tall as the keyboard it stands in '
      'for, however few its rows', (tester) async {
    tester.view.physicalSize = const Size(400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const serverModel = Model(id: 'server-model', name: 'Server model');

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directModelRegistryProvider.overrideWithValue(DirectModelRegistry()),
          directModelDiscoveryProvider.overrideWith(
            _FixedDiscoveryController.new,
          ),
          selectedModelProvider.overrideWithValue(serverModel),
          apiServiceProvider.overrideWithValue(null),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    // One tile and no rows: on main the panel shrank to them.
    final panel = find.byKey(const ValueKey('composer-attachment-keyboard'));
    final height = tester
        .widget<ComposerAttachmentKeyboard>(
          find.byType(ComposerAttachmentKeyboard),
        )
        .height;
    expect(height, 320);
    expect(tester.getSize(panel).height, height);
  });

  testWidgets(
    'managed Android replacement keeps composer fixed while swapping panels',
    (tester) async {
      final keyboardInset = ValueNotifier<double>(300);
      addTearDown(keyboardInset.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(
              DirectModelRegistry(),
            ),
            directModelDiscoveryProvider.overrideWith(
              _FixedDiscoveryController.new,
            ),
            selectedModelProvider.overrideWithValue(
              const Model(id: 'server-model', name: 'Server model'),
            ),
            apiServiceProvider.overrideWithValue(null),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ValueListenableBuilder<double>(
              valueListenable: keyboardInset,
              builder: (context, inset, _) => MediaQuery(
                data: MediaQueryData(
                  size: const Size(400, 800),
                  viewInsets: EdgeInsets.only(bottom: inset),
                  viewPadding: const EdgeInsets.only(bottom: 24),
                ),
                child: Scaffold(
                  resizeToAvoidBottomInset: false,
                  body: Stack(
                    children: [
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: ModernChatInput(
                          managesSystemKeyboardInset: true,
                          onSendMessage: (_) {},
                          onFileAttachment: () {},
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byType(TextField));
      await tester.pump();
      final originalTop = tester.getTopLeft(find.byType(TextField)).dy;

      await tester.tap(find.byIcon(Icons.add));
      await tester.pump();
      expect(tester.getTopLeft(find.byType(TextField)).dy, originalTop);

      keyboardInset.value = 0;
      await tester.pump();
      expect(tester.getTopLeft(find.byType(TextField)).dy, originalTop);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      expect(find.byType(ComposerAttachmentKeyboard), findsOneWidget);
      expect(tester.getTopLeft(find.byType(TextField)).dy, originalTop);

      keyboardInset.value = 150;
      await tester.pump();
      expect(find.byType(ComposerAttachmentKeyboard), findsOneWidget);
      expect(tester.getTopLeft(find.byType(TextField)).dy, originalTop);

      keyboardInset.value = 300;
      await tester.pump();
      await tester.pump();
      expect(find.byType(ComposerAttachmentKeyboard), findsNothing);
      expect(tester.getTopLeft(find.byType(TextField)).dy, originalTop);
    },
  );

  testWidgets(
    'fallback attachment panel receives callbacks for vision direct models',
    (tester) async {
      final registry = DirectModelRegistry();
      final directModel = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'local',
          name: 'Local Ollama',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://localhost:11434',
        ),
        [DirectRemoteModel(id: 'llava', isMultimodal: true)],
      ).single;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(registry),
            directModelDiscoveryProvider.overrideWith(
              _FixedDiscoveryController.new,
            ),
            selectedModelProvider.overrideWithValue(directModel),
            apiServiceProvider.overrideWithValue(null),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                onFileAttachment: () {},
                onServerFileAttachment: () {},
                onImageAttachment: () {},
                onCameraCapture: () {},
                onWebAttachment: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.contentInsertionConfiguration, isNotNull);

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();

      final sheet = tester.widget<ComposerAttachmentKeyboard>(
        find.byType(ComposerAttachmentKeyboard),
      );
      expect(sheet.onFileAttachment, isNotNull);
      expect(sheet.onServerFileAttachment, isNull);
      expect(sheet.onWebAttachment, isNull);
      expect(sheet.onImageAttachment, isNotNull);
      expect(sheet.onCameraCapture, isNotNull);
      expect(find.text('Files'), findsOneWidget);
      expect(find.text('Photos'), findsOneWidget);
      expect(find.text('Camera'), findsOneWidget);
      expect(find.text('Server Files'), findsNothing);
      expect(find.text('Web Page'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'attachment keyboard remains usable at narrow width and large text',
    (tester) async {
      tester.view.physicalSize = const Size(320, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const serverModel = Model(id: 'server-model', name: 'Server model');

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(
              DirectModelRegistry(),
            ),
            directModelDiscoveryProvider.overrideWith(
              _FixedDiscoveryController.new,
            ),
            selectedModelProvider.overrideWithValue(serverModel),
            apiServiceProvider.overrideWithValue(null),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(1.4)),
              child: child!,
            ),
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                onFileAttachment: () {},
                onServerFileAttachment: () {},
                onImageAttachment: () {},
                onCameraCapture: () {},
                onWebAttachment: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('composer-attachment-action-grid')),
        findsOneWidget,
      );
      expect(find.byType(BottomSheet), findsNothing);
    },
  );

  testWidgets('the + button is named for attaching, then for the keyboard', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const serverModel = Model(id: 'server-model', name: 'Server model');

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directModelRegistryProvider.overrideWithValue(DirectModelRegistry()),
          directModelDiscoveryProvider.overrideWith(
            _FixedDiscoveryController.new,
          ),
          selectedModelProvider.overrideWithValue(serverModel),
          apiServiceProvider.overrideWithValue(null),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.4)),
            child: child!,
          ),
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: () {},
              onServerFileAttachment: () {},
              onImageAttachment: () {},
              onCameraCapture: () {},
              onWebAttachment: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final handle = tester.ensureSemantics();
    expect(find.bySemanticsLabel('Add Attachment'), findsOneWidget);
    expect(find.bySemanticsLabel('More'), findsNothing);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    // Every tile fits the 320 pt width at large text: none is cut off.
    final grid = find.byKey(const ValueKey('composer-attachment-action-grid'));
    expect(grid, findsOneWidget);
    for (final label in [
      'Files',
      'Server Files',
      'Photos',
      'Camera',
      'Web Page',
    ]) {
      final tile = find.descendant(of: grid, matching: find.text(label));
      expect(tile, findsOneWidget, reason: label);
      expect(tester.getRect(tile).right, lessThanOrEqualTo(320), reason: label);
    }
    // Opened without the keyboard, the panel's button just closes it.
    expect(find.bySemanticsLabel('Close'), findsOneWidget);
    expect(find.bySemanticsLabel('Show Keyboard'), findsNothing);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Add Attachment'), findsOneWidget);

    // Opened from the keyboard, it brings the keyboard back.
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Show Keyboard'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('text-only direct models expose files but hide image actions', (
    tester,
  ) async {
    final registry = DirectModelRegistry();
    final directModel = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'local-text',
        name: 'Local Ollama',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      ),
      [DirectRemoteModel(id: 'llama3', isMultimodal: false)],
    ).single;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(
            _FixedDiscoveryController.new,
          ),
          selectedModelProvider.overrideWithValue(directModel),
          apiServiceProvider.overrideWithValue(null),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: () {},
              onServerFileAttachment: () {},
              onImageAttachment: () {},
              onCameraCapture: () {},
              onWebAttachment: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(directModelAcceptsImageInput(directModel, registry), isFalse);
    expect(
      shouldShowComposerOverflowButton(
        isHermesComposer: false,
        isDirectComposer: true,
        directSupportsImages: false,
        directHasOverflowActions: true,
      ),
      isTrue,
    );
    final textField = tester.widget<TextField>(find.byType(TextField));
    expect(textField.contentInsertionConfiguration, isNull);
    expect(find.byIcon(Icons.add), findsOneWidget);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    final sheet = tester.widget<ComposerAttachmentKeyboard>(
      find.byType(ComposerAttachmentKeyboard),
    );
    expect(sheet.onFileAttachment, isNotNull);
    expect(sheet.onServerFileAttachment, isNull);
    expect(sheet.onImageAttachment, isNull);
    expect(sheet.onCameraCapture, isNull);
    expect(find.text('Files'), findsOneWidget);
    expect(find.text('Photos'), findsNothing);
    expect(find.text('Camera'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'attachment keyboard preserves composer focus and restores the IME path',
    (tester) async {
      final registry = DirectModelRegistry();
      final directModel = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'focused-direct',
          name: 'Ollama Cloud',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'https://ollama.com',
        ),
        [
          DirectRemoteModel(
            id: 'gemma3',
            capabilities: const {'ollama_cloud': true, 'web_search': true},
          ),
        ],
      ).single;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(registry),
            directModelDiscoveryProvider.overrideWith(
              _FixedDiscoveryController.new,
            ),
            selectedModelProvider.overrideWithValue(directModel),
            apiServiceProvider.overrideWithValue(null),
            webSearchAvailableProvider.overrideWithValue(true),
            imageGenerationAvailableProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                onFileAttachment: () {},
                onImageAttachment: () {},
                onCameraCapture: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byType(TextField));
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus,
        isTrue,
      );

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();

      expect(find.byType(ComposerAttachmentKeyboard), findsOneWidget);
      expect(find.text('Files'), findsOneWidget);
      expect(find.text('Photos'), findsNothing);
      expect(find.text('Camera'), findsNothing);
      expect(find.text('Web Search'), findsOneWidget);
      // Toggle rows show their state with a trailing switch.
      bool webSearchSwitchOn() => tester
          .widget<AdaptiveSwitch>(
            find.descendant(
              of: find.widgetWithText(ToggleTile, 'Web Search'),
              matching: find.byType(AdaptiveSwitch),
            ),
          )
          .value;
      expect(webSearchSwitchOn(), isFalse);
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus,
        isTrue,
      );

      await tester.tap(find.text('Web Search'));
      await tester.pump();
      expect(webSearchSwitchOn(), isTrue);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();

      expect(find.byType(ComposerAttachmentKeyboard), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus,
        isTrue,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'vision direct model with no image callbacks hides empty overflow',
    (tester) async {
      final registry = DirectModelRegistry();
      final directModel = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'local-no-callbacks',
          name: 'Local Ollama',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://localhost:11434',
        ),
        [DirectRemoteModel(id: 'llava', isMultimodal: true)],
      ).single;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(registry),
            directModelDiscoveryProvider.overrideWith(
              _FixedDiscoveryController.new,
            ),
            selectedModelProvider.overrideWithValue(directModel),
            apiServiceProvider.overrideWithValue(null),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
          ),
        ),
      );
      await tester.pump();

      expect(directModelAcceptsImageInput(directModel, registry), isTrue);
      expect(find.byIcon(Icons.add), findsNothing);
      expect(find.byType(ComposerAttachmentKeyboard), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('covered composer removes its light-only surface shadow', (
    tester,
  ) async {
    Finder composerSurfaceShadow() => find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byWidgetPredicate((widget) {
        if (widget case DecoratedBox(
          decoration: final BoxDecoration decoration,
        )) {
          return decoration.boxShadow?.any(
                (shadow) => shadow.color == const Color(0x18000000),
              ) ??
              false;
        }
        return false;
      }),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (nestedContext) => Scaffold(
                body: Column(
                  children: [
                    Expanded(child: ModernChatInput(onSendMessage: (_) {})),
                    TextButton(
                      onPressed: () => ThemedSheets.showRoundedPage<void>(
                        context: nestedContext,
                        builder: (_) => const SizedBox.expand(),
                      ),
                      child: const Text('Open sheet'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(composerSurfaceShadow(), findsOneWidget);

    await tester.tap(find.text('Open sheet'));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(composerSurfaceShadow(), findsNothing);

    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    expect(ThemedSheets.hasActiveSheet, isFalse);
  });

  testWidgets('focus stays compact until the composer becomes multiline', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: _noop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    const compactShellKey = ValueKey('compact-composer-shell');
    const expandedShellKey = ValueKey('expanded-composer-shell');
    const expandedInputKey = ValueKey('composer-expanded-input');
    const expandedButtonsKey = ValueKey('composer-expanded-buttons');
    const quickPillsKey = ValueKey('composer-quick-pills');

    expect(find.byKey(compactShellKey), findsOneWidget);
    expect(find.byKey(expandedShellKey), findsNothing);

    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.pump();

    final composerField = tester.widget<TextField>(find.byType(TextField));
    expect(composerField.focusNode?.hasFocus, isTrue);
    expect(find.byKey(compactShellKey), findsOneWidget);
    expect(find.byKey(expandedShellKey), findsNothing);

    await tester.enterText(find.byType(TextField), 'first line\nsecond line');
    await tester.pump();
    await tester.pump();

    expect(find.byKey(compactShellKey), findsNothing);
    expect(find.byKey(expandedShellKey), findsOneWidget);
    expect(find.byKey(expandedInputKey), findsOneWidget);
    expect(find.byKey(expandedButtonsKey), findsOneWidget);
    expect(find.byKey(quickPillsKey), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('composer-expand-button')),
      findsNothing,
    );

    await tester.enterText(
      find.byType(TextField),
      'first line\nsecond line\nthird line\nfourth line',
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey<String>('composer-expand-button')),
      findsOneWidget,
    );

    final inputInsets = tester
        .widget<Padding>(find.byKey(expandedInputKey))
        .padding
        .resolve(TextDirection.ltr);
    final actionInsets = tester
        .widget<Padding>(find.byKey(expandedButtonsKey))
        .padding
        .resolve(TextDirection.ltr);
    expect(inputInsets.left, 8);
    expect(inputInsets.right, 8);
    expect(actionInsets.left, 8);
    expect(actionInsets.right, 8);

    await tester.enterText(find.byType(TextField), 'single line');
    await tester.pump();
    await tester.pump();

    expect(find.byKey(compactShellKey), findsOneWidget);
    expect(find.byKey(expandedShellKey), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus,
      isTrue,
    );
  });

  testWidgets('iOS 26 plain composer actions stay Flutter-rendered', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(
      find.byType(TextField),
      'first line\nsecond line\nthird line\nfourth line',
    );
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final expandButton = find.byKey(
      const ValueKey<String>('composer-expand-button'),
    );
    expect(
      find.descendant(of: expandButton, matching: find.byType(AdaptiveButton)),
      findsNothing,
    );
    expect(
      tester
          .widget<ConduitSystemAdaptiveIcon>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('composer-expand-button')),
              matching: find.byType(ConduitSystemAdaptiveIcon),
            ),
          )
          .size,
      IconSize.large,
    );
    expect(tester.getSize(expandButton), const Size.square(32));
    final overflowButton = tester.widget<AdaptiveButton>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('composer-overflow-button')),
        matching: find.byType(AdaptiveButton),
      ),
    );
    expect(overflowButton.sfSymbol, isNull);
    expect(
      tester
          .widget<ConduitSystemAdaptiveIcon>(
            find.descendant(
              of: find.byKey(
                const ValueKey<String>('composer-overflow-button'),
              ),
              matching: find.byType(ConduitSystemAdaptiveIcon),
            ),
          )
          .size,
      IconSize.large,
    );
    final expandRect = tester.getRect(
      find.byKey(const ValueKey<String>('composer-expand-button')),
    );
    final inputRect = tester.getRect(
      find.byKey(const ValueKey<String>('composer-expanded-input')),
    );
    final textFieldRect = tester.getRect(find.byType(TextField));
    expect(
      find.byKey(const ValueKey<String>('composer-expand-row')),
      findsNothing,
    );
    expect(expandRect.top, inputRect.top + Spacing.sm + Spacing.xs);
    expect(textFieldRect.right, lessThanOrEqualTo(expandRect.left));
  });

  testWidgets('iOS 26 composer preserves native surfaces across layout swaps', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();

    final shellElement = tester.element(
      find.byKey(const ValueKey<String>('composer-native-shell')),
    );
    final backdropElement = tester.element(
      find.byKey(const ValueKey<String>('composer-native-glass-backdrop')),
    );

    await tester.enterText(
      find.byType(TextField),
      'first line\nsecond line\nthird line\nfourth line',
    );
    await tester.pump();
    await tester.pump();

    expect(
      tester.element(
        find.byKey(const ValueKey<String>('composer-native-shell')),
      ),
      same(shellElement),
    );
    expect(
      tester.element(
        find.byKey(const ValueKey<String>('composer-native-glass-backdrop')),
      ),
      same(backdropElement),
    );
    expect(
      find.byKey(const ValueKey<String>('expanded-composer-shell')),
      findsOneWidget,
    );
  });

  testWidgets('iOS 26 Send is a monochrome Flutter disc, not tinted glass', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    final sent = <String>[];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: sent.add)),
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();

    final send = find.byKey(const ValueKey<String>('primary-btn-send'));
    Finder disc() => find.descendant(
      of: send,
      matching: find.byType(ComposerProminentButton),
    );
    // UIKit's prominent glass highlight took the system accent; the disc is
    // drawn in Flutter, in the theme's monochrome primary.
    expect(
      find.descendant(of: send, matching: find.byType(AdaptiveButton)),
      findsNothing,
    );
    final state = tester.state(disc());
    check(tester.getSize(send)).equals(const Size.square(TouchTarget.minimum));

    // Unrelated rebuilds keep the same control.
    await tester.enterText(find.byType(TextField), 'Hello there');
    await tester.pump();
    expect(tester.state(disc()), same(state));

    await tester.tap(send);
    await tester.pump();
    check(sent).deepEquals(['Hello there']);
  });

  testWidgets('pre-iOS 26 composer uses 24pt Cupertino add and close glyphs', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    PlatformUiCapabilities.debugNativeIOS26Override = false;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();

    final overflowButton = find.byKey(
      const ValueKey<String>('composer-overflow-button'),
    );
    expect(
      tester.widget<Icon>(find.byIcon(CupertinoIcons.add)).size,
      IconSize.large,
    );
    expect(
      tester.getSize(overflowButton),
      const Size.square(TouchTarget.minimum),
    );

    await tester.tap(overflowButton);
    await tester.pump();

    expect(
      tester.widget<Icon>(find.byIcon(CupertinoIcons.xmark)).size,
      IconSize.large,
    );
    expect(
      tester.getSize(overflowButton),
      const Size.square(TouchTarget.minimum),
    );
  });

  testWidgets('accessibility text sizing uses the two-tier composer', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('compact-composer-shell')), findsNothing);
    expect(
      find.byKey(const ValueKey('expanded-composer-shell')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a wrapped empty-state placeholder expands the composer', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              placeholder: 'Ask Conduit about a detailed multilingual question',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('compact-composer-shell')), findsNothing);
    expect(
      find.byKey(const ValueKey('expanded-composer-shell')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a new placeholder re-lays out an empty composer', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    // Wide enough for "Ask Conduit" in the test font, which draws every
    // character a full em wide.
    tester.view.physicalSize = const Size(480, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    // With the setting on, the chat's placeholder names its model: turning
    // the setting on or off, or switching models, swaps it while the field
    // stays empty and its width stays the same. Null is the setting off.
    Future<void> show(String? placeholder) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [apiServiceProvider.overrideWithValue(null)],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                placeholder: placeholder,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    final compact = find.byKey(const ValueKey('compact-composer-shell'));
    final expanded = find.byKey(const ValueKey('expanded-composer-shell'));

    await show(null);
    expect(compact, findsOneWidget);

    // Turned on, for a model whose name wraps.
    await show('Ask Conduit about a detailed multilingual question');
    expect(compact, findsNothing);
    expect(expanded, findsOneWidget);

    // Another model, whose name fits.
    await show('Ask Fox');
    expect(compact, findsOneWidget);

    await show('Ask Conduit about a detailed multilingual question');
    expect(expanded, findsOneWidget);

    // Turned off again.
    await show(null);
    expect(compact, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final placeholder in <String?>[null, 'Ask GPT-5 mini']) {
    testWidgets('the expanded editor rests on the composer\'s placeholder '
        '(${placeholder ?? 'setting off'})', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [apiServiceProvider.overrideWithValue(null)],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                placeholder: placeholder,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // A long draft shows the expand button; the Flutter sheet opens.
      await tester.enterText(
        find.byType(EditableText),
        'First line\nSecond line\nThird line\nFourth line',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byKey(const ValueKey('composer-expand-button')));
      await tester.pumpAndSettle();
      final sheet = find.byType(ExpandedTextEditorSheet);
      expect(sheet, findsOneWidget);

      // Emptied, the editor rests on the composer's placeholder: "Ask
      // Conduit" with the setting off, the model's name with it on.
      final hint = placeholder ?? 'Ask Conduit';
      final field = find.descendant(
        of: sheet,
        matching: find.byType(TextField),
      );
      await tester.enterText(field, '');
      await tester.pump();
      expect(tester.widget<TextField>(field).decoration?.hintText, hint);
      expect(
        find.descendant(of: sheet, matching: find.text(hint)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets('a visually wrapped second line expands the composer', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();

    const wrappedText = 'A focused message wraps onto line two';
    expect(wrappedText.length, lessThan(51));

    final editable = tester.widget<EditableText>(find.byType(EditableText));
    final editableContext = tester.element(find.byType(EditableText));
    final textPainter = TextPainter(
      text: TextSpan(text: wrappedText, style: editable.style),
      textDirection: Directionality.of(editableContext),
      textScaler: MediaQuery.textScalerOf(editableContext),
      maxLines: 2,
    );
    try {
      textPainter.layout(
        maxWidth: tester.getSize(find.byType(EditableText)).width,
      );
      expect(textPainter.computeLineMetrics().length, 2);
    } finally {
      textPainter.dispose();
    }

    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), wrappedText);
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('compact-composer-shell')), findsNothing);
    expect(
      find.byKey(const ValueKey('expanded-composer-shell')),
      findsOneWidget,
    );
  });

  testWidgets('unchanged draft reflows when the composer width changes', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();

    const compactShellKey = ValueKey('compact-composer-shell');
    const expandedShellKey = ValueKey('expanded-composer-shell');
    const wrappedText = 'A focused message wraps onto line two';

    await tester.enterText(find.byType(TextField), wrappedText);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(compactShellKey), findsOneWidget);
    expect(find.byKey(expandedShellKey), findsNothing);

    tester.view.physicalSize = const Size(320, 800);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(compactShellKey), findsNothing);
    expect(find.byKey(expandedShellKey), findsOneWidget);

    tester.view.physicalSize = const Size(1000, 800);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(compactShellKey), findsOneWidget);
    expect(find.byKey(expandedShellKey), findsNothing);
  });

  testWidgets('compact composer uses symmetric horizontal insets', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: _noop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final compactInsets = tester
        .widget<Container>(
          find.byKey(const ValueKey('compact-composer-content')),
        )
        .padding!
        .resolve(TextDirection.ltr);

    expect(compactInsets.left, 8);
    expect(compactInsets.right, 8);

    final compactShell = find.byKey(const ValueKey('compact-composer-shell'));
    final overflowButton = find.byKey(
      const ValueKey('composer-overflow-button'),
    );
    expect(
      find.descendant(of: compactShell, matching: overflowButton),
      findsOneWidget,
    );

    final shellRect = tester.getRect(compactShell);
    final viewWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    expect(shellRect.left, 16);
    expect(viewWidth - shellRect.right, 16);

    final overflowCenter = tester.getCenter(find.byIcon(Icons.add));
    final primaryCenter = tester.getCenter(
      find.byKey(const ValueKey('primary-btn-send-muted')),
    );
    expect(
      overflowCenter.dx - shellRect.left,
      closeTo(shellRect.right - primaryCenter.dx, 0.01),
    );

    await tester.enterText(find.byType(TextField), 'Hi');
    await tester.pump();

    final fieldRect = tester.getRect(find.byType(TextField));
    final overflowRect = tester.getRect(overflowButton);
    final activePrimaryRect = tester.getRect(
      find.byKey(const ValueKey('primary-btn-send')),
    );
    expect(fieldRect.left - overflowRect.right, Spacing.xs);
    expect(activePrimaryRect.left - fieldRect.right, Spacing.xs);
  });

  testWidgets('composer action row stays anchored when it expands', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: _noop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'single line');
    await tester.pump();
    await tester.pump();

    final compactPrimaryCenter = tester.getCenter(
      find.byKey(const ValueKey('primary-btn-send')),
    );
    final compactOverflowCenter = tester.getCenter(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    final compactShellRect = tester.getRect(
      find.byKey(const ValueKey('compact-composer-shell')),
    );
    final compactShellBottom = compactShellRect.bottom;

    expect(compactShellRect.height, TouchTarget.minimum);
    expect(compactPrimaryCenter.dy, compactShellRect.center.dy);
    expect(compactOverflowCenter.dy, compactShellRect.center.dy);

    await tester.enterText(find.byType(TextField), 'first line\nsecond line');
    await tester.pump();
    await tester.pump();

    final expandedPrimaryCenter = tester.getCenter(
      find.byKey(const ValueKey('primary-btn-send')),
    );
    final expandedOverflowCenter = tester.getCenter(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    final expandedShellBottom = tester
        .getRect(find.byKey(const ValueKey('expanded-composer-shell')))
        .bottom;

    expect(expandedPrimaryCenter.dx, compactPrimaryCenter.dx);
    expect(expandedOverflowCenter.dx, compactOverflowCenter.dx);
    expect(
      expandedShellBottom - expandedPrimaryCenter.dy,
      compactShellBottom - compactPrimaryCenter.dy,
    );
    expect(
      expandedShellBottom - expandedOverflowCenter.dy,
      compactShellBottom - compactOverflowCenter.dy,
    );
  });

  testWidgets('Save as Note lives in the + panel while there is a draft, '
      'as the Chats setting allows', (tester) async {
    Widget input(bool showNotes) => ProviderScope(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        notesFeatureEnabledProvider.overrideWith(
          _EnabledNotesFeatureNotifier.new,
        ),
        appSettingsProvider.overrideWithValue(
          AppSettings(showComposerNotesButton: showNotes),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ModernChatInput(onSendMessage: (_) {}, onFileAttachment: _noop),
        ),
      ),
    );
    final row = find.byKey(const ValueKey('composer-save-draft-as-note'));

    await tester.pumpWidget(input(true));
    await tester.enterText(find.byType(TextField), 'Paper\nlantern');
    await tester.pump();
    await tester.pump();
    // Send keeps the trailing slot to itself: no glyph beside it.
    expect(find.byKey(const ValueKey('create-draft-note-button')), findsNothing);
    expect(find.byIcon(Icons.note_add_outlined), findsNothing);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);
    expect(
      find.descendant(of: row, matching: find.text('Save as Note')),
      findsOneWidget,
    );

    // The setting turns the command off and leaves the draft alone.
    await tester.pumpWidget(input(false));
    await tester.pump();
    expect(row, findsNothing);
    expect(find.text('Paper\nlantern'), findsOneWidget);
    expect(find.byKey(const ValueKey('primary-btn-send')), findsOneWidget);

    await tester.pumpWidget(input(true));
    await tester.pump();
    expect(row, findsOneWidget);
  });

  test('the native panel offers Save as Note on every backend, only with a '
      'draft', () {
    final l10n = AppLocalizationsEn();
    List<String> ids({
      required bool hermes,
      required bool direct,
      required bool draftNote,
    }) => buildIosKeyboardAttachmentActions(
      l10n: l10n,
      attachmentAvailability: const ComposerOverflowAttachmentAvailability(
        file: true,
        photo: true,
        camera: true,
      ),
      hermesMode: hermes,
      directMode: direct,
      webSearchAvailable: false,
      webSearchEnabled: false,
      imageGenerationAvailable: false,
      imageGenerationEnabled: false,
      availableTools: const [],
      selectedToolIds: const [],
      availableFilters: const [],
      selectedFilterIds: const [],
      draftNoteAvailable: draftNote,
    ).map((action) => action.id).toList();

    for (final (hermes, direct) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      expect(
        ids(hermes: hermes, direct: direct, draftNote: true),
        contains(ComposerOverflowActionIds.saveDraftAsNote),
      );
      expect(
        ids(hermes: hermes, direct: direct, draftNote: false),
        isNot(contains(ComposerOverflowActionIds.saveDraftAsNote)),
      );
    }
  });

  testWidgets('secondary composer actions use plain icon buttons', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          notesFeatureEnabledProvider.overrideWith(
            _EnabledNotesFeatureNotifier.new,
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: _noop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    AdaptiveButton actionButton(Finder ancestor) => tester.widget(
      find.descendant(of: ancestor, matching: find.byType(AdaptiveButton)),
    );

    expect(
      actionButton(find.byKey(const ValueKey('composer-overflow-button')))
          .style,
      AdaptiveButtonStyle.plain,
    );

    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Draft\nnote');
    await tester.pump();
    await tester.pump();

    // While drafting, Send stands alone at the trailing edge; Save as Note
    // is in the + panel.
    expect(
      find.byKey(const ValueKey('create-draft-note-button')),
      findsNothing,
    );
    expect(
      actionButton(find.byKey(const ValueKey('composer-overflow-button')))
          .style,
      AdaptiveButtonStyle.plain,
    );
  });

  testWidgets('composer controls use the standard icon extent', (tester) async {
    final semanticsHandle = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            voiceInputAvailableProvider.overrideWith((_) async => true),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                onFileAttachment: _noop,
                onVoiceCall: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final addIcon = tester.widget<Icon>(find.byIcon(Icons.add));
      final micIcon = tester.widget<Icon>(find.byIcon(Icons.mic));
      final voiceIcon = tester.widget<Icon>(find.byIcon(Icons.graphic_eq));
      expect(addIcon.size, 28);
      expect(micIcon.size, IconSize.large);
      expect(voiceIcon.size, IconSize.medium);

      final addButton = find.byKey(
        const ValueKey<String>('composer-overflow-button'),
      );
      final micButton = find.byKey(
        const ValueKey<String>('composer-dictation-start'),
      );
      expect(tester.getSize(addButton), tester.getSize(micButton));
      expect(tester.getSize(addButton), const Size.square(TouchTarget.minimum));
      final voiceTarget = find.byKey(
        const ValueKey<String>('primary-btn-voice-call'),
      );
      expect(
        tester.getSize(voiceTarget),
        const Size.square(TouchTarget.minimum),
      );
      expect(
        tester
            .getSemantics(voiceTarget)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );
      final micGlyphRect = tester.getRect(find.byIcon(Icons.mic));
      final voiceVisualRect = tester.getRect(
        find.descendant(of: voiceTarget, matching: find.byType(AdaptiveButton)),
      );
      expect(voiceVisualRect.left - micGlyphRect.right, 12);
      expect(
        tester.getSize(
          find.descendant(
            of: voiceTarget,
            matching: find.byType(AdaptiveButton),
          ),
        ),
        const Size.square(32),
      );

      await tester.enterText(find.byType(TextField), 'Hello');
      await tester.pump();

      final sendIcon = tester.widget<Icon>(
        find.byIcon(Icons.arrow_upward_rounded),
      );
      expect(sendIcon.size, IconSize.medium);
      final sendTarget = find.byKey(const ValueKey('primary-btn-send'));
      expect(
        tester.getSize(sendTarget),
        const Size.square(TouchTarget.minimum),
      );
      expect(
        tester.getSize(
          find.descendant(
            of: sendTarget,
            matching: find.byType(AdaptiveButton),
          ),
        ),
        const Size.square(32),
      );
    } finally {
      semanticsHandle.dispose();
    }
  });

  testWidgets('overflow close control keeps its compact size when expanded', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              onFileAttachment: _noop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final overflowButton = find.byKey(
      const ValueKey<String>('composer-overflow-button'),
    );
    final addControlSize = tester.getSize(overflowButton);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    final compactCloseControlSize = tester.getSize(overflowButton);
    final compactCloseGlyphSize = tester
        .widget<Icon>(find.byIcon(Icons.close))
        .size;
    expect(compactCloseGlyphSize, 28);
    expect(compactCloseControlSize, addControlSize);

    await tester.enterText(find.byType(TextField), 'first line\nsecond line');
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey('expanded-composer-shell')),
      findsOneWidget,
    );
    expect(tester.getSize(overflowButton), compactCloseControlSize);
    expect(
      tester.widget<Icon>(find.byIcon(Icons.close)).size,
      compactCloseGlyphSize,
    );
  });

  testWidgets('explicit quick-pill selection keeps pill composer visible', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          appSettingsProvider.overrideWith(_QuickPillAppSettingsNotifier.new),
          webSearchAvailableProvider.overrideWithValue(true),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey('expanded-composer-shell')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('composer-quick-pills')), findsOneWidget);
    expect(find.text('Web'), findsOneWidget);
  });

  testWidgets('a single quick pill paints no overflow cue (issue #745)', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          appSettingsProvider.overrideWith(_QuickPillAppSettingsNotifier.new),
          webSearchAvailableProvider.overrideWithValue(true),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();

    // The pill row has room to spare, so the trailing cue must not paint. It
    // used to draw the page background over the composer surface, which read
    // as a black square next to the mic.
    final fade = find.byType(HorizontalOverflowFade);
    expect(fade, findsOneWidget);
    expect(
      find.descendant(of: fade, matching: find.byType(ShaderMask)),
      findsNothing,
    );
    check(
      tester
          .widgetList<DecoratedBox>(
            find.descendant(of: fade, matching: find.byType(DecoratedBox)),
          )
          .map((box) => box.decoration)
          .whereType<BoxDecoration>()
          .where((decoration) => decoration.gradient != null),
    ).isEmpty();
  });
}

final class _QuickPillAppSettingsNotifier extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(quickPills: ['web']);
}

final class _EnabledNotesFeatureNotifier extends NotesFeatureEnabledNotifier {
  @override
  bool build() => true;
}

final class _FixedDiscoveryController extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

void _noop() {}

final class _CountingUserSettingsApi extends ApiService {
  _CountingUserSettingsApi._(this._workerManager)
    : super(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'https://example.test',
        ),
        workerManager: _workerManager,
      );

  factory _CountingUserSettingsApi() =>
      _CountingUserSettingsApi._(WorkerManager());

  final WorkerManager _workerManager;
  int userSettingsCalls = 0;
  Map<String, dynamic> settings = const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async {
    userSettingsCalls++;
    return settings;
  }

  @override
  void dispose() {
    super.dispose();
    _workerManager.dispose();
  }
}

/// The server's tools: one of the server's own and one a Tether device
/// offers, as Open WebUI 0.13.4 names them.
final class _DeviceTools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[
    Tool(id: 'tide_lookup', name: 'Tide lookup'),
    Tool(
      id: 'server:tether:3f1c9a52-7d4e-4b8a-9c21-5e6f7a8b9c0d:garage_tools',
      name: 'Studio Mac · Garage tools',
    ),
  ];
}

final class _FailingTools extends ToolsList {
  @override
  Future<List<Tool>> build() async => throw StateError('tools unreachable');
}

final class _LoadingTools extends ToolsList {
  @override
  Future<List<Tool>> build() => Completer<List<Tool>>().future;
}

/// The server's config, answered only once [config] completes.
final class _HeldConfig extends BackendConfigNotifier {
  _HeldConfig(this.config);

  final Future<BackendConfig?> config;

  @override
  Future<BackendConfig?> build() => config;
}

/// Whether the account may use personal connections, as a test sets it;
/// refused as a server that has not switched them on until then.
final _accessProvider = NotifierProvider<_Access, PersonalConnectionsAccess>(
  _Access.new,
);

final class _Access extends Notifier<PersonalConnectionsAccess> {
  @override
  PersonalConnectionsAccess build() => const PersonalConnectionsAccess.blocked(
    PersonalConnectionsBlock.serverDisabled,
  );

  void set(PersonalConnectionsAccess access) => state = access;
}
