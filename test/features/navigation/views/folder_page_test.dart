import 'dart:async';

import '../../../support/native_database.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiNotConnectedException;
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart'
    show WorkspacePagedResponse;
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/model_selector_sheet.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/navigation/utils/chat_list_back.dart';
import 'package:conduit/features/navigation/views/folder_page.dart';
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/features/navigation/widgets/folder_project_settings_sheet.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/legacy_design_compatibility.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:drift/drift.dart' show DatabaseConnection, Value;
import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../../../support/native_platform_views.dart';
import '../../../support/temporary_folder.dart';
import '../../../support/attached_router.dart';

part 'folder_page_edit_icon.dart';
part 'folder_page_hermes_files.dart';
part 'folder_page_model_for_send.dart';
part 'folder_page_project_api.dart';
part 'folder_page_send_twice.dart';
part 'folder_page_temporary_chat.dart';
part 'folder_page_unnamed_chat.dart';

/// Lets what the page asked of [db] finish, such as the open chat's saved draft:
/// it waits on the test's clock, and holds back whatever is asked after it.
Future<void> _databaseIdle(WidgetTester tester, AppDatabase db) =>
    pumpDatabaseOperation(tester, () => db.customSelect('SELECT 1').get());

void main() {
  _editIconTests();
  _unnamedChatTests();
  test('pasted attachments acknowledge before terminal uploads', () async {
    final directory = await Directory.systemTemp.createTemp(
      'conduit_folder_paste_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final first = File('${directory.path}/first.png');
    final second = File('${directory.path}/second.png');
    await first.writeAsBytes([1]);
    await second.writeAsBytes([2, 3]);
    final uploads = <String>[];
    final firstTerminal = Completer<void>();
    final secondTerminal = Completer<void>();
    addTearDown(() {
      if (!firstTerminal.isCompleted) firstTerminal.complete();
      if (!secondTerminal.isCompleted) secondTerminal.complete();
    });
    List<LocalAttachment>? added;
    final attachments = [
      LocalAttachment(file: first, displayName: 'first.png'),
      LocalAttachment(file: second, displayName: 'second.png'),
    ];

    await acceptFolderPastedAttachments(
      attachments: attachments,
      addFiles: (value) => added = value,
      upload: (attachment, fileSize) {
        uploads.add('${attachment.displayName}:$fileSize');
        return attachment.file.path == first.path
            ? firstTerminal.future
            : secondTerminal.future;
      },
      rollback: (_) async {
        throw StateError('successful preparation must not roll back');
      },
    ).timeout(const Duration(seconds: 1));

    check(added).identicalTo(attachments);
    check(uploads).deepEquals(['first.png:1', 'second.png:2']);
    check(firstTerminal.isCompleted).isFalse();
    check(secondTerminal.isCompleted).isFalse();
  });

  test('pasted size failure rolls back ownership and staged files', () async {
    final directory = await Directory.systemTemp.createTemp(
      'conduit_folder_paste_rollback_',
    );
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    final staged = File('${directory.path}/staged.png');
    await staged.writeAsBytes([1]);
    final missing = File('${directory.path}/missing.png');
    final attachments = <LocalAttachment>[
      LocalAttachment(file: staged, displayName: 'staged.png'),
      LocalAttachment(file: missing, displayName: 'missing.png'),
    ];
    final visible = <LocalAttachment>[];
    final rolledBack = <String>[];
    var uploadCalls = 0;

    await check(
      acceptFolderPastedAttachments(
        attachments: attachments,
        addFiles: visible.addAll,
        upload: (_, _) async => uploadCalls++,
        rollback: (attachment) async {
          visible.removeWhere(
            (current) => current.file.path == attachment.file.path,
          );
          rolledBack.add(attachment.displayName);
          if (await attachment.file.exists()) {
            await attachment.file.delete();
          }
        },
      ),
    ).throws<FileSystemException>();

    check(visible).isEmpty();
    check(rolledBack).deepEquals(['staged.png', 'missing.png']);
    check(uploadCalls).equals(0);
    check(await staged.exists()).isFalse();
  });

  test('oversized pasted image rolls back before upload preparation', () async {
    final directory = await Directory.systemTemp.createTemp(
      'conduit_folder_paste_oversized_',
    );
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    final oversized = File('${directory.path}/oversized.png');
    final handle = await oversized.open(mode: FileMode.write);
    try {
      await handle.truncate(20 * 1024 * 1024 + 1);
    } finally {
      await handle.close();
    }
    final attachment = LocalAttachment(
      file: oversized,
      displayName: 'oversized.png',
    );
    final visible = <LocalAttachment>[];
    var uploadCalls = 0;

    await expectLater(
      acceptFolderPastedAttachments(
        attachments: <LocalAttachment>[attachment],
        addFiles: visible.addAll,
        upload: (_, _) async => uploadCalls++,
        rollback: (value) async {
          visible.removeWhere(
            (current) => current.file.path == value.file.path,
          );
          if (await value.file.exists()) await value.file.delete();
        },
      ),
      throwsA(isA<FileSystemException>()),
    );

    check(visible).isEmpty();
    check(uploadCalls).equals(0);
    check(await oversized.exists()).isFalse();
  });

  testWidgets('shows the chat-style top bar, folder header, and composer', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });

    await tester.pumpWidget(
      _buildHarness(
        folders: const [
          Folder(id: 'work', name: 'Work', meta: {'icon': 'briefcase'}),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Work'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('folder-page-drawer-button')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('folder-page-model-selector')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('folder-page-new-chat-button')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('folder-page-temp-button')),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel('New Chat'), findsOneWidget);
    expect(find.bySemanticsLabel('Temporary Chat'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('folder-page-overflow-button')),
      findsOneWidget,
    );
    final appBar = tester.widget<AppBar>(find.byType(AppBar).first);
    expect(appBar.centerTitle, isFalse);
    expect(
      find.descendant(
        of: find.byWidget(appBar.title!),
        matching: find.byKey(
          const ValueKey<String>('folder-page-model-selector'),
        ),
      ),
      findsOneWidget,
    );
    final selector = find.byKey(
      const ValueKey<String>('folder-page-model-selector'),
    );
    expect(
      tester.getCenter(selector).dx,
      lessThan(tester.getSize(find.byType(Scaffold).first).width / 2),
    );
    expect(
      find.descendant(
        of: find.byWidget(appBar.leading!),
        matching: find.byKey(
          const ValueKey<String>('folder-page-drawer-button'),
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('folder-page-header')),
      findsOneWidget,
    );
    expect(find.byType(ModernChatInput), findsOneWidget);
    expect(
      tester.widget<ModernChatInput>(find.byType(ModernChatInput)).placeholder,
      'Message Work',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });

  testWidgets(
    'edit folder menu action loads and saves folder updates',
    (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });

      PlatformUiCapabilities.debugPlatformOverride = defaultTargetPlatform;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      PlatformUiCapabilities.debugNativeIOS26Override = false;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final api = _FakeFolderApiService();

      await tester.pumpWidget(
        _buildHarness(
          api: api,
          useCupertino: defaultTargetPlatform == TargetPlatform.iOS,
          folders: const [Folder(id: 'work', name: 'Work')],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('folder-page-overflow-button')),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Edit Folder'));
      await tester.pumpAndSettle();

      final name = find.byKey(
        const ValueKey<String>('folder-edit-name-field'),
      );
      expect(name, findsOneWidget);
      expect(find.text('Server Work'), findsOneWidget);

      await tester.enterText(name, 'Renamed Work');
      final emoji = find.byKey(const ValueKey<String>('folder-emoji-field'));
      await tester.ensureVisible(emoji);
      await tester.enterText(emoji, '🔥');
      final formContext = tester.element(name);
      final savedMessage = AppLocalizations.of(formContext)!.saved;
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        expect(ScaffoldMessenger.maybeOf(formContext), isNull);
      }
      await _saveWhileAway(tester, api);
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(api.lastUpdatedName, 'Renamed Work');
      expect(api.lastUpdatedMeta?['icon'], 'fire');
      expect(api.lastUpdatedData, isNull);
      expect(find.text('Renamed Work'), findsOneWidget);

      expect(name, findsNothing);
      expect(find.text(savedMessage), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(savedMessage), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  group('folder Share folder', () {
    Future<void> openFolderMenu(
      WidgetTester tester, {
      required Folder folder,
      String role = 'user',
    }) async {
      final container = _createContainer(
        folders: [folder],
        extraOverrides: [
          workspaceCapabilitiesProvider.overrideWith(
            (ref) async => WorkspaceCapabilities.all,
          ),
          currentUserProvider2.overrideWithValue(
            User(
              id: 'me',
              username: 'me',
              email: 'me@example.test',
              role: role,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pumpAndSettle();
      final overflow = find.byKey(
        const ValueKey<String>('folder-page-overflow-button'),
      );
      if (overflow.evaluate().isNotEmpty) {
        await tester.tap(overflow);
        await tester.pumpAndSettle();
      }
    }

    testWidgets('is in the owner menu with Advanced off, beside Edit Folder', (
      tester,
    ) async {
      await openFolderMenu(
        tester,
        folder: const Folder(id: 'work', name: 'Work'),
      );

      expect(find.text('Share Folder'), findsOneWidget);
      expect(find.text('Edit Folder'), findsOneWidget);
    });

    testWidgets('a write recipient gets neither Share folder nor owner '
        'actions', (tester) async {
      // Open WebUI 0.12 lets only the owner or an admin change who a folder
      // is shared with.
      await openFolderMenu(
        tester,
        folder: const Folder(
          id: 'work',
          name: 'Work',
          shared: true,
          permission: 'write',
        ),
      );

      expect(find.text('Project Settings'), findsOneWidget);
      expect(find.text('Share Folder'), findsNothing);
      expect(find.text('Edit Folder'), findsNothing);
      expect(find.text('System Prompt'), findsNothing);
    });

    testWidgets('an admin gets Share folder on a folder shared with them', (
      tester,
    ) async {
      await openFolderMenu(
        tester,
        role: 'admin',
        folder: const Folder(
          id: 'work',
          name: 'Work',
          shared: true,
          permission: 'read',
        ),
      );

      expect(find.text('Share Folder'), findsOneWidget);
      expect(find.text('Edit Folder'), findsNothing);
    });

    testWidgets('a read recipient has no menu at all', (tester) async {
      await openFolderMenu(
        tester,
        folder: const Folder(
          id: 'work',
          name: 'Work',
          shared: true,
          permission: 'read',
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('folder-page-overflow-button')),
        findsNothing,
      );
      expect(find.text('Share Folder'), findsNothing);
    });
  });

  testWidgets(
    'system prompt menu action loads and saves prompt updates',
    (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });

      PlatformUiCapabilities.debugPlatformOverride = defaultTargetPlatform;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      PlatformUiCapabilities.debugNativeIOS26Override = false;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final api = _FakeFolderApiService();

      await tester.pumpWidget(
        _buildHarness(
          api: api,
          useCupertino: defaultTargetPlatform == TargetPlatform.iOS,
          folders: const [Folder(id: 'work', name: 'Work')],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('folder-page-overflow-button')),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('System Prompt'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('folder-system-prompt-field')),
        findsOneWidget,
      );
      expect(find.text('Be helpful'), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey<String>('folder-system-prompt-field')),
        'Be concise',
      );
      final formContext = tester.element(
        find.byKey(const ValueKey<String>('folder-system-prompt-field')),
      );
      final savedMessage = AppLocalizations.of(formContext)!.saved;
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        expect(ScaffoldMessenger.maybeOf(formContext), isNull);
      }
      await _saveWhileAway(tester, api);
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(api.lastUpdatedName, isNull);
      expect(api.lastUpdatedMeta, isNull);
      expect(api.lastUpdatedData?['system_prompt'], 'Be concise');

      expect(
        find.byKey(const ValueKey<String>('folder-system-prompt-field')),
        findsNothing,
      );
      expect(find.text(savedMessage), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(savedMessage), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets('new chat button clears folder context for a global chat', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });

    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      settings: const AppSettings(temporaryChatByDefault: true),
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();

    expect(container.read(pendingFolderIdProvider), 'work');

    await tester.tap(
      find.byKey(const ValueKey<String>('folder-page-new-chat-button')),
    );
    await tester.pumpAndSettle();

    expect(container.read(pendingFolderIdProvider), isNull);
    expect(container.read(temporaryChatEnabledProvider), isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });

  group('back on a folder page (#852)', () {
    Future<
      ({GlobalKey<ResponsiveDrawerLayoutState> chatList, List<String> exits})
    >
    mountUnderList(WidgetTester tester, {required bool android}) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      debugChatBackIsAndroidOverride = android;
      addTearDown(() => debugChatBackIsAndroidOverride = null);
      final exits = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemNavigator.pop') exits.add('exit');
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });

      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
      );
      addTearDown(container.dispose);
      final chatList = GlobalKey<ResponsiveDrawerLayoutState>();
      await tester.pumpWidget(
        _buildHarnessFromContainer(container, chatList: chatList),
      );
      await tester.pumpAndSettle();
      return (chatList: chatList, exits: exits);
    }

    Future<void> back(WidgetTester tester) async {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }

    testWidgets('opens the chat list, then leaves the app', (tester) async {
      final rig = await mountUnderList(tester, android: true);

      await back(tester);
      expect(rig.chatList.currentState!.isOpen, isTrue);
      expect(rig.exits, isEmpty);

      await back(tester);
      expect(rig.chatList.currentState!.isOpen, isTrue);
      expect(rig.exits, ['exit']);
    });

    testWidgets('closes the attachment panel before opening the list', (
      tester,
    ) async {
      final rig = await mountUnderList(tester, android: true);
      await tester.tap(
        find.descendant(
          of: find.byType(ModernChatInput),
          matching: find.byIcon(Icons.add),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ComposerAttachmentKeyboard), findsOneWidget);

      await back(tester);
      expect(find.byType(ComposerAttachmentKeyboard), findsNothing);
      expect(rig.chatList.currentState!.isOpen, isFalse);
      expect(rig.exits, isEmpty);

      await back(tester);
      expect(rig.chatList.currentState!.isOpen, isTrue);
    });

    testWidgets('right after typing clears the composer for good', (
      tester,
    ) async {
      final rig = await mountUnderList(tester, android: true);
      final composer = find.descendant(
        of: find.byType(ModernChatInput),
        matching: find.byType(EditableText),
      );
      await tester.showKeyboard(composer);
      await tester.enterText(composer, 'Draft');

      await back(tester);
      expect(tester.widget<EditableText>(composer).focusNode.hasFocus, isFalse);
      expect(rig.chatList.currentState!.isOpen, isFalse);

      await back(tester);
      expect(rig.chatList.currentState!.isOpen, isTrue);
    });

    testWidgets('is left alone without a system back button', (tester) async {
      final rig = await mountUnderList(tester, android: false);

      await back(tester);

      expect(rig.chatList.currentState!.isOpen, isFalse);
    });
  });

  testWidgets('opening a folder page primes a fresh folder draft', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });

    const currentModel = Model(id: 'custom-model', name: 'Custom Model');
    const defaultModel = Model(id: 'default-model', name: 'Default Model');
    final existingConversation = Conversation(
      id: 'conversation-1',
      title: 'Existing',
      createdAt: DateTime(2024),
      updatedAt: DateTime(2024),
      model: currentModel.id,
    );
    final seededMessages = <ChatMessage>[
      ChatMessage(
        id: 'message-1',
        role: 'user',
        content: 'hello',
        timestamp: DateTime(2024),
      ),
    ];
    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      settings: const AppSettings(temporaryChatByDefault: true),
      reviewerMode: true,
      selectedModel: currentModel,
      availableModels: const [defaultModel, currentModel],
      activeConversation: existingConversation,
      initialMessages: seededMessages,
    );
    addTearDown(container.dispose);
    container.read(temporaryChatEnabledProvider.notifier).set(false);
    container
        .read(contextAttachmentsProvider.notifier)
        .addWeb(
          displayName: 'Example',
          content: 'content',
          url: 'https://example.com',
        );

    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();

    expect(container.read(pendingFolderIdProvider), 'work');
    expect(container.read(activeConversationProvider), isNull);
    expect(container.read(chatMessagesProvider), isEmpty);
    expect(container.read(contextAttachmentsProvider), isEmpty);
    expect(container.read(temporaryChatEnabledProvider), isTrue);
    expect(container.read(selectedModelProvider)?.id, defaultModel.id);

    await tester.pumpWidget(const SizedBox.shrink());
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });

  testWidgets('composer sends durably persist a folder-targeted local chat', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });

    // Real in-memory DB so the durable write path (rows + outbox ops) lands.
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      api: _ProjectApi(null, const {}),
      isAuthenticated: true,
      database: db,
      selectedModel: const Model(
        id: 'model-1',
        name: 'Model 1',
        filters: [ToggleFilter(id: 'filter-a', name: 'Filter A')],
      ),
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();
    container.read(selectedFilterIdsProvider.notifier).set(const ['filter-a']);

    final composer = tester.widget<ModernChatInput>(
      find.byType(ModernChatInput),
    );
    await tester.runAsync(() async {
      final result = composer.onSendMessage('Folder draft');
      if (result is Future) {
        await result;
      }
    });
    await tester.pumpAndSettle();
    await pumpComposerIdle(tester, container);
    await _databaseIdle(tester, db);

    await tester.runAsync(() async {
      // A new `local:` chat with folderId == 'work' carrying the user text.
      final chats = await db.chatsDao.watchChatList().first;
      final localChats = chats.where((c) => c.id.startsWith('local:')).toList();
      expect(localChats, hasLength(1));
      final chatId = localChats.single.id;
      expect(localChats.single.folderId, 'work');

      final messages = await db.messagesDao.getForChat(chatId);
      final userRow = messages.firstWhere((m) => m.role == 'user');
      expect(userRow.content, 'Folder draft');

      // The outbox carries a createChat + requestCompletion op pair for it.
      final ops = await db.outboxDao.pendingForChat(chatId);
      final kinds = ops.map((o) => o.kind).toList();
      expect(kinds, contains(OutboxKind.createChat.name));
      expect(kinds, contains(OutboxKind.requestCompletion.name));
      // createChat is sequenced BEFORE requestCompletion (§B2.4).
      final createSeq = ops
          .firstWhere((o) => o.kind == OutboxKind.createChat.name)
          .seq;
      final completionSeq = ops
          .firstWhere((o) => o.kind == OutboxKind.requestCompletion.name)
          .seq;
      expect(createSeq, lessThan(completionSeq));
      final completion = ops.firstWhere(
        (o) => o.kind == OutboxKind.requestCompletion.name,
      );
      final payload = RequestCompletionPayload.fromJson(
        jsonDecode(completion.payload) as Map<String, dynamic>,
      );
      expect(payload.filterIds, const ['filter-a']);
    });

    await tester.pumpWidget(const SizedBox.shrink());
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });

  hermesFileTests();
  temporaryChatTests();
  modelForSendTests();
  sendTwiceTests();

  // With no model picked, the send waits for the default model. Another
  // account signing in meanwhile must not get the new chat.
  for (final (what, change) in <(String, void Function(ProviderContainer))>[
    (
      'another account signs in',
      (container) => container.read(_epochProvider.notifier).rotate(),
    ),
    (
      'a page is attached',
      (container) => container
          .read(contextAttachmentsProvider.notifier)
          .addWeb(displayName: 'Tides', content: 'Ebb at six.', url: ''),
    ),
  ]) {
    testWidgets('a composer send waiting for a model starts nothing once '
        '$what', (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });
      final db = AppDatabase(
        DatabaseConnection(
          NativeDatabase.memory(),
          closeStreamsSynchronously: true,
        ),
      );
      addTearDown(() => pumpDatabaseOperation(tester, db.close));
      final defaultModel = Completer<Model?>();
      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
        api: _ProjectApi(null, const {}),
        isAuthenticated: true,
        database: db,
        modelPicked: false,
        extraOverrides: [
          defaultModelProvider.overrideWith((ref) => defaultModel.future),
          messagesOnTheirWayProvider.overrideWithValue(
            MessagesOnTheirWay(pause: (_) => Completer<void>().future),
          ),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_epochProvider),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pump();

      final composer = tester.widget<ModernChatInput>(
        find.byType(ModernChatInput),
      );
      final sending = composer.onSendMessage('Folder draft') as Future<Object?>;
      // The session does not end under it, waiting though it is.
      expect(container.read(messagesOnTheirWayProvider).sent, isNotNull);
      change(container);
      defaultModel.complete(const Model(id: 'model-1', name: 'Model 1'));
      await tester.pump(const Duration(seconds: 1));
      await sending;
      await tester.pumpAndSettle();

      expect(container.read(chatMessagesProvider), isEmpty);
      expect(find.byType(FolderPage), findsOneWidget);
    });
  }

  testWidgets(
    'folder Direct send commits draft and retires attachments when turn starts',
    (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });

      // Its watches close without a timer: one cancelled in the last frame
      // would still be pending when the test ends.
      final directDb = AppDatabase(
        DatabaseConnection(
          NativeDatabase.memory(),
          closeStreamsSynchronously: true,
        ),
      );
      addTearDown(() => pumpDatabaseOperation(tester, directDb.close));
      final profile = DirectConnectionProfile(
        id: 'folder-direct',
        name: 'Local provider',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      );
      final registry = DirectModelRegistry();
      final model = registry.replaceProfileModels(profile, [
        DirectRemoteModel(id: 'local-model', isMultimodal: true),
      ]).single;
      final adapter = _WaitingFolderDirectAdapter();
      final dataUrl = 'data:image/png;base64,${base64Encode([1, 2, 3])}';
      final image = FileUploadState(
        file: File('${Directory.systemTemp.path}/folder-direct-turn.png'),
        fileName: 'folder-direct-turn.png',
        fileSize: 3,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: dataUrl,
        isImage: true,
        base64DataUrl: dataUrl,
      );

      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
        selectedModel: model,
        extraOverrides: [
          openWebUiDatabaseAccessProvider.overrideWith(
            _OpenFolderDatabaseAccess.new,
          ),
          directLocalDatabaseProvider.overrideWithValue(directDb),
          directConnectionProfilesProvider.overrideWith(
            () => _FixedFolderDirectProfiles(profile),
          ),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(
            _IdleFolderDirectDiscovery.new,
          ),
          directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([adapter]),
          ),
          attachedFilesProvider.overrideWith(_Tray.new),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pumpAndSettle();
      (container.read(attachedFilesProvider.notifier) as _Tray).put(image);
      await tester.pump();

      final composer = tester.widget<ModernChatInput>(
        find.byType(ModernChatInput),
      );
      final sentFiles = container
          .read(mediaUploadControllerProvider)
          .captureSentAttachments();
      ChatSendPlaceholderHandle? committed;
      final draftCommit = composer
          .onSendDraft!('Folder direct draft', sentFiles, (_) {})
          .then((handle) => committed = handle);

      await tester.runAsync(() => adapter.asked.future);
      await tester.runAsync(() => draftCommit);
      await tester.pump();

      // While the Direct stream is still open, draft commit has resolved and
      // the sent attachment has left the tray.
      expect(committed, isNotNull);
      expect(committed!.ownsActiveChat(container), isTrue);
      expect(container.read(attachedFilesProvider), isEmpty);

      // Even if the stream fails mid-turn, the sent attachment stays retired.
      adapter.events.addError(StateError('stream dropped'));
      await tester.runAsync(adapter.finish);
      await tester.pumpAndSettle();
      expect(container.read(attachedFilesProvider), isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    },
  );

  // Refused before the chat shows the message, the words stay in the field they
  // are in, on the page it is on.
  for (final late in [false, true]) {
    testWidgets('folder Direct send rejected for '
        '${late ? 'a page attached as its connections load' : 'an unsupported '
                  'image'} keeps draft and attachment', (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });

      // Its watches close without a timer: one cancelled in the last frame
      // would still be pending when the test ends.
      final directDb = AppDatabase(
        DatabaseConnection(
          NativeDatabase.memory(),
          closeStreamsSynchronously: true,
        ),
      );
      addTearDown(() => pumpDatabaseOperation(tester, directDb.close));
      final profile = DirectConnectionProfile(
        id: 'folder-text-only',
        name: 'Text-only provider',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      );
      final registry = DirectModelRegistry();
      final textOnlyModel = registry.replaceProfileModels(profile, [
        DirectRemoteModel(id: 'text-only-model', isMultimodal: late),
      ]).single;
      final adapter = _WaitingFolderDirectAdapter();
      final loaded = late ? Completer<void>() : null;
      final dataUrl = 'data:image/png;base64,${base64Encode([1, 2, 3])}';
      final photo = FileUploadState(
        file: File('${Directory.systemTemp.path}/folder-rejected-photo.png'),
        fileName: 'folder-rejected-photo.png',
        fileSize: 3,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: dataUrl,
        isImage: true,
        base64DataUrl: dataUrl,
      );

      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
        selectedModel: textOnlyModel,
        extraOverrides: [
          openWebUiDatabaseAccessProvider.overrideWith(
            _OpenFolderDatabaseAccess.new,
          ),
          directLocalDatabaseProvider.overrideWithValue(directDb),
          directConnectionProfilesProvider.overrideWith(
            () => _FixedFolderDirectProfiles(profile, after: loaded?.future),
          ),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(
            _IdleFolderDirectDiscovery.new,
          ),
          directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([adapter]),
          ),
          attachedFilesProvider.overrideWith(_Tray.new),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pumpAndSettle();
      (container.read(attachedFilesProvider.notifier) as _Tray).put(photo);
      await tester.pump();

      final composer = tester.widget<ModernChatInput>(
        find.byType(ModernChatInput),
      );
      final sentFiles = container
          .read(mediaUploadControllerProvider)
          .captureSentAttachments();
      container.read(temporaryChatEnabledProvider.notifier).set(true);
      await tester.enterText(find.byType(TextField), 'Folder rejected draft');
      final sending = composer.onSendDraft!(
        'Folder rejected draft',
        sentFiles,
        (_) {},
      );
      await tester.pump();
      if (loaded != null) {
        container
            .read(contextAttachmentsProvider.notifier)
            .addWeb(displayName: 'Tides', content: 'Ebb at six.', url: '');
        loaded.complete();
      }
      await tester.pump(const Duration(seconds: 1));
      final committed = await sending;
      await tester.pumpAndSettle();

      expect(adapter.asked.isCompleted, isFalse);
      expect(committed, isNull);
      // The image is refused once the chat shows the message.
      if (late) {
        expect(find.byType(FolderPage), findsOneWidget);
        expect(find.text('Folder rejected draft'), findsOneWidget);
        expect(container.read(temporaryChatEnabledProvider), isTrue);
      }
      expect(container.read(attachedFilesProvider), [same(photo)]);

      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });
  }

  // LibreChat cannot use Open WebUI's notes: the core refuses the send before
  // anything is written. The folder's composer said nothing, so Send looked
  // dead.
  testWidgets('a LibreChat send with a note says why it is not sent', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    final libreChat = libreChatCatalog(
      startupConfig: const <String, dynamic>{},
      endpoints: const <String, dynamic>{
        'Sample': <String, dynamic>{'order': 0},
      },
      models: const <String, List<String>>{
        'Sample': <String>['sample-model'],
      },
    ).single;
    final session = LibreChatSessionHandle(
      session: const LibreChatSession(
        accessToken: 'synthetic-access',
        user: LibreChatUser(id: 'lc-user'),
      ),
      store: InMemoryLibreChatSessionStore(),
      renew: (current) async => current,
    );
    addTearDown(session.dispose);
    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      selectedModel: libreChat,
      extraOverrides: [
        libreChatSessionHandleProvider.overrideWithValue(session),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();
    container
        .read(contextAttachmentsProvider.notifier)
        .add(
          const ChatContextAttachment(
            id: 'note-pond',
            type: ChatContextAttachmentType.note,
            displayName: 'Pond survey',
          ),
        );
    await tester.pump();

    final composer = tester.widget<ModernChatInput>(
      find.byType(ModernChatInput),
    );
    final sentFiles = container
        .read(mediaUploadControllerProvider)
        .captureSentAttachments();
    final committed = await tester.runAsync(
      () => composer.onSendDraft!('Folder note draft', sentFiles, (_) {}),
    );
    await tester.pumpAndSettle();

    expect(committed, isNull);
    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.chatContextNotTaken), findsOneWidget);
    expect(container.read(contextAttachmentsProvider), hasLength(1));
    // Refused before the folder gives way to a new chat (4887237298).
    expect(find.byType(ModernChatInput), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });

  for (final foldersOn in [true, false]) {
    testWidgets('folder conversation rows reuse the shared chat context menu, '
        '${foldersOn ? 'with' : 'without'} Move as the server '
        '${foldersOn ? 'keeps' : 'turned off'} folders', (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });

      final timestamp = DateTime(2026, 1, 1);
      final conversation = Conversation(
        id: 'folder-chat-1',
        title: 'Folder Chat',
        createdAt: timestamp,
        updatedAt: timestamp,
        folderId: 'work',
      );
      // Folder summaries render from the local database now (CDT-RFC-001
      // Phase 1): seed the chats row instead of stubbing a server endpoint.
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.chatsDao.upsertEnvelopeStub(
        id: 'folder-chat-1',
        title: 'Folder Chat',
        createdAt: timestamp.millisecondsSinceEpoch ~/ 1000,
        updatedAt: timestamp.millisecondsSinceEpoch ~/ 1000,
        folderId: const Value('work'),
      );
      final container = _createContainer(
        api: _FakeFolderApiService(),
        folders: const [Folder(id: 'work', name: 'Work')],
        conversations: [conversation],
        isAuthenticated: true,
        database: db,
        extraOverrides: [
          // The composer's interpreter offer asks the server, which this fake
          // does not stand in for; only the context menu is under test.
          codeInterpreterOfferProvider.overrideWithValue(null),
          // So does the menu's Duplicate, which needs a connection.
          isOnlineProvider.overrideWithValue(true),
          foldersAvailableProvider.overrideWithValue(foldersOn),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('folder-chat-folder-chat-1')),
        findsOneWidget,
      );

      final menu = tester
          .widgetList<ConduitContextMenu>(find.byType(ConduitContextMenu))
          .singleWhere((menu) {
            final labels = menu.actions.map((action) => action.label);
            return labels.contains('Pin') && labels.contains('Rename');
          });
      expect(menu.actions.map((action) => action.label), contains('Pin'));
      expect(menu.actions.map((action) => action.label), contains('Rename'));
      expect(
        menu.actions.map((action) => action.label),
        foldersOn ? contains('Move') : isNot(contains('Move')),
      );

      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });
  }

  testWidgets('folder conversation open uses the shared full loader', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });

    final timestamp = DateTime(2026, 1, 1);
    final conversation = withChatStorageProvenance(
      Conversation(
        id: 'folder-chat-1',
        title: 'Folder Chat',
        createdAt: timestamp,
        updatedAt: timestamp,
        folderId: 'work',
      ),
      ChatStorageKind.directLocal,
    );
    final full = withChatStorageProvenance(
      conversation.copyWith(
        messages: [
          ChatMessage(
            id: 'assistant-1',
            role: 'assistant',
            content: 'Loaded through the shared provider',
            timestamp: timestamp,
          ),
        ],
      ),
      ChatStorageKind.directLocal,
    );
    final scopedId = conversationScopedId(conversation);
    var loadCalls = 0;
    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      conversations: [conversation],
      extraOverrides: [
        folderConversationSummariesProvider('work')
            .overrideWith((ref) async => [conversation]),
        loadConversationProvider(scopedId).overrideWith((ref) async {
          loadCalls += 1;
          return full;
        }),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();

    container.read(selectedFilterIdsProvider.notifier).set(const ['filter-a']);
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-chat-folder-chat-1')),
    );
    await tester.pumpAndSettle();

    expect(loadCalls, 1);
    expect(container.read(activeConversationProvider)?.id, 'folder-chat-1');
    expect(
      container.read(activeConversationProvider)?.messages.single.content,
      'Loaded through the shared provider',
    );
    expect(container.read(selectedFilterIdsProvider), isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });

  testWidgets('chat page mounts loaded messages without a provider mutation', (
    tester,
  ) async {
    final timestamp = DateTime(2026, 1, 1);
    final message = ChatMessage(
      id: 'assistant-1',
      role: 'assistant',
      content: 'Hi',
      timestamp: timestamp,
    );
    final active = Conversation(
      id: 'folder-chat-1',
      title: 'Folder Chat',
      createdAt: timestamp,
      updatedAt: timestamp,
      folderId: 'work',
      messages: [message],
    );
    final container = _createContainer(
      activeConversation: active,
      initialMessages: [message],
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(container.read(chatMessagesProvider).single.id, message.id);
    expect(find.text('Hi'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
  });

  testWidgets(
    'same-route router refresh does not cancel delayed folder navigation',
    (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });

      final timestamp = DateTime(2026, 1, 1);
      final conversation = withChatStorageProvenance(
        Conversation(
          id: 'same-route-refresh-chat',
          title: 'Same Route Refresh Chat',
          createdAt: timestamp,
          updatedAt: timestamp,
          folderId: 'work',
        ),
        ChatStorageKind.directLocal,
      );
      final full = withChatStorageProvenance(
        conversation.copyWith(
          messages: [
            ChatMessage(
              id: 'assistant-same-route',
              role: 'assistant',
              content: 'Loaded after a same-route router refresh',
              timestamp: timestamp,
            ),
          ],
        ),
        ChatStorageKind.directLocal,
      );
      final loadGate = Completer<Conversation>();
      final scopedId = conversationScopedId(conversation);
      final routerRefresh = ChangeNotifier();
      addTearDown(routerRefresh.dispose);
      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
        conversations: [conversation],
        extraOverrides: [
          folderConversationSummariesProvider('work')
              .overrideWith((ref) async => [conversation]),
          loadConversationProvider(scopedId)
              .overrideWith((ref) => loadGate.future),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _buildHarnessFromContainer(
          container,
          routerRefreshListenable: routerRefresh,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(
          const ValueKey<String>('folder-chat-same-route-refresh-chat'),
        ),
      );
      await tester.pump();
      final routeRevision = NavigationService.currentRouteRevision;

      routerRefresh.notifyListeners();
      await tester.pump();
      expect(NavigationService.currentRoute, '/folder/work');
      expect(NavigationService.currentRouteRevision, routeRevision);

      loadGate.complete(full);
      await tester.pumpAndSettle();

      expect(NavigationService.currentRoute, '/chat');
      expect(container.read(activeConversationProvider)?.id, conversation.id);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    },
  );

  testWidgets('delayed folder selection does not navigate after route ABA', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });

    final timestamp = DateTime(2026, 1, 1);
    final conversation = withChatStorageProvenance(
      Conversation(
        id: 'delayed-folder-chat',
        title: 'Delayed Folder Chat',
        createdAt: timestamp,
        updatedAt: timestamp,
        folderId: 'work',
      ),
      ChatStorageKind.directLocal,
    );
    final full = withChatStorageProvenance(
      conversation.copyWith(
        messages: [
          ChatMessage(
            id: 'assistant-delayed',
            role: 'assistant',
            content: 'Loaded after leaving and returning',
            timestamp: timestamp,
          ),
        ],
      ),
      ChatStorageKind.directLocal,
    );
    final loadGate = Completer<Conversation>();
    final scopedId = conversationScopedId(conversation);
    var loadCalls = 0;
    final container = _createContainer(
      folders: const [
        Folder(id: 'work', name: 'Work'),
        Folder(id: 'other', name: 'Other'),
      ],
      conversations: [conversation],
      extraOverrides: [
        folderConversationSummariesProvider('work')
            .overrideWith((ref) async => [conversation]),
        folderConversationSummariesProvider('other')
            .overrideWith((ref) async => const <Conversation>[]),
        loadConversationProvider(scopedId).overrideWith((ref) {
          loadCalls += 1;
          return loadGate.future;
        }),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('folder-chat-delayed-folder-chat')),
    );
    await tester.pump();
    expect(loadCalls, 1);

    NavigationService.router.go('/folder/other');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(NavigationService.currentRoute, '/folder/other');

    NavigationService.router.go('/folder/work');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(NavigationService.currentRoute, '/folder/work');

    loadGate.complete(full);
    await tester.pumpAndSettle();

    expect(NavigationService.currentRoute, '/folder/work');
    expect(container.read(activeConversationProvider)?.id, conversation.id);
    expect(
      container.read(activeConversationProvider)?.messages.single.content,
      'Loaded after leaving and returning',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });

  group('project settings', () {
    const modelA = Model(
      id: 'm-a',
      name: 'Model A',
      metadata: {
        'meta': {
          'capabilities': {'vision': false},
        },
      },
    );
    const modelB = Model(id: 'm-b', name: 'Model B');
    const readOnlyMessage =
        "This shared folder is read-only, so its project settings can't be changed.";
    const ownerChangedMessage =
        'The signed-in account changed, so nothing was saved. Reopen project '
        'settings to continue.';

    late AppDatabase db;
    late _ProjectApi api;
    late ProviderContainer container;

    Map<String, dynamic> project({
      String? permission,
      Map<String, dynamic>? data,
    }) => {
      'id': 'work',
      'name': 'Work',
      'created_at': 1,
      'updated_at': 2,
      'meta': {'icon': 'briefcase'},
      'data':
          data ??
          {
            'system_prompt': 'Be brief',
            'files': [
              {'type': 'collection', 'id': 'kb-1', 'name': 'Docs'},
            ],
            'model_ids': ['retired', 'm-a'],
            'custom': {'k': 1},
          },
      if (permission != null) ...{
        'shared': true,
        'owner_name': 'Alex',
        'permission': permission,
      },
    };

    /// Real database work completes outside the test's fake clock.
    Future<void> settle(WidgetTester tester) async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pumpAndSettle();
    }

    /// Shows the folder page for [raw], with [raw] also in the database the
    /// editor writes to.
    Future<void> open(
      WidgetTester tester,
      Map<String, dynamic> raw, {
      bool native = false,
      bool liveFolders = false,
      String role = 'admin',
      Map<String, dynamic>? detail,
      Map<String, int> fileStatus = const <String, int>{},
      List<FileInfo> files = const <FileInfo>[],
      WorkspaceKnowledge Function()? knowledge,
      List<Override> overrides = const <Override>[],
      bool branches = false,
    }) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });
      if (native) {
        stubNativePlatformViews();
        // The presenter iOS 26 devices use: CNBottomSheet supplies Flutter's
        // own Material, not the material_ui one these controls look up.
        PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
        PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
        PlatformUiCapabilities.debugNativeIOS26Override = true;
        addTearDown(PlatformUiCapabilities.resetDebugOverrides);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        tester.view.padding = const FakeViewPadding(top: 62, bottom: 34);
        tester.view.viewPadding = const FakeViewPadding(top: 62, bottom: 34);
      } else {
        // Tall enough that the sheet's lazy list builds every row, so a test
        // does not depend on where it happens to be scrolled.
        tester.view.physicalSize = const Size(800, 4000);
        tester.view.devicePixelRatio = 1;
      }
      addTearDown(tester.view.reset);
      db = AppDatabase(NativeDatabase.memory());

      api = _ProjectApi(detail, fileStatus);
      addTearDown(api.dispose);
      await tester.runAsync(() => db.foldersDao.replaceServerFolders([raw]));
      container = _createContainer(
        api: api,
        isAuthenticated: true,
        database: db,
        folders: [Folder.fromJson(raw)],
        selectedModel: modelA,
        availableModels: const [modelA, modelB],
        extraOverrides: [
          currentUserProvider2.overrideWithValue(
            User(
              id: 'me',
              username: 'me',
              email: 'me@example.test',
              role: role,
            ),
          ),
          activeServerProvider.overrideWith((ref) async => api.serverConfig),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_epochProvider),
          ),
          syncEngineProvider.overrideWith(_NoDrainEngine.new),
          workspaceKnowledgeProvider.overrideWith(
            knowledge ?? _TestKnowledge.new,
          ),
          userFilesProvider.overrideWith(() => _TestUserFiles(files)),
          ...overrides,
        ],
        liveFolders: liveFolders,
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await _databaseIdle(tester, db);
        await pumpDatabaseOperation(tester, db.close);
      });
      // The app has resolved its active server long before a menu can be
      // opened; an account is only captured against a resolved server.
      container.listen(activeServerProvider, (_, _) {});
      await tester.runAsync(() => container.read(activeServerProvider.future));
      if (native) {
        // The sheet alone runs on the native presenter. A plain page hosts it,
        // as the platform views of the folder page's own native toolbar do not
        // exist under test.
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light(TweakcnThemes.t3Chat),
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              builder: (context, child) =>
                  LegacyDesignCompatibility(child: child!),
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => Center(
                    child: TextButton(
                      onPressed: () => showFolderProjectSettings(
                        context,
                        ref,
                        Folder.fromJson(raw),
                      ),
                      child: const Text('open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      } else {
        await tester.pumpWidget(
          _buildHarnessFromContainer(container, branches: branches),
        );
      }
      await tester.pumpAndSettle();
      if (liveFolders) await settle(tester);
    }

    Finder overflow() =>
        find.byKey(const ValueKey<String>('folder-page-overflow-button'));
    Finder key(String id) => find.byKey(ValueKey<String>(id));

    Future<void> openSheet(WidgetTester tester, {bool native = false}) async {
      if (native) {
        await tester.tap(find.text('open'));
      } else {
        await tester.tap(overflow());
        await tester.pumpAndSettle();
        await tester.tap(find.text('Project Settings'));
      }
      await settle(tester);
    }

    Future<Map<String, dynamic>> storedData(WidgetTester tester) async {
      final row = await tester.runAsync(() => db.foldersDao.getFolder('work'));
      return (jsonDecode(row!.rawExtra) as Map<String, dynamic>)['data']
          as Map<String, dynamic>;
    }

    Future<List<Map<String, dynamic>>> queued(WidgetTester tester) async {
      final ops = await tester.runAsync(
        () => db.outboxDao.pendingForChat('work'),
      );
      return [
        for (final op in ops!) jsonDecode(op.payload) as Map<String, dynamic>,
      ];
    }

    Future<void> chooseOption(
      WidgetTester tester, {
      required String opener,
      required String option,
    }) async {
      await tester.ensureVisible(key(opener));
      // Lay the scrolled list out before tapping where the button now is.
      await tester.pump();
      await tester.tap(key(opener));
      await settle(tester);
      expect(key('folder-project-option-$option'), findsOneWidget);
      await tester.tap(key('folder-project-option-$option'));
      await tester.pump();
      expect(
        tester
            .widget<AdaptiveCheckbox>(key('folder-project-check-$option'))
            .value,
        isTrue,
      );
      await tester.tap(key('folder-project-picker-add'));
      await tester.pumpAndSettle();
    }

    // What the folder menu offers with Advanced off: the owner's own actions
    // stay owner-only, and the project editor goes to anyone who can write.
    // Project settings edits the system prompt here, so it has no separate
    // item. A read grant is a plain user's, since an admin may share any
    // folder.
    final menuCases =
        <({String name, String? permission, String role, List<String> items})>[
          (
            name: 'an owner',
            permission: null,
            role: 'admin',
            items: ['Use for New Chats', 'Edit Folder', 'Project Settings'],
          ),
          (
            name: 'a write grant',
            permission: 'write',
            role: 'admin',
            items: ['Use for New Chats', 'Project Settings'],
          ),
          (name: 'a read grant', permission: 'read', role: 'user', items: []),
        ];
    for (final menuCase in menuCases) {
      testWidgets('the folder menu for ${menuCase.name}', (tester) async {
        await open(
          tester,
          project(permission: menuCase.permission),
          role: menuCase.role,
        );

        if (menuCase.items.isEmpty) {
          expect(overflow(), findsNothing);
          return;
        }
        await tester.tap(overflow());
        await tester.pumpAndSettle();
        expect([
          for (final label in [
            'Use for New Chats',
            'Edit Folder',
            'System Prompt',
            'Project Settings',
          ])
            if (find.text(label).evaluate().isNotEmpty) label,
        ], menuCase.items);
      });
    }

    testWidgets(
      'a recipient with a write grant edits the default models and saves only them',
      (tester) async {
        await open(tester, project(permission: 'write'));
        await openSheet(tester);

        // A saved model the server no longer offers is shown, not dropped.
        expect(
          find.descendant(
            of: key('folder-project-model-0'),
            matching: find.text('retired'),
          ),
          findsOneWidget,
        );
        expect(key('folder-project-model-0-unavailable'), findsOneWidget);
        expect(
          find.descendant(
            of: key('folder-project-model-1'),
            matching: find.text('Model A'),
          ),
          findsOneWidget,
        );
        expect(key('folder-project-model-1-unavailable'), findsNothing);

        await chooseOption(
          tester,
          opener: 'folder-project-add-model',
          option: 'm-b',
        );
        await tester.tap(key('folder-project-model-2-up'));
        await tester.pump();
        await tester.ensureVisible(key('folder-project-save'));
        await tester.tap(key('folder-project-save'));
        await settle(tester);

        final data = await storedData(tester);
        expect(data['model_ids'], ['retired', 'm-b', 'm-a']);
        expect(data['system_prompt'], 'Be brief');
        expect(data['files'], [
          {'type': 'collection', 'id': 'kb-1', 'name': 'Docs'},
        ]);
        expect(data['custom'], {'k': 1});
        // The queued request carries the one edited key, nothing else.
        expect((await queued(tester)).single['data'], {
          'model_ids': ['retired', 'm-b', 'm-a'],
        });
        expect(api.updateCalls, 0);
        expect(key('folder-project-save'), findsNothing);
      },
    );

    testWidgets('editing knowledge and the prompt saves exactly those keys', (
      tester,
    ) async {
      await open(
        tester,
        project(),
        files: [
          FileInfo(
            id: 'file-9',
            filename: 'notes.pdf',
            originalFilename: 'notes.pdf',
            size: 10,
            mimeType: 'application/pdf',
            createdAt: DateTime.utc(2026, 7, 13),
            updatedAt: DateTime.utc(2026, 7, 13),
          ),
        ],
      );
      await openSheet(tester);

      await tester.enterText(
        find.descendant(
          of: key('folder-project-system-prompt'),
          matching: find.byType(EditableText),
        ),
        'Answer in French',
      );
      await tester.tap(key('folder-project-knowledge-0-remove'));
      await tester.pump();
      await chooseOption(
        tester,
        opener: 'folder-project-add-knowledge',
        option: 'file-9',
      );
      await tester.ensureVisible(key('folder-project-save'));
      await tester.tap(key('folder-project-save'));
      await settle(tester);

      final data = await storedData(tester);
      expect(data['model_ids'], ['retired', 'm-a']);
      expect(data['custom'], {'k': 1});
      expect((await queued(tester)).single['data'], {
        'files': [
          {'type': 'file', 'id': 'file-9', 'name': 'notes.pdf'},
        ],
        'system_prompt': 'Answer in French',
      });
    });

    group('the knowledge picker', () {
      const docs = WorkspaceKnowledgeSummary(
        id: 'kb-1',
        name: 'Docs',
        userId: 'owner',
      );
      const alpha = WorkspaceKnowledgeSummary(
        id: 'kb-2',
        name: 'Alpha',
        userId: 'owner',
      );
      const bravo = WorkspaceKnowledgeSummary(
        id: 'kb-3',
        name: 'Bravo',
        userId: 'owner',
      );
      const charlie = WorkspaceKnowledgeSummary(
        id: 'kb-4',
        name: 'Charlie',
        userId: 'owner',
      );
      const delta = WorkspaceKnowledgeSummary(
        id: 'kb-5',
        name: 'Delta',
        userId: 'owner',
      );
      const notesFile = 'file-9';
      const addKnowledge = 'folder-project-add-knowledge';

      // The folder already holds Docs, so the server's first page of two
      // offers one more, and Workspace's own list is left filtered to Alpha.
      Future<void> openWithServerKnowledge(WidgetTester tester) async {
        await open(
          tester,
          project(),
          files: [
            FileInfo(
              id: notesFile,
              filename: 'notes.pdf',
              originalFilename: 'notes.pdf',
              size: 10,
              mimeType: 'application/pdf',
              createdAt: DateTime.utc(2026, 7, 13),
              updatedAt: DateTime.utc(2026, 7, 13),
            ),
          ],
          knowledge: _FilteredKnowledge.new,
        );
        api.knowledge = const [docs, alpha, bravo, charlie, delta];
        await openSheet(tester);
      }

      /// A held request never settles, and its spinner never stops animating.
      Future<void> pumpHeld(WidgetTester tester) async {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }

      Future<void> openPicker(WidgetTester tester) async {
        await tester.ensureVisible(key(addKnowledge));
        await tester.tap(key(addKnowledge));
        await settle(tester);
      }

      Future<void> search(WidgetTester tester, String text) async {
        await tester.enterText(
          find.descendant(
            of: find.byType(ConduitGlassSearchField),
            matching: find.byType(EditableText),
          ),
          text,
        );
        await tester.pump(const Duration(milliseconds: 400));
        await settle(tester);
      }

      Future<void> pick(WidgetTester tester, String id) async {
        await tester.ensureVisible(key('folder-project-option-$id'));
        await tester.tap(key('folder-project-option-$id'));
        await tester.pump();
      }

      Future<void> tapAndSettle(WidgetTester tester, String id) async {
        await tester.ensureVisible(key(id));
        await tester.tap(key(id));
        await settle(tester);
      }

      List<(String, int)> asked() => [
        for (final request in api.knowledgeRequests)
          (request.query ?? '', request.page),
      ];

      testWidgets("offers knowledge beyond the first page that Workspace's "
          'filtered list never held, and saves what is picked from any page', (
        tester,
      ) async {
        await openWithServerKnowledge(tester);

        await openPicker(tester);
        expect(key('folder-project-option-kb-2'), findsOneWidget);
        // Docs is already the folder's; Bravo and the rest are further on.
        expect(key('folder-project-option-kb-1'), findsNothing);
        expect(key('folder-project-option-kb-3'), findsNothing);
        expect(key('folder-project-option-$notesFile'), findsOneWidget);
        expect(asked(), [('', 1)]);

        await tapAndSettle(tester, 'folder-project-picker-more');
        expect(key('folder-project-option-kb-3'), findsOneWidget);
        expect(key('folder-project-option-kb-4'), findsOneWidget);
        await tapAndSettle(tester, 'folder-project-picker-more');
        expect(key('folder-project-option-kb-5'), findsOneWidget);
        expect(key('folder-project-picker-more'), findsNothing);
        expect(asked(), [('', 1), ('', 2), ('', 3)]);

        await pick(tester, 'kb-5');
        await pick(tester, 'kb-2');
        await tester.tap(key('folder-project-picker-add'));
        await tester.pumpAndSettle();

        // What the server lists is not called unavailable because Workspace's
        // own list, filtered, does not carry it.
        expect(key('folder-project-knowledge-1'), findsOneWidget);
        expect(key('folder-project-knowledge-1-unavailable'), findsNothing);
        expect(key('folder-project-knowledge-2-unavailable'), findsNothing);
        await tester.ensureVisible(key('folder-project-save'));
        await tester.tap(key('folder-project-save'));
        await settle(tester);

        expect((await storedData(tester))['files'], [
          {'type': 'collection', 'id': 'kb-1', 'name': 'Docs'},
          {'type': 'collection', 'id': 'kb-5', 'name': 'Delta'},
          {'type': 'collection', 'id': 'kb-2', 'name': 'Alpha'},
        ]);
        // The picker asked on its own terms and left Workspace's list alone.
        expect(
          api.knowledgeRequests.every(
            (r) => (r.view ?? '').isEmpty && (r.source ?? '').isEmpty,
          ),
          isTrue,
        );
        final workspace = container.read(workspaceKnowledgeProvider).value!;
        expect(workspace.query, 'alpha');
        expect(workspace.view, 'created');
        expect(workspace.items.map((item) => item.id), ['kb-2']);
      });

      testWidgets('searches the server, and a choice survives the list it '
          'was made in being replaced', (tester) async {
        await openWithServerKnowledge(tester);
        await openPicker(tester);

        await search(tester, 'charl');
        expect(asked(), [('', 1), ('charl', 1)]);
        expect(key('folder-project-option-kb-4'), findsOneWidget);
        expect(key('folder-project-option-kb-2'), findsNothing);
        await pick(tester, 'kb-4');

        await search(tester, '');
        expect(asked().last, ('', 1));
        expect(key('folder-project-option-kb-2'), findsOneWidget);
        expect(key('folder-project-option-kb-4'), findsNothing);
        await pick(tester, 'kb-2');
        await tester.tap(key('folder-project-picker-add'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(key('folder-project-save'));
        await tester.tap(key('folder-project-save'));
        await settle(tester);

        expect((await storedData(tester))['files'], [
          {'type': 'collection', 'id': 'kb-1', 'name': 'Docs'},
          {'type': 'collection', 'id': 'kb-4', 'name': 'Charlie'},
          {'type': 'collection', 'id': 'kb-2', 'name': 'Alpha'},
        ]);
        expect(
          api.knowledgeRequests.every(
            (r) => (r.view ?? '').isEmpty && (r.source ?? '').isEmpty,
          ),
          isTrue,
        );
      });

      testWidgets('a page that fails is said so and retried, never read as '
          'the end of the list', (tester) async {
        await openWithServerKnowledge(tester);
        api.knowledgeFailures.add('|1');

        await openPicker(tester);
        expect(find.text('Workspace could not be loaded.'), findsOneWidget);
        expect(find.text('Nothing left to add.'), findsNothing);
        // The files that did load are still offered beside the failure.
        expect(key('folder-project-option-$notesFile'), findsOneWidget);
        await tapAndSettle(tester, 'folder-project-picker-retry');
        expect(find.text('Workspace could not be loaded.'), findsNothing);
        expect(key('folder-project-option-kb-2'), findsOneWidget);

        api.knowledgeFailures.add('|2');
        await tapAndSettle(tester, 'folder-project-picker-more');
        expect(find.text('Workspace could not be loaded.'), findsOneWidget);
        expect(find.text('Nothing left to add.'), findsNothing);
        expect(key('folder-project-option-kb-2'), findsOneWidget);
        expect(key('folder-project-option-kb-3'), findsNothing);
        await tapAndSettle(tester, 'folder-project-picker-retry');
        expect(find.text('Workspace could not be loaded.'), findsNothing);
        expect(key('folder-project-option-kb-3'), findsOneWidget);
        expect(asked(), [('', 1), ('', 1), ('', 2), ('', 2)]);
      });

      testWidgets('a sign-in change while a page is held publishes nothing '
          'from it', (tester) async {
        await openWithServerKnowledge(tester);
        api.knowledgeHolds['|1'] = Completer<void>();

        await tester.ensureVisible(key(addKnowledge));
        await tester.tap(key(addKnowledge));
        await pumpHeld(tester);
        expect(asked(), [('', 1)]);
        container.read(_epochProvider.notifier).rotate();
        api.knowledgeHolds['|1']!.complete();
        await settle(tester);

        expect(key('folder-project-option-kb-2'), findsNothing);
        expect(find.text(ownerChangedMessage), findsOneWidget);
        expect(
          tester
              .widget<ConduitButton>(key('folder-project-picker-add'))
              .onPressed,
          isNull,
        );
        expect(key('folder-project-picker-retry'), findsNothing);
        expect(await queued(tester), isEmpty);
      });

      testWidgets('a page held past closing the picker, or the sheet, is '
          'dropped', (tester) async {
        await openWithServerKnowledge(tester);
        api.knowledgeHolds['|1'] = Completer<void>();

        await tester.ensureVisible(key(addKnowledge));
        await tester.tap(key(addKnowledge));
        await pumpHeld(tester);
        final stale = api.knowledgeHolds['|1']!;
        await tester.tap(key('folder-project-picker-cancel'));
        await tester.pump();

        // The next picker is answered at once; the old page lands after it,
        // carrying knowledge the new list never held.
        api.knowledgeHolds.remove('|1');
        await openPicker(tester);
        expect(key('folder-project-option-kb-2'), findsOneWidget);
        api.knowledge = const [
          WorkspaceKnowledgeSummary(id: 'kb-9', name: 'Stale', userId: 'owner'),
        ];
        stale.complete();
        await settle(tester);
        expect(key('folder-project-option-kb-9'), findsNothing);
        expect(key('folder-project-option-kb-2'), findsOneWidget);

        // Held again, then the whole sheet is dismissed with the picker open.
        api.knowledgeHolds['|1'] = Completer<void>();
        await tester.tap(key('folder-project-picker-cancel'));
        await tester.pump();
        await tester.ensureVisible(key(addKnowledge));
        await tester.tap(key(addKnowledge));
        await pumpHeld(tester);
        await tester.tapAt(const Offset(10, 10));
        await settle(tester);
        expect(key('folder-project-picker-list'), findsNothing);
        api.knowledgeHolds['|1']!.complete();
        await settle(tester);

        expect(tester.takeException(), isNull);
        expect(key('folder-project-form'), findsNothing);
      });

      testWidgets('an older search answered after a newer one is dropped', (
        tester,
      ) async {
        await openWithServerKnowledge(tester);
        await openPicker(tester);
        api.knowledgeHolds['charl|1'] = Completer<void>();

        await tester.enterText(
          find.descendant(
            of: find.byType(ConduitGlassSearchField),
            matching: find.byType(EditableText),
          ),
          'charl',
        );
        await tester.pump(const Duration(milliseconds: 400));
        await pumpHeld(tester);
        await search(tester, 'brav');
        expect(key('folder-project-option-kb-3'), findsOneWidget);

        api.knowledgeHolds['charl|1']!.complete();
        await settle(tester);
        expect(asked(), [('', 1), ('charl', 1), ('brav', 1)]);
        expect(key('folder-project-option-kb-3'), findsOneWidget);
        expect(key('folder-project-option-kb-4'), findsNothing);
      });
    });

    testWidgets('entering the folder starts the draft on its saved model, '
        'with Advanced off', (tester) async {
      await open(
        tester,
        project(
          data: {
            'model_ids': ['retired', 'm-b'],
          },
        ),
        liveFolders: true,
      );
      await settle(tester);
      await settle(tester);

      expect(container.read(selectedModelProvider)?.id, 'm-b');
      expect(container.read(pendingFolderIdProvider), 'work');
      expect(find.text('Model B'), findsOneWidget);
    });

    testWidgets('a folder whose saved models are all gone says so once', (
      tester,
    ) async {
      await open(
        tester,
        project(
          data: {
            'model_ids': ['retired'],
          },
        ),
        liveFolders: true,
        overrides: [
          // The user's own default, which the draft falls back to.
          defaultModelProvider.overrideWith((ref) async {
            ref.read(selectedModelProvider.notifier).set(modelA);
            return modelA;
          }),
        ],
      );
      await settle(tester);
      await settle(tester);

      expect(container.read(selectedModelProvider)?.id, 'm-a');
      expect(
        find.text(
          "This folder's default model isn't available, so your default "
          'model is used.',
        ),
        findsOneWidget,
      );
      expect(container.read(folderDraftModelNoticeProvider), isNull);
    });

    group('a folder that saves two models', () {
      Finder sendButton() => find.byKey(const ValueKey('primary-btn-send'));

      Future<void> enterDraft(WidgetTester tester, String text) async {
        await tester.enterText(find.byType(TextField).first, text);
        await tester.pump();
      }

      Future<void> openComparing(
        WidgetTester tester, {
        List<Override> overrides = const <Override>[],
        bool branches = false,
      }) async {
        overrides = [isOnlineProvider.overrideWithValue(true), ...overrides];
        await open(
          tester,
          project(
            data: {
              'model_ids': ['m-a', 'm-b'],
            },
          ),
          liveFolders: true,
          overrides: overrides,
          branches: branches,
        );
        await settle(tester);
        await settle(tester);
      }

      Future<List<String>> chatIds(WidgetTester tester) async {
        final chats = await pumpDatabaseOperation(
          tester,
          () => db.chatsDao.watchChatList().first,
        );
        return [
          for (final chat in chats)
            if (chat.id.startsWith('local:')) chat.id,
        ];
      }

      testWidgets('starts the draft comparing both and names them, with '
          'Advanced off', (tester) async {
        await openComparing(tester);

        expect(
          container
              .read(folderDraftComparisonModelsProvider)
              ?.map((model) => model.id),
          ['m-a', 'm-b'],
        );
        expect(find.text('Model A + Model B'), findsOneWidget);
        expect(container.read(selectedModelProvider)?.id, 'm-a');
        expect(container.read(pendingFolderIdProvider), 'work');
        expect(container.read(folderDraftComparisonNoticeProvider), isNull);
      });

      testWidgets('three saved models cannot be one comparison, so the draft '
          'starts on the first and says so once', (tester) async {
        await open(
          tester,
          project(
            data: {
              'model_ids': ['m-a', 'm-b', 'm-a'],
            },
          ),
          liveFolders: true,
          overrides: [isOnlineProvider.overrideWithValue(true)],
        );
        await settle(tester);
        await settle(tester);

        expect(container.read(folderDraftComparisonModelsProvider), isNull);
        expect(container.read(selectedModelProvider)?.id, 'm-a');
        expect(find.text('Model A'), findsOneWidget);
        expect(
          find.text(
            "This project's saved models can't all be used, so the chat "
            'starts with fewer of them. A comparison uses exactly two.',
          ),
          findsOneWidget,
        );
        expect(container.read(folderDraftComparisonNoticeProvider), isNull);
      });

      testWidgets('Send admits one comparison in the folder and opens the '
          'chat', (tester) async {
        await openComparing(tester);

        await enterDraft(tester, 'Compare these two');
        await tester.tap(sendButton());
        await settle(tester);

        final ids = await chatIds(tester);
        expect(ids, hasLength(1));
        final rows = await tester.runAsync(
          () => db.messagesDao.getForChat(ids.single),
        );
        expect(rows!.where((row) => row.role == 'user'), hasLength(1));
        expect(
          rows
              .where((row) => row.role == 'assistant')
              .map((row) => row.model)
              .toList(),
          ['m-a', 'm-b'],
        );
        final ops = await tester.runAsync(
          () => db.outboxDao.pendingForChat(ids.single),
        );
        final completions = [
          for (final op in ops!)
            if (op.kind == OutboxKind.requestCompletion.name) op,
        ];
        expect(completions, hasLength(1));
        final payload = RequestCompletionPayload.fromJson(
          jsonDecode(completions.single.payload) as Map<String, dynamic>,
        );
        expect(payload.comparison?.slots.map((slot) => slot.model), [
          'm-a',
          'm-b',
        ]);
        final chat = await tester.runAsync(
          () => db.chatsDao.getChat(ids.single),
        );
        expect(chat?.folderId, 'work');
        expect(
          NavigationService.router.routerDelegate.currentConfiguration.uri.path,
          '/chat',
        );
      });

      group('while the account settings hold the admission', () {
        Future<void> sendHeld(
          WidgetTester tester, {
          bool branches = false,
        }) async {
          await openComparing(tester, branches: branches);
          api.holdSettings = Completer<void>();
          await enterDraft(tester, 'Compare these two');
          await tester.tap(sendButton());
          await tester.pump();
          await pumpDatabaseOperation(
            tester,
            () =>
                api.settingsEntered.future.timeout(const Duration(seconds: 10)),
          );
          // Nothing is written and the page has not moved while it waits.
          expect(await chatIds(tester), isEmpty);
          expect(NavigationService.currentRoute, '/folder/work');
        }

        Future<void> release(WidgetTester tester) async {
          api.holdSettings!.complete();
          await settle(tester);
        }

        Future<void> expectTurnAdmittedInWorkOnce(WidgetTester tester) async {
          final ids = await chatIds(tester);
          expect(ids, hasLength(1));
          final chat = await tester.runAsync(
            () => db.chatsDao.getChat(ids.single),
          );
          expect(chat?.folderId, 'work');
          final rows = await tester.runAsync(
            () => db.messagesDao.getForChat(ids.single),
          );
          expect(rows!.where((row) => row.role == 'user'), hasLength(1));
          expect(rows.where((row) => row.role == 'assistant'), hasLength(2));
          final ops = await tester.runAsync(
            () => db.outboxDao.pendingForChat(ids.single),
          );
          expect(
            ops!.where((op) => op.kind == OutboxKind.requestCompletion.name),
            hasLength(1),
          );
        }

        testWidgets('open the chat once, only after the turn is committed', (
          tester,
        ) async {
          await sendHeld(tester);
          final revision = NavigationService.currentRouteRevision;

          await release(tester);

          await expectTurnAdmittedInWorkOnce(tester);
          expect(NavigationService.currentRoute, '/chat');
          expect(NavigationService.currentRouteRevision, revision + 1);
        });

        testWidgets('a project started meanwhile keeps its own draft while '
            'this turn stays in the project that sent it', (tester) async {
          await sendHeld(tester);
          container.read(pendingFolderIdProvider.notifier).set('other');

          await release(tester);

          await expectTurnAdmittedInWorkOnce(tester);
          expect(container.read(pendingFolderIdProvider), 'other');
          expect(container.read(activeConversationProvider), isNull);
          expect(NavigationService.currentRoute, '/folder/work');
        });

        testWidgets('a page left for another destination does not pull the '
            'user back to the chat', (tester) async {
          await sendHeld(tester);
          NavigationService.router.go('/elsewhere');
          await tester.pumpAndSettle();

          await release(tester);

          await expectTurnAdmittedInWorkOnce(tester);
          expect(NavigationService.currentRoute, '/elsewhere');
        });

        testWidgets('a page kept in a branch left for another does not '
            'take the user to the chat', (tester) async {
          await sendHeld(tester, branches: true);
          NavigationService.router.go('/elsewhere');
          await tester.pumpAndSettle();
          // Still mounted, in the branch no longer shown.
          expect(find.byType(FolderPage, skipOffstage: false), findsOneWidget);

          await release(tester);

          await expectTurnAdmittedInWorkOnce(tester);
          expect(NavigationService.currentRoute, '/elsewhere');
        });

        testWidgets('a page with Project Settings open takes the user to the '
            'chat once they close it', (tester) async {
          await sendHeld(tester);
          await openSheet(tester);
          final prompt = key('folder-project-system-prompt');
          await tester.enterText(prompt, 'Not saved yet');

          await release(tester);

          await expectTurnAdmittedInWorkOnce(tester);
          expect(NavigationService.currentRoute, '/folder/work');
          expect(find.text('Not saved yet'), findsOneWidget);

          Navigator.of(tester.element(prompt)).pop();
          await settle(tester);
          expect(NavigationService.currentRoute, '/chat');
        });

        testWidgets('a page kept behind another route does not take the user '
            'to the chat either', (tester) async {
          await sendHeld(tester);
          unawaited(NavigationService.router.push<void>('/elsewhere'));
          await tester.pumpAndSettle();
          // Still mounted, only no longer the route on top.
          expect(find.byType(FolderPage, skipOffstage: false), findsOneWidget);

          await release(tester);

          await expectTurnAdmittedInWorkOnce(tester);
          expect(NavigationService.currentRoute, isNot('/chat'));
        });
      });

      testWidgets('a comparison the server settings refuse keeps the draft '
          'and the page', (tester) async {
        // An image the chosen models cannot read refuses the whole comparison.
        await openComparing(
          tester,
          overrides: [attachedFilesProvider.overrideWith(_Tray.new)],
        );
        (container.read(attachedFilesProvider.notifier) as _Tray).put(
          FileUploadState(
            file: File('/tmp/picture.png'),
            fileName: 'picture.png',
            fileSize: 1,
            progress: 1,
            status: FileUploadStatus.completed,
            fileId: 'data:image/png;base64,AAAA',
            isImage: false,
          ),
        );
        await tester.pump();

        await enterDraft(tester, 'Compare this picture');
        await tester.tap(sendButton());
        await settle(tester);

        expect(await chatIds(tester), isEmpty);
        expect(
          NavigationService.router.routerDelegate.currentConfiguration.uri.path,
          '/folder/work',
        );
        expect(
          tester
              .widget<TextField>(find.byType(TextField).first)
              .controller!
              .text,
          'Compare this picture',
        );
        // Still a comparison draft: nothing was changed by the refusal.
        expect(container.read(folderDraftComparisonModelsProvider), isNotNull);
      });

      testWidgets('picking a model in the picker, even the first one, sends to '
          'that one model', (tester) async {
        // The picker's model icons use the image cache's temporary directory.
        useTemporaryFolder();
        await openComparing(tester);

        await tester.tap(
          find.byKey(const ValueKey<String>('folder-page-model-selector')),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        // The sheet slides in; pumpAndSettle never settles under it.
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 150));
        }
        await tester.tap(
          find.descendant(
            of: find.byType(ModelSelectorSheet),
            matching: find.text('Model A'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(container.read(folderDraftComparisonModelsProvider), isNull);
        expect(find.text('Model A'), findsOneWidget);

        await enterDraft(tester, 'Just this one');
        await tester.tap(sendButton());
        await settle(tester);

        final ids = await chatIds(tester);
        final rows = await tester.runAsync(
          () => db.messagesDao.getForChat(ids.single),
        );
        expect(rows!.where((row) => row.role == 'assistant'), hasLength(1));
      });
    });

    testWidgets('a picker is titled for what it adds and goes back to the '
        'form', (tester) async {
      await open(tester, project(permission: 'write'));
      await openSheet(tester);

      await tester.ensureVisible(key('folder-project-add-model'));
      await tester.pump();
      await tester.tap(key('folder-project-add-model'));
      await settle(tester);
      expect(
        find.descendant(
          of: find.byType(FolderProjectSettingsSheet),
          matching: find.text('Add Model'),
        ),
        findsOneWidget,
      );
      expect(find.text('Project Settings'), findsNothing);
      // Nothing checked yet: nothing to add.
      expect(
        tester
            .widget<ConduitButton>(key('folder-project-picker-add'))
            .onPressed,
        isNull,
      );

      await tester.tap(key('folder-project-picker-cancel'));
      await settle(tester);
      expect(key('folder-project-form'), findsOneWidget);
      expect(find.text('Project Settings'), findsWidgets);
    });

    testWidgets('Cancel sends nothing', (tester) async {
      await open(tester, project(permission: 'write'));
      await openSheet(tester);

      await tester.tap(key('folder-project-model-1-remove'));
      await tester.pump();
      await tester.ensureVisible(key('folder-project-cancel'));
      await tester.tap(key('folder-project-cancel'));
      await settle(tester);

      // An edit is never dropped without asking; Keep editing keeps it.
      expect(find.text('Discard changes?'), findsOneWidget);
      await tester.tap(find.text('Keep Editing'));
      await settle(tester);
      expect(key('folder-project-model-1'), findsNothing);
      expect(key('folder-project-save'), findsOneWidget);

      // The back gesture asks the same; Discard closes without saving.
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.text('Discard changes?'), findsOneWidget);
      await tester.tap(find.text('Discard'));
      await settle(tester);

      expect(key('folder-project-save'), findsNothing);
      expect(await queued(tester), isEmpty);
      final row = await tester.runAsync(() => db.foldersDao.getFolder('work'));
      expect(row!.dirty, isFalse);
      expect((await storedData(tester))['model_ids'], ['retired', 'm-a']);
      expect(api.updateCalls, 0);
    });

    testWidgets(
      'the form follows the server unless this device has unsent edits',
      (tester) async {
        await open(
          tester,
          project(),
          liveFolders: true,
          detail: project(
            data: {
              'model_ids': ['m-from-server'],
            },
          ),
        );
        await openSheet(tester);
        expect(
          find.descendant(
            of: key('folder-project-model-0'),
            matching: find.text('m-from-server'),
          ),
          findsOneWidget,
        );

        // An edit made offline and not pushed yet is what the form shows.
        await tester.tap(key('folder-project-cancel'));
        await settle(tester);
        await tester.runAsync(
          () => db.foldersDao.patchFolderDataWithOutbox(
            id: 'work',
            dataPatch: {
              'model_ids': ['m-offline'],
            },
          ),
        );
        // The page lists the folder from the database, so it shows the edit.
        await settle(tester);
        await openSheet(tester);
        expect(
          find.descendant(
            of: key('folder-project-model-0'),
            matching: find.text('m-offline'),
          ),
          findsOneWidget,
        );
        expect(find.text('m-from-server'), findsNothing);
      },
    );

    testWidgets('a collection the server no longer lists is shown and kept', (
      tester,
    ) async {
      await open(
        tester,
        project(
          data: {
            'files': [
              {'type': 'collection', 'id': 'kb-gone', 'name': 'Old docs'},
            ],
          },
        ),
      );
      await openSheet(tester);

      expect(key('folder-project-knowledge-0-unavailable'), findsOneWidget);
      await chooseOption(
        tester,
        opener: 'folder-project-add-model',
        option: 'm-a',
      );
      await tester.ensureVisible(key('folder-project-save'));
      await tester.tap(key('folder-project-save'));
      await settle(tester);

      final data = await storedData(tester);
      expect(data['files'], [
        {'type': 'collection', 'id': 'kb-gone', 'name': 'Old docs'},
      ]);
      expect(data['model_ids'], ['m-a']);
    });

    testWidgets('a deleted individual file is shown and kept; one the server '
        'cannot vouch for either way is not called deleted', (tester) async {
      await open(
        tester,
        project(
          data: {
            'files': [
              {'type': 'file', 'id': 'file-gone', 'name': 'Old notes.txt'},
              {'type': 'file', 'id': 'file-shared', 'name': 'Shared.pdf'},
              {'type': 'file', 'id': 'file-flaky', 'name': 'Flaky.pdf'},
              {'type': 'file', 'id': 'file-gone', 'name': 'Old notes.txt'},
            ],
          },
        ),
        fileStatus: {'file-gone': 404, 'file-flaky': 500},
      );
      await openSheet(tester);

      expect(key('folder-project-knowledge-0-unavailable'), findsOneWidget);
      // The shared file is in nobody's first page of files, and is valid.
      expect(key('folder-project-knowledge-1-unavailable'), findsNothing);
      // A failed lookup is unknown, not deletion.
      expect(key('folder-project-knowledge-2-unavailable'), findsNothing);
      expect(key('folder-project-knowledge-3-unavailable'), findsOneWidget);
      // Each file is asked about once.
      expect(api.fileLookups.toSet(), {
        'file-gone',
        'file-shared',
        'file-flaky',
      });
      expect(api.fileLookups, hasLength(3));

      await chooseOption(
        tester,
        opener: 'folder-project-add-model',
        option: 'm-a',
      );
      await tester.ensureVisible(key('folder-project-save'));
      await tester.tap(key('folder-project-save'));
      await settle(tester);

      final data = await storedData(tester);
      expect(data['files'], [
        {'type': 'file', 'id': 'file-gone', 'name': 'Old notes.txt'},
        {'type': 'file', 'id': 'file-shared', 'name': 'Shared.pdf'},
        {'type': 'file', 'id': 'file-flaky', 'name': 'Flaky.pdf'},
        {'type': 'file', 'id': 'file-gone', 'name': 'Old notes.txt'},
      ]);
      expect(data['model_ids'], ['m-a']);
    });

    testWidgets('a recipient the server says cannot write is refused even '
        'though the cached grant was write', (tester) async {
      // GET /folders/{id}: write_access and access_grants, none of the shared
      // listing's own shared / permission.
      final fresh = project()
        ..['write_access'] = false
        ..['user_id'] = 'someone-else'
        ..['access_grants'] = [
          {
            'principal_type': 'user',
            'principal_id': 'me',
            'permission': 'read',
          },
        ];
      await open(
        tester,
        project(permission: 'write'),
        role: 'user',
        detail: fresh,
      );
      await openSheet(tester);
      await tester.tap(key('folder-project-model-1-remove'));
      await tester.pump();
      await tester.ensureVisible(key('folder-project-save'));
      await tester.tap(key('folder-project-save'));
      await settle(tester);

      expect(find.text(readOnlyMessage), findsOneWidget);
      expect(await queued(tester), isEmpty);
      expect((await storedData(tester))['model_ids'], ['retired', 'm-a']);
      // The edit is still in the open form.
      expect(key('folder-project-model-1'), findsNothing);
      expect(key('folder-project-save'), findsOneWidget);
    });

    testWidgets('a grant lowered while the editor was open is not written', (
      tester,
    ) async {
      await open(tester, project(permission: 'write'));
      await openSheet(tester);
      await tester.tap(key('folder-project-model-1-remove'));
      await tester.pump();

      // A pull lowers the grant to read before Save.
      await tester.runAsync(
        () => db.foldersDao.replaceServerFolders([project(permission: 'read')]),
      );
      await tester.ensureVisible(key('folder-project-save'));
      await tester.tap(key('folder-project-save'));
      await settle(tester);

      expect(find.text(readOnlyMessage), findsOneWidget);
      expect(await queued(tester), isEmpty);
      // The sheet stays open with the edit still in it.
      expect(key('folder-project-model-1'), findsNothing);
      expect(key('folder-project-save'), findsOneWidget);
    });

    testWidgets('another account signing in while it is open writes nothing', (
      tester,
    ) async {
      await open(tester, project(permission: 'write'));
      await openSheet(tester);
      await tester.tap(key('folder-project-model-1-remove'));
      await tester.pump();

      container.read(_epochProvider.notifier).rotate();
      await tester.ensureVisible(key('folder-project-save'));
      await tester.tap(key('folder-project-save'));
      await settle(tester);

      expect(find.text(ownerChangedMessage), findsOneWidget);
      expect(await queued(tester), isEmpty);
      expect((await storedData(tester))['model_ids'], ['retired', 'm-a']);
    });

    testWidgets(
      'on the native iOS 26 sheet it edits and saves from a phone with the keyboard up',
      (tester) async {
        await open(tester, project(permission: 'write'), native: true);
        await openSheet(tester, native: true);

        // Entering text, scrolling to Save and saving all happen with the
        // software keyboard covering the bottom of the view.
        tester.view.viewInsets = const FakeViewPadding(bottom: 336);
        tester.view.padding = const FakeViewPadding(top: 62);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: key('folder-project-system-prompt'),
            matching: find.byType(EditableText),
          ),
          'Answer in French',
        );
        await tester.pump();
        await tester.scrollUntilVisible(
          key('folder-project-add-model'),
          120,
          scrollable: find
              .descendant(
                of: key('folder-project-form'),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await chooseOption(
          tester,
          opener: 'folder-project-add-model',
          option: 'm-b',
        );
        // The form list is lazy and the picker shared its scroll position.
        await tester.scrollUntilVisible(
          key('folder-project-model-2'),
          120,
          scrollable: find
              .descendant(
                of: key('folder-project-form'),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        expect(key('folder-project-model-2'), findsOneWidget);
        await tester.ensureVisible(key('folder-project-save'));
        await tester.pumpAndSettle();
        expect(
          tester.getBottomLeft(key('folder-project-save')).dy,
          lessThanOrEqualTo(844 - 336),
        );
        expect(
          tester.getBottomLeft(key('folder-project-cancel')).dy,
          lessThanOrEqualTo(844 - 336),
        );

        tester.view.viewInsets = FakeViewPadding.zero;
        tester.view.padding = const FakeViewPadding(top: 62, bottom: 34);
        await tester.pumpAndSettle();
        final savedMessage = AppLocalizations.of(
          tester.element(key('folder-project-form')),
        )!.saved;
        await tester.tap(key('folder-project-save'));
        await settle(tester);

        expect(tester.takeException(), isNull);
        expect(
          key('folder-project-failure').evaluate().isEmpty
              ? null
              : tester.widget<Text>(key('folder-project-failure')).data,
          isNull,
        );
        expect(key('folder-project-save'), findsNothing);
        final data = await storedData(tester);
        expect(data['model_ids'], ['retired', 'm-a', 'm-b']);
        expect(data['system_prompt'], 'Answer in French');
        expect(data['custom'], {'k': 1});
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text(savedMessage), findsOneWidget);
      },
    );
  });
}

Widget _buildHarness({
  ApiService? api,
  List<Conversation> conversations = const <Conversation>[],
  List<Folder> folders = const <Folder>[],
  AppSettings settings = const AppSettings(),
  bool useCupertino = false,
}) {
  final container = _createContainer(
    api: api,
    conversations: conversations,
    folders: folders,
    settings: settings,
  );
  addTearDown(container.dispose);
  return _buildHarnessFromContainer(container, useCupertino: useCupertino);
}

ProviderContainer _createContainer({
  ApiService? api,
  List<Conversation> conversations = const <Conversation>[],
  List<Folder> folders = const <Folder>[],
  AppSettings settings = const AppSettings(),
  bool isAuthenticated = false,
  bool reviewerMode = false,
  Model? selectedModel,
  // False for a draft with no model picked yet.
  bool modelPicked = true,
  List<Model>? availableModels,
  Conversation? activeConversation,
  List<ChatMessage> initialMessages = const <ChatMessage>[],
  AppDatabase? database,
  // Read the folder list from [database], as the app does, instead of the
  // fixed [folders].
  bool liveFolders = false,
  List<Override> extraOverrides = const <Override>[],
}) {
  final resolvedSelectedModel =
      selectedModel ?? const Model(id: 'model-1', name: 'Model 1');
  final resolvedModels = availableModels ?? <Model>[resolvedSelectedModel];
  return ProviderContainer(
    overrides: [
      appSettingsProvider.overrideWithValue(settings),
      apiServiceProvider.overrideWithValue(api),
      appDatabaseProvider.overrideWith((ref) => database),
      isAuthenticatedProvider2.overrideWithValue(isAuthenticated),
      if (isAuthenticated) authTokenProvider3.overrideWithValue('test-token'),
      reviewerModeProvider.overrideWithValue(reviewerMode),
      selectedModelProvider.overrideWith(
        () => _SeededSelectedModelNotifier(
          modelPicked ? resolvedSelectedModel : null,
        ),
      ),
      activeConversationProvider.overrideWith(
        () => _SeededActiveConversationNotifier(activeConversation),
      ),
      chatMessagesProvider.overrideWith(
        () => _SeededChatMessagesNotifier(initialMessages),
      ),
      optimizedStorageServiceProvider.overrideWithValue(
        _FakeOptimizedStorageService(),
      ),
      isChatStreamingProvider.overrideWith((ref) => ref.watch(_streams)),
      conversationsProvider.overrideWith(
        () => _TestConversations(conversations),
      ),
      modelsProvider.overrideWith(() => _TestModels(resolvedModels)),
      if (!liveFolders)
        foldersProvider.overrideWith(() => _TestFolders(folders)),
      toolsListProvider.overrideWith(_TestToolsList.new),
      ...extraOverrides,
    ],
  );
}

Widget _buildHarnessFromContainer(
  ProviderContainer container, {
  bool useCupertino = false,
  Listenable? routerRefreshListenable,
  // Puts the folder under the chat list, as the app's shell route does.
  GlobalKey<ResponsiveDrawerLayoutState>? chatList,
  // Puts the folder and the chat in one branch of an indexed shell, and
  // `/elsewhere` in another, as the app's router does, so leaving the folder
  // keeps it mounted out of sight.
  bool branches = false,
}) {
  final shellRoutes = <RouteBase>[
    GoRoute(
      path: '/folder/:id',
      name: RouteNames.folder,
      builder: (context, state) {
        final folderId = state.pathParameters['id']!;
        return FolderPage(folderId: folderId);
      },
    ),
    GoRoute(
      path: '/chat',
      name: RouteNames.chat,
      pageBuilder: (context, state) => container.read(_chatPage),
    ),
  ];
  final router = GoRouter(
    initialLocation: '/folder/work',
    refreshListenable: routerRefreshListenable,
    routes: [
      if (branches)
        StatefulShellRoute.indexedStack(
          builder: (context, state, shell) => shell,
          branches: [
            StatefulShellBranch(initialLocation: '/chat', routes: shellRoutes),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: '/elsewhere',
                  builder: (context, state) =>
                      const Scaffold(body: SizedBox.shrink()),
                ),
              ],
            ),
          ],
        )
      else if (chatList == null)
        ...shellRoutes
      else
        ShellRoute(
          builder: (context, state, child) => ResponsiveDrawerLayout(
            key: chatList,
            maxFraction: 1.0,
            edgeFraction: 1.0,
            drawer: const Text('Chat list'),
            child: child,
          ),
          routes: shellRoutes,
        ),
      if (!branches)
        GoRoute(
          path: '/elsewhere',
          builder: (context, state) => const Scaffold(body: SizedBox.shrink()),
        ),
    ],
  );
  attachRouterForTest(router);

  return UncontrolledProviderScope(
    container: container,
    child: useCupertino
        ? CupertinoApp.router(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) =>
                LegacyDesignCompatibility(child: child!),
            routerConfig: router,
          )
        : MaterialApp.router(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
          ),
  );
}

