import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/pages/hermes_job_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_page_ids.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

import '../push/push_test_support.dart';

final _l10n = lookupAppLocalizations(const Locale('en'));

const _channel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
  NativeSheetHostApi.pigeonChannelCodec,
);

final class _Gateway extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.test',
    apiKey: 'synthetic-key',
  );
}

final class _Jobs extends HermesJobsController {
  @override
  Future<List<HermesJob>> build() async => [
    HermesJob.fromJson(const {
      'id': 'job-1',
      'name': 'Morning digest',
      'prompt': 'Summarize the overnight notes',
      'schedule': '0 7 * * *',
    })!,
  ];
}

/// The native sheet: it takes a page it was handed, and with it the pages that one
/// leads to. A row of a page it was never handed leads nowhere.
final class _Sheet {
  final pages = <String>{};

  Future<Object?> take(Object? message) async {
    final patch =
        (message! as List<Object?>).single!
            as PlatformNativeSheetApplyDetailPatchRequest;
    final known = pages.contains(patch.detailId);
    if (known) pages.addAll([...?patch.detailSheets].map((page) => page.id));
    return <Object?>[known];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeDateFormatting);

  final bridge = NativeSheetBridge.instance;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    bridge
      ..debugIsIOSOverride = null
      ..debugSettingsSheetOpen = false;
    messenger.setMockDecodedMessageHandler<Object?>(_channel, null);
  });

  test("the sheet is handed the pages that the app's own Settings drew before "
      'it', () async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesConfigProvider.overrideWith(_Gateway.new),
        hermesJobsProvider.overrideWith(_Jobs.new),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(),
        ),
        hermesApiServiceProvider.overrideWithValue(null),
        hermesActiveConnectionIdProvider.overrideWithValue('home'),
        hermesJobDeliveryOptionsProvider.overrideWith((ref) async => null),
        hermesJobRunsProvider.overrideWith((ref, id) async => const []),
        appSettingsProvider.overrideWith(
          () => FixedSettings(const AppSettings()),
        ),
        pushStateIfUsedProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final jobs = container
        .read(settingsPageModulesProvider)
        .whereType<HermesJobSettingsPages>()
        .single;
    final editors = [hermesJobEditorPageId(null), hermesJobPageId('job-1')];

    // From the Hermes tab, in the app's own page.
    container.read(settingsPagesProvider.notifier).register([
      buildNativeLoadingDetail(l10n: _l10n, id: hermesJobsPageId, title: ''),
    ]);
    await jobs.hydrate(hermesJobsPageId, _l10n);
    jobs.pageLeft(hermesJobsPageId);
    check(editors.every(container.read(settingsPagesProvider).contains))
        .isTrue();

    // Then from Settings, each time it is opened.
    for (var visit = 0; visit < 2; visit++) {
      final sheet = _Sheet()..pages.add(hermesJobsPageId);
      messenger.setMockDecodedMessageHandler<Object?>(_channel, sheet.take);
      bridge
        ..debugIsIOSOverride = true
        ..debugSettingsSheetOpen = true;
      await jobs.hydrate(hermesJobsPageId, _l10n);
      check(editors.where((id) => !sheet.pages.contains(id))).isEmpty();
      jobs.pageLeft(hermesJobsPageId);
      bridge.debugSettingsSheetOpen = false;
    }
    jobs.settingsClosed();
  });

  test(
    'a known page goes to the sheet with a page that leads to it, once',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      NativeSheetDetailConfig page(String id, [String title = 'Before']) =>
          NativeSheetDetailConfig(id: id, title: title);
      container.read(settingsPagesProvider.notifier).register([
        for (final id in ['row', 'menu', 'plus', 'given', 'elsewhere'])
          page(id),
      ]);
      final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];
      var takes = false;
      messenger.setMockDecodedMessageHandler<Object?>(_channel, (
        message,
      ) async {
        patches.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetApplyDetailPatchRequest,
        );
        return <Object?>[takes];
      });
      Future<List<String>> handed() async {
        await container
            .read(settingsSurfaceProvider)
            .applyDetail(
              NativeSheetDetailConfig(
                id: 'list',
                title: 'List',
                trailingActionDetailId: 'plus',
                items: [
                  NativeSheetItemConfig(
                    id: 'row',
                    title: 'Row',
                    rowActions: [
                      NativeSheetRowAction(
                        id: 'edit',
                        label: 'Edit',
                        detailId: 'menu',
                      ),
                    ],
                  ),
                  NativeSheetItemConfig(id: 'given', title: 'Given'),
                ],
              ),
              detailSheets: [page('given', 'Now')],
            );
        return [
          for (final page in [...?patches.last.detailSheets])
            '${page.id} ${page.title}',
        ];
      }

      bridge.debugIsIOSOverride = true;
      check(await handed()).deepEquals(['given Now']);

      bridge.debugSettingsSheetOpen = true;
      final all = ['given Now', 'row Before', 'menu Before', 'plus Before'];
      check(await handed()).deepEquals(all);
      // The sheet was not showing that page, and took none of them.
      takes = true;
      check(await handed()).deepEquals(all);
      check(await handed()).deepEquals(['given Now']);
    },
  );

  test('over the sheet, too, nothing is said that is no longer meant', () async {
    const alerts = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentAlert',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final said = <String>[];
    messenger.setMockDecodedMessageHandler<Object?>(alerts, (message) async {
      final request = (message! as List<Object?>).single!;
      said.add((request as PlatformNativeSheetAlertRequest).title);
      return <Object?>['ok'];
    });
    addTearDown(
      () => messenger.setMockDecodedMessageHandler<Object?>(alerts, null),
    );
    bridge
      ..debugIsIOSOverride = true
      ..debugSettingsSheetOpen = true;
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final surface = container.read(settingsSurfaceProvider);
    await surface.say(_l10n, 'Not meant', whileMeant: () => false);
    await surface.say(_l10n, 'Meant', whileMeant: () => true);
    check(said).deepEquals(['Meant']);
  });
}
