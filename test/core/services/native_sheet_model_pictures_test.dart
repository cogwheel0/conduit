import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_hydration_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Answers every picture with the same bytes, and counts the requests.
class _Pictures implements HttpClientAdapter {
  int requests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    return ResponseBody.fromBytes(
      [1, 2, 3],
      200,
      headers: {
        Headers.contentTypeHeader: ['image/png'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  testWidgets('a model list opened again has the pictures it fetched before, '
      'and is not told of them once more', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    BasicMessageChannel<Object?> channel(String name) => BasicMessageChannel(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.$name',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final present = channel('presentModelSelector');
    final update = channel('updateModelSelectorModels');
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    addTearDown(() {
      messenger
        ..setMockDecodedMessageHandler<Object?>(present, null)
        ..setMockDecodedMessageHandler<Object?>(update, null);
      NativeSheetBridge.instance.debugIsIOSOverride = null;
    });

    // iOS cannot fetch from a server whose certificate it is told to accept:
    // the app does, and hands the pictures over.
    final pictures = _Pictures();
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'home',
        name: 'Home',
        url: 'https://home.example.test',
        allowSelfSignedCertificates: true,
      ),
      workerManager: WorkerManager(),
    );
    api.dio
      ..httpClientAdapter = pictures
      ..interceptors.clear();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        authTokenProvider3.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    late BuildContext context;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (value) {
              context = value;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    late Completer<Object?> closing;
    final opened = <PlatformNativeSheetModelSelectorRequest>[];
    final told = <PlatformNativeSheetModelOption>[];
    late Completer<void> toldAll;
    messenger
      ..setMockDecodedMessageHandler<Object?>(present, (message) {
        opened.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetModelSelectorRequest,
        );
        return closing.future;
      })
      ..setMockDecodedMessageHandler<Object?>(update, (message) async {
        told.addAll(((message! as List<Object?>)[1]! as List<Object?>).cast());
        if (told.length == 2) toldAll.complete();
        return <Object?>[null];
      });

    /// Opens the list, and closes it once it was told of both pictures, or
    /// has nothing to wait for.
    Future<List<Uint8List?>> open({required bool waits}) async {
      told.clear();
      await tester.runAsync(() async {
        // Made here: one of the test's own zone would not be answered.
        closing = Completer<Object?>();
        toldAll = Completer<void>();
        final closed = container
            .read(nativeSheetHydrationServiceProvider)
            .presentModelSelector(
              context,
              title: 'Models',
              models: const [
                Model(id: 'kite', name: 'Kite', metadata: {'info': {}}),
                Model(id: 'gull', name: 'Gull', metadata: {'info': {}}),
              ],
            );
        await (waits ? toldAll.future : pumpEventQueue());
        closing.complete(<Object?>[null]);
        await closed;
      });
      return [for (final model in opened.last.models) model.avatarBytes];
    }

    check(await open(waits: true)).deepEquals([null, null]);
    check(pictures.requests).equals(2);

    check(await open(waits: false))
        .every((bytes) => bytes.isNotNull().isNotEmpty());
    check(told).isEmpty();
    check(pictures.requests).equals(2);
  });
}