class _TestConversations extends Conversations {
  _TestConversations(this.conversations);

  final List<Conversation> conversations;

  @override
  Future<List<Conversation>> build() async => conversations;
}

class _TestModels extends Models {
  _TestModels([this.models = const [Model(id: 'model-1', name: 'Model 1')]]);

  final List<Model> models;

  @override
  Future<List<Model>> build() async => models;
}

class _SeededSelectedModelNotifier extends SelectedModel {
  _SeededSelectedModelNotifier(this.initialModel);

  final Model? initialModel;

  @override
  Model? build() => initialModel;
}

class _TestFolders extends Folders {
  _TestFolders(this.folders);

  final List<Folder> folders;

  @override
  Future<List<Folder>> build() async => folders;
}

class _TestToolsList extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

class _SeededActiveConversationNotifier extends ActiveConversationNotifier {
  _SeededActiveConversationNotifier(this.initialConversation);

  final Conversation? initialConversation;

  @override
  Conversation? build() => initialConversation;
}

class _SeededChatMessagesNotifier extends ChatMessagesNotifier {
  _SeededChatMessagesNotifier(this.initialMessages);

  final List<ChatMessage> initialMessages;

  @override
  List<ChatMessage> build() => List<ChatMessage>.from(initialMessages);
}

class _FakeOptimizedStorageService extends Fake
    implements OptimizedStorageService {
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

/// The composer's tray, holding a file that was picked and uploaded elsewhere.
class _Tray extends AttachedFilesNotifier {
  void put(FileUploadState file) => state = [...state, file];
}

class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();

  /// A new sign-in session: another account, or a sign-out and back in.
  void rotate() => state = Object();
}

