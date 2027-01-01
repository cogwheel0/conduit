import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_librechat_server_pages.dart';
import 'package:conduit/features/settings/pages/librechat_server_settings_pages.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show libreChatRepliesRunProvider, stopLibreChatRunsOnProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show AuthNavigationState;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show libreChatAuthNavigationStateProvider;
import 'package:conduit_core/testing.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final AppLocalizations _l10n = AppLocalizationsEn();
const _reef = 'https://chat.example.com';
final _pageId = nativeLibreChatServerPageId(_reef);
final _routingRow = libreChatServerRowId('tailscale-routing', _reef);

/// Settings, its questions answered by [answer].
class _Surface extends SettingsSurface {
  _Surface(super.ref, this.answer);
  final String? Function(String title) answer;

  @override
  Future<String?> ask({
    required String title,
    String? message,
    required List<NativeSheetAlertAction> actions,
  }) async => answer(title);
}

/// A controller whose queue a test sets: how many changes were queued, and
/// which one is being handled.
final class _Queue extends SettingsController {
  int queued = 0;
  int? handling;

  @override
  int get controlsQueued => queued;

  @override
  int? get controlHandled => handling;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeLibreChatServer fake;
  late ProviderContainer container;
  late bool replying;
  late bool replyBeginsLate;
  late int stopped;
  late _Queue queue;
  late List<String> asked;
  String? answer;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    fake = FakeLibreChatServer();
    replying = replyBeginsLate = false;
    stopped = 0;
    queue = _Queue();
    asked = [];
    answer = null;
    final store = LibreChatRegistryStore(InMemorySecureKeyValueStore());
    await store.update(
      (_) => LibreChatRegistry(
        accounts: [
          for (final user in ['wren', 'finch'])
            LibreChatAccount.forUser(
              const LibreChatServer(baseUrl: _reef),
              LibreChatUser(id: user, name: user),
              serverTitle: 'Reef',
            ),
        ],
      ),
    );
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        libreChatRegistryStoreProvider.overrideWithValue(store),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        libreChatRepliesRunProvider.overrideWithValue((_) {
          final now = replying;
          replying = replying || replyBeginsLate;
          return now;
        }),
        stopLibreChatRunsOnProvider.overrideWithValue((_) {
          stopped++;
          replying = replyBeginsLate = false;
        }),
        settingsControllerProvider.overrideWithValue(queue),
        settingsSurfaceProvider.overrideWith(
          (ref) => _Surface(ref, (title) {
            asked.add(title);
            return answer;
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: _pageId, title: ''),
    ]);
  });

  LibreChatServerSettingsPages module() => container
      .read(settingsPageModulesProvider)
      .whereType<LibreChatServerSettingsPages>()
      .single;

  List<NativeSheetItemConfig> rows() => [
    for (final section
        in container.read(settingsPagesProvider)[_pageId]!.sections)
      ...section.items,
  ];

  NativeSheetItemConfig routing() =>
      rows().singleWhere((row) => row.id == _routingRow);

  Future<void> choose(ServerTailscaleRouting to) async {
    await module().handleChange(_routingRow, to.storageValue, _l10n);
    await module().work;
  }

  Future<List<String>> saved() async => [
    for (final account in (await container.read(
      libreChatRegistryProvider.future,
    )).accounts)
      account.server.tailscaleRouting.storageValue,
  ];

  test('the page saves a routing the server answers by, for every account '
      'on it', () async {
    await module().hydrate(_pageId, _l10n);
    expect(routing().value, 'auto');
    final release = Completer<void>();
    fake.beforeAnswer = (_) => release.future;

    await module().handleChange(_routingRow, 'never', _l10n);
    await pumpEventQueue();
    // Being checked: shown as chosen, and not to be changed again.
    expect(routing().value, 'never');
    expect(routing().disabled, isTrue);
    expect(await saved(), ['auto', 'auto']);
    release.complete();
    await module().work;

    expect(await saved(), ['never', 'never']);
    expect(routing().value, 'never');
    expect(routing().disabled, isFalse);
  });

  test('a change for the account in use never shows it signed out', () async {
    final registry = await container.read(libreChatRegistryProvider.future);
    final wren = registry.accounts.first;
    await container
        .read(libreChatRegistryStoreProvider)
        .sessionStore(wren.id)
        .write(
          LibreChatSession(
            accessToken: 'token',
            user: LibreChatUser(id: wren.userId, name: 'wren'),
          ),
        );
    await container.read(libreChatRegistryProvider.notifier).setActive(wren.id);
    await container.read(libreChatSessionProvider.future);
    final seen = <AuthNavigationState>{};
    container.listen(
      libreChatAuthNavigationStateProvider,
      (_, next) => seen.add(next),
      fireImmediately: true,
    );
    await module().hydrate(_pageId, _l10n);

    for (final to in [
      ServerTailscaleRouting.never,
      ServerTailscaleRouting.auto,
    ]) {
      await choose(to);
      await pumpEventQueue();
      expect(routing().value, to.storageValue);
    }

    expect(seen, {AuthNavigationState.authenticated});
  });

  for (final (name, failure, said) in [
    (
      'Always without Tailscale connected',
      const TailscaleRouteRefused(TailscaleRefusalReason.off, always: true),
      _l10n.tailscaleAlwaysNotSavedNotConnected,
    ),
    (
      'Always in a build without Tailscale',
      const TailscaleRouteRefused(
        TailscaleRefusalReason.notInBuild,
        always: true,
      ),
      _l10n.tailscaleAlwaysNotSavedNotInBuild,
    ),
    (
      'Always without a route',
      const TailscaleRouteRefused(TailscaleRefusalReason.noRoute, always: true),
      _l10n.tailscaleAlwaysNotSavedNoRoute,
    ),
    (
      'a device that turned this one away',
      const TailscaleRouteRefused(TailscaleRefusalReason.notAllowed),
      _l10n.tailscaleNotAllowed,
    ),
    ('no answer', StateError('away'), _l10n.libreChatRoutingNotSavedUnreachable),
  ]) {
    test('$name says why and goes back to what is saved', () async {
      await module().hydrate(_pageId, _l10n);
      fake.beforeAnswer = (_) async => throw failure;

      await choose(ServerTailscaleRouting.always);

      expect(rows().first.title, said);
      expect(routing().value, 'auto');
      expect(await saved(), ['auto', 'auto']);
    });
  }

  test('a routing chosen on an earlier visit, handled on this one, saves '
      'nothing', () async {
    await module().hydrate(_pageId, _l10n);
    // Chosen, still waiting its turn as the page is left and opened again.
    queue.queued = 1;
    module().pageLeft(_pageId);
    await module().hydrate(_pageId, _l10n);
    queue.handling = 1;
    await choose(ServerTailscaleRouting.never);
    expect(await saved(), ['auto', 'auto']);

    queue
      ..queued = 2
      ..handling = 2;
    await choose(ServerTailscaleRouting.never);
    expect(await saved(), ['never', 'never']);
  });

  test('a reply that begins as the routing is saved is asked about '
      'too', () async {
    await module().hydrate(_pageId, _l10n);
    replyBeginsLate = true;
    answer = 'change';
    await choose(ServerTailscaleRouting.never);
    expect(asked, [_l10n.accountsReplyInProgressTitle]);
    expect(stopped, 1);
    expect(await saved(), ['never', 'never']);
  });

  test('a reply being written is asked about, and a page left saves '
      'nothing', () async {
    await module().hydrate(_pageId, _l10n);
    replying = true;
    answer = 'cancel';
    await choose(ServerTailscaleRouting.never);
    expect(asked, [_l10n.accountsReplyInProgressTitle]);
    expect(stopped, 0);
    expect(await saved(), ['auto', 'auto']);

    answer = 'change';
    await choose(ServerTailscaleRouting.never);
    expect(stopped, 1);
    expect(await saved(), ['never', 'never']);

    replying = false;
    final release = Completer<void>();
    fake.beforeAnswer = (_) => release.future;
    await module().handleChange(_routingRow, 'auto', _l10n);
    module().pageLeft(_pageId);
    release.complete();
    await module().work;
    expect(await saved(), ['never', 'never']);
  });
}
