import 'dart:io';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_librechat_server_pages.dart';
import 'package:conduit/features/librechat/controllers/librechat_sign_in_controller.dart';
import 'package:conduit/features/settings/pages/librechat_server_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _reef = 'http://reef.internal.lan:3080';

/// Every connection the app would open: noted, and never made.
final class _Dials extends HttpOverrides {
  final dialed = <String>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          dialed.add('${uri.host}:${uri.port}');
          throw const SocketException('Not in a test');
        };
}

/// A LibreChat server set to Always is reached over Tailscale or not at all:
/// with Tailscale off, neither the sign-in nor the check before the setting is
/// saved opens a connection.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l10n = AppLocalizationsEn();
  late _Dials dials;

  setUp(() {
    dials = _Dials();
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(),
      status: const TailscaleStatus(),
    );
    addTearDown(TailscaleRouter.instance.reset);
  });

  Future<void> onTheNetwork(Future<void> Function() work) =>
      HttpOverrides.runWithHttpOverrides(
        work,
        TailscaleHttpOverrides(previous: dials),
      );

  for (final (routing, issue, dialed) in [
    (
      ServerTailscaleRouting.always,
      LibreChatSignInIssue.tailscaleAlwaysNotConnected,
      isEmpty,
    ),
    (
      ServerTailscaleRouting.never,
      LibreChatSignInIssue.unreachable,
      isNotEmpty,
    ),
  ]) {
    test('a sign-in with ${routing.name} picked', () async {
      final controller = LibreChatSignInController(
        saveSignedIn: ({required server, required session, routing, info}) async =>
            fail('nothing to save'),
      )..chooseRouting(routing);
      addTearDown(controller.dispose);

      await onTheNetwork(() => controller.startAt(_reef));

      expect(controller.issue, issue);
      expect(dials.dialed, dialed);
    });
  }

  for (final (routing, notice, dialed) in [
    (
      ServerTailscaleRouting.always,
      l10n.tailscaleAlwaysNotSavedNotConnected,
      isEmpty,
    ),
    (
      ServerTailscaleRouting.never,
      l10n.libreChatRoutingNotSavedUnreachable,
      isNotEmpty,
    ),
  ]) {
    test("the check before a server's ${routing.name} is saved", () async {
      final store = LibreChatRegistryStore(InMemorySecureKeyValueStore());
      await store.update(
        (_) => LibreChatRegistry(
          accounts: [
            LibreChatAccount(
              id: '${LibreChatAccount.idPrefix}wren',
              userId: 'wren',
              server: const LibreChatServer(baseUrl: _reef),
            ),
          ],
        ),
      );
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [libreChatRegistryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      final pageId = nativeLibreChatServerPageId(_reef);
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: pageId, title: ''),
      ]);
      final module = container
          .read(settingsPageModulesProvider)
          .whereType<LibreChatServerSettingsPages>()
          .single;

      await onTheNetwork(() async {
        await module.hydrate(pageId, l10n);
        await module.handleChange(
          libreChatServerRowId('tailscale-routing', _reef),
          routing.storageValue,
          l10n,
        );
        await module.work;
      });

      final page = container.read(settingsPagesProvider)[pageId]!;
      expect(page.sections.first.items.first.title, notice);
      final saved = await container.read(libreChatRegistryProvider.future);
      expect(
        saved.accounts.single.server.tailscaleRouting,
        ServerTailscaleRouting.auto,
      );
      expect(dials.dialed, dialed);
    });
  }
}