final _epochProvider = NotifierProvider<_Epoch, Object>(_Epoch.new);

class _NoDrainEngine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

class _OpenFolderDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

class _FixedFolderDirectProfiles extends DirectConnectionProfilesController {
  _FixedFolderDirectProfiles(this.profile, {this.after});

  final DirectConnectionProfile profile;
  final Future<void>? after;

  @override
  Future<List<DirectConnectionProfile>> build() async {
    await after;
    return [profile];
  }
}

class _IdleFolderDirectDiscovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

class _WaitingFolderDirectAdapter implements DirectProviderAdapter {
  final events = StreamController<DirectStreamEvent>();
  final done = Completer<void>();
  final asked = Completer<void>();

  @override
  String get key => kOllamaAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    if (!asked.isCompleted) asked.complete();
    return DirectCompletionRun(
      id: 'folder-run-1',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: events.stream,
      cancelToken: CancelToken(),
      done: done.future,
    );
  }

  Future<void> finish() async {
    await events.close();
    if (!done.isCompleted) done.complete();
  }
}

class _TestKnowledge extends WorkspaceKnowledge {
  @override
  Future<WorkspaceCollectionState<WorkspaceKnowledgeSummary>> build() async =>
      const WorkspaceCollectionState(
        items: [
          WorkspaceKnowledgeSummary(id: 'kb-1', name: 'Docs', userId: 'owner'),
        ],
        total: 1,
      );
}

