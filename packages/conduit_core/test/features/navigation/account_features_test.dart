import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_access.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/code_execution.dart'
    show codeExecutionAvailableProvider;
import 'package:conduit_core/features/navigation/models/account_features.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/account_features_provider.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/features/notifications/providers/notification_target_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

SidebarTabAvailability _availability({
  bool hermesOnly = false,
  bool hasOpenWebUi = true,
  bool hermesEnabled = false,
  bool notes = true,
  bool terminal = true,
  bool channels = true,
}) => SidebarTabAvailability(
  hermesOnly: hermesOnly,
  hasOpenWebUi: hasOpenWebUi,
  hermesEnabled: hermesEnabled,
  notesEnabled: notes,
  terminalEnabled: terminal,
  channelsEnabled: channels,
);

const _member = User(
  id: 'member',
  username: 'member',
  email: 'member@example.test',
  role: 'user',
);

void main() {
  group('sidebar destinations', () {
    test('an Open WebUI account shows each feature its server allows', () {
      check(visibleSidebarTabs(_availability())).deepEquals(<SidebarTabId>[
        SidebarTabId.chats,
        SidebarTabId.notes,
        SidebarTabId.terminal,
        SidebarTabId.channels,
      ]);
      check(
        visibleSidebarTabs(_availability(notes: false, terminal: false)),
      ).deepEquals(<SidebarTabId>[SidebarTabId.chats, SidebarTabId.channels]);
    });

    test('Hermes sits beside chats, and replaces them when alone', () {
      check(visibleSidebarTabs(_availability(hermesEnabled: true)))
          .deepEquals(<SidebarTabId>[
            SidebarTabId.chats,
            SidebarTabId.hermes,
            SidebarTabId.notes,
            SidebarTabId.terminal,
            SidebarTabId.channels,
          ]);
      // Hermes in charge hides Open WebUI's own surfaces, even with a
      // retained account.
      check(visibleSidebarTabs(_availability(hermesOnly: true)))
          .deepEquals(<SidebarTabId>[SidebarTabId.hermes]);
    });

    test('Direct only has chats alone', () {
      check(visibleSidebarTabs(_availability(hasOpenWebUi: false)))
          .deepEquals(<SidebarTabId>[SidebarTabId.chats]);
    });

    test('a chat a native screen hands back opens from the Chats list, '
        'which Hermes alone does not have', () {
      Conversation chat(String id) => Conversation(
        id: id,
        title: 'Tide tables',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );
      final listed = [chat('chat-ebb'), chat('chat-flood')];

      for (final availability in [
        _availability(),
        _availability(hermesEnabled: true),
        _availability(hasOpenWebUi: false),
      ]) {
        check(
          handedBackChat(
            'chat-flood',
            listed: listed,
            availability: availability,
          ),
        ).identicalTo(listed[1]);
        // Deleted, or another account's, since the screen listed it.
        check(
          handedBackChat(
            'chat-gone',
            listed: listed,
            availability: availability,
          ),
        ).isNull();
      }
      check(
        handedBackChat(
          'chat-flood',
          listed: listed,
          availability: _availability(hermesOnly: true),
        ),
      ).isNull();
    });
  });

  group('the interpreter, for any model', () {
    const config = BackendConfig(
      serverId: 's1',
      enableCodeInterpreter: true,
      codeInterpreterEngine: 'jupyter',
    );
    final allowed = <String, dynamic>{
      'features': <String, dynamic>{'code_interpreter': true},
    };

    test('runs where the server and the account allow it', () {
      check(
        codeInterpreterServerBlock(
          config: config,
          serverId: 's1',
          user: _member,
          permissions: allowed,
        ),
      ).isNull();
    });

    test('says why it does not', () {
      check(
        codeInterpreterServerBlock(
          config: config,
          serverId: 'other',
          user: _member,
          permissions: allowed,
        ),
      ).equals(CodeInterpreterBlock.unverified);
      check(
        codeInterpreterServerBlock(
          config: const BackendConfig(
            serverId: 's1',
            enableCodeInterpreter: true,
            codeInterpreterEngine: 'pyodide',
          ),
          serverId: 's1',
          user: _member,
          permissions: allowed,
        ),
      ).equals(CodeInterpreterBlock.unsupportedEngine);
      check(
        codeInterpreterServerBlock(
          config: config,
          serverId: 's1',
          user: _member,
          permissions: const <String, dynamic>{'features': <String, dynamic>{}},
        ),
      ).equals(CodeInterpreterBlock.noPermission);
    });
  });

  group('accountFeaturesProvider', () {
    ProviderContainer container({
      SidebarTabAvailability? sidebar,
      bool flags = true,
      WorkspaceCapabilities workspace = WorkspaceCapabilities.none,
      Future<Map<String, dynamic>> Function()? permissions,
      // The signed-in user's role, for the admin flag's own rule; without
      // one, the flag is given as [flags].
      String? role,
    }) {
      final c = ProviderContainer(
        overrides: [
          sidebarTabAvailabilityProvider.overrideWithValue(
            sidebar ?? _availability(),
          ),
          foldersAvailableProvider.overrideWithValue(flags),
          calendarAvailableProvider.overrideWithValue(flags),
          automationsAvailableProvider.overrideWithValue(flags),
          notificationTargetsAvailableProvider.overrideWithValue(flags),
          memoriesPermittedProvider.overrideWith((ref) async => flags),
          codeInterpreterAvailableProvider.overrideWithValue(flags),
          codeExecutionAvailableProvider.overrideWithValue(flags),
          if (permissions == null) ...[
            openWebUiImageGenerationAllowedProvider.overrideWithValue(flags),
            openWebUiWebSearchAllowedProvider.overrideWithValue(flags),
          ] else ...[
            openWebUiAccountAvailableProvider.overrideWithValue(true),
            currentUserProvider.overrideWith((ref) async => _member),
            userPermissionsProvider.overrideWith((ref) => permissions()),
          ],
          workspaceCapabilitiesProvider.overrideWith((ref) async => workspace),
          if (role == null)
            openWebUiAdminPanelOfferedProvider.overrideWithValue(flags)
          else ...[
            if (permissions == null)
              openWebUiAccountAvailableProvider.overrideWithValue(true),
            openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
            currentUserProvider2.overrideWithValue(
              User(
                id: 'u1',
                username: 'u1',
                email: 'u1@example.test',
                role: role,
              ),
            ),
          ],
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    Future<AccountFeatures> settled(ProviderContainer c) async {
      final sub = c.listen(accountFeaturesProvider, (_, _) {});
      addTearDown(sub.close);
      await c.read(memoriesPermittedProvider.future);
      await c.read(workspaceCapabilitiesProvider.future);
      return c.read(accountFeaturesProvider);
    }

    test('gathers every flag and the sections the account manages', () async {
      final features = await settled(
        container(
          workspace: const WorkspaceCapabilities(
            prompts: WorkspaceSectionCapabilities(manage: true),
            models: WorkspaceSectionCapabilities(manage: true),
          ),
        ),
      );
      check(features.folders).isTrue();
      check(features.calendar).isTrue();
      check(features.automations).isTrue();
      check(features.webhooks).isTrue();
      check(features.memories).isTrue();
      check(features.codeInterpreter).isTrue();
      check(features.codeExecution).isTrue();
      check(features.imageGeneration).isTrue();
      check(features.webSearch).isTrue();
      check(features.adminPanel).isTrue();
      check(features.workspaceSections).deepEquals(<WorkspaceSection>[
        WorkspaceSection.models,
        WorkspaceSection.prompts,
      ]);
      check(features.sidebarTabs).contains(SidebarTabId.notes);
    });

    test('Hermes in charge hides the calendar, tasks and workspace', () async {
      final features = await settled(
        container(
          sidebar: _availability(hermesOnly: true),
          workspace: WorkspaceCapabilities.all,
        ),
      );
      check(features.calendar).isFalse();
      check(features.automations).isFalse();
      check(features.workspaceSections).isEmpty();
      check(features.sidebarTabs)
          .deepEquals(<SidebarTabId>[SidebarTabId.hermes]);
    });

    test('image generation and web search wait for the permissions', () async {
      final loading = container(
        permissions: () => Completer<Map<String, dynamic>>().future,
      );
      check(await settled(loading))
        ..has((f) => f.imageGeneration, 'imageGeneration').isFalse()
        ..has((f) => f.webSearch, 'webSearch').isFalse();
      // The phone's own gate still lets the composer offer them meanwhile.
      check(loading.read(imageGenerationAvailableProvider)).isTrue();

      final failed = container(
        permissions: () async => throw StateError('offline'),
      );
      final failing = failed.listen(userPermissionsProvider, (_, _) {});
      addTearDown(failing.close);
      await check(failed.read(userPermissionsProvider.future)).throws();
      check(await settled(failed))
        ..has((f) => f.imageGeneration, 'imageGeneration').isFalse()
        ..has((f) => f.webSearch, 'webSearch').isFalse();

      // Read once, then refreshed (as app start-up does), its answer held.
      const allowed = <String, dynamic>{
        'features': <String, dynamic>{
          'image_generation': true,
          'web_search': true,
        },
      };
      final refreshed = Completer<Map<String, dynamic>>();
      var reads = 0;
      final loaded = container(
        permissions: () =>
            ++reads == 1 ? Future.value(allowed) : refreshed.future,
      );
      final reading = loaded.listen(userPermissionsProvider, (_, _) {});
      addTearDown(reading.close);
      await loaded.read(userPermissionsProvider.future);
      check(await settled(loaded))
        ..has((f) => f.imageGeneration, 'imageGeneration').isTrue()
        ..has((f) => f.webSearch, 'webSearch').isTrue();

      // While they refresh, the old answer no longer counts.
      loaded.invalidate(userPermissionsProvider);
      check(loaded.read(userPermissionsProvider).isLoading).isTrue();
      check(loaded.read(accountFeaturesProvider))
        ..has((f) => f.imageGeneration, 'imageGeneration').isFalse()
        ..has((f) => f.webSearch, 'webSearch').isFalse();

      // Settled again, they count again.
      refreshed.complete(allowed);
      await loaded.read(userPermissionsProvider.future);
      check(loaded.read(accountFeaturesProvider))
        ..has((f) => f.imageGeneration, 'imageGeneration').isTrue()
        ..has((f) => f.webSearch, 'webSearch').isTrue();
    });

    test('a changed answer makes a different snapshot', () async {
      final on = await settled(container());
      final off = await settled(container(flags: false));
      check(on == off).isFalse();
      check(on == await settled(container())).isTrue();
      check(off.memories).isFalse();
      check(off.adminPanel).isFalse();
    });

    test('the Admin Panel follows the signed-in role: an admin only, never '
        'a role the app does not know', () async {
      for (final (role, offered) in [
        ('admin', true),
        ('user', false),
        ('pending', false),
        ('superuser', false),
      ]) {
        final features = await settled(container(role: role));
        check(because: role, features.adminPanel).equals(offered);
      }
    });
  });
}