/// The Workspace screen's list as someone left it: searched and filtered, so
/// it holds one match and says there is nothing more.
class _FilteredKnowledge extends WorkspaceKnowledge {
  @override
  Future<WorkspaceCollectionState<WorkspaceKnowledgeSummary>> build() async =>
      const WorkspaceCollectionState(
        query: 'alpha',
        view: 'created',
        items: [
          WorkspaceKnowledgeSummary(id: 'kb-2', name: 'Alpha', userId: 'owner'),
        ],
        total: 1,
      );
}

class _TestUserFiles extends UserFiles {
  _TestUserFiles(this.files);

  final List<FileInfo> files;

  @override
  Future<List<FileInfo>> build() async => files;
}

class _QuietAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    '{}',
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

/// Save says that the server is away, and the sheet stays for another try.
Future<void> _saveWhileAway(
  WidgetTester tester,
  _FakeFolderApiService api,
) async {
  api.away = true;
  await tester.ensureVisible(find.text('Save'));
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
  expect(find.textContaining('Unable to connect to server'), findsOneWidget);
  api.away = false;
  await tester.pump(const Duration(seconds: 10));
  await tester.pumpAndSettle();
}

class _FakeFolderApiService extends Fake implements ApiService {
  bool away = false;
  String? lastUpdatedName;
  Map<String, dynamic>? lastUpdatedMeta;
  Map<String, dynamic>? lastUpdatedData;

  Map<String, dynamic> _folder = <String, dynamic>{
    'id': 'work',
    'name': 'Server Work',
    'meta': <String, dynamic>{'icon': 'briefcase'},
    'data': <String, dynamic>{'system_prompt': 'Be helpful'},
    'items': <String, dynamic>{'chats': <String>[]},
  };

  @override
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    Object? authSnapshot,
  }) async {
    if (id != 'work') {
      return null;
    }
    return Map<String, dynamic>.from(_folder);
  }

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    Object? authSnapshot,
  }) async => <String, dynamic>{};

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    String? parentId,
  }) async {
    if (away) throw const OpenWebUiNotConnectedException();
    lastUpdatedName = name;
    lastUpdatedMeta = meta == null ? null : Map<String, dynamic>.from(meta);
    lastUpdatedData = data == null ? null : Map<String, dynamic>.from(data);

    final updatedFolder = Map<String, dynamic>.from(_folder);
    if (name != null) {
      updatedFolder['name'] = name;
    }
    if (meta != null) {
      updatedFolder['meta'] = Map<String, dynamic>.from(meta);
    }
    if (data != null) {
      updatedFolder['data'] = Map<String, dynamic>.from(data);
    }
    if (parentId != null) {
      updatedFolder['parent_id'] = parentId;
    }
    _folder = updatedFolder;

    return Map<String, dynamic>.from(_folder);
  }
}
