import 'dart:async';

import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/chat/widgets/server_file_picker_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/modal_safe_area.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('loads the first page once on first build', (
    WidgetTester tester,
  ) async {
    final api = _FakeServerFilePickerApiService(
      pageResponses: {
        1: (items: [_fileInfo('server-file-1')], total: 1, isPaginated: true),
      },
    );

    await tester.pumpWidget(_buildHarness(api));
    await tester.pumpAndSettle();

    expect(api.requestedPages, [1]);
    expect(find.text('server-file-1.txt'), findsOneWidget);
  });

  for (final size in const [Size(402, 874), Size(667, 375)]) {
    testWidgets('at a large text size a file is reached in ${size.width} x '
        '${size.height}, also with the sheet at its lowest', (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = size;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 3.1;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final api = _FakeServerFilePickerApiService(
        pageResponses: {
          1: (
            items: [for (var i = 0; i < 12; i++) _fileInfo('server-file-$i')],
            total: 12,
            isPaginated: true,
          ),
        },
      );
      await tester.pumpWidget(_buildHarness(api));
      await tester.pumpAndSettle();
      final sheet = find.byType(ModalSheetSafeArea);
      final open = tester.getSize(sheet).height;
      final top = tester.getRect(sheet).topCenter + const Offset(0, 8);
      await tester.dragFrom(top, const Offset(0, 400));
      await tester.pumpAndSettle();
      if (size.height < size.width) {
        expect(tester.getSize(sheet).height, lessThan(open));
      }
      expect(tester.takeException(), isNull);
      final last = find.text('server-file-11.txt').hitTestable();
      for (var i = 0; i < 40 && last.evaluate().isEmpty; i++) {
        await tester.dragFrom(
          tester.getRect(sheet).bottomCenter - const Offset(0, 20),
          const Offset(0, -120),
        );
        await tester.pumpAndSettle();
      }
      expect(last, findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (away, words) in [
    (false, 'No items to display'),
    (true, 'Failed to load files'),
  ]) {
    for (final covered in [false, true]) {
      testWidgets(
        'on the iPhone, ${away ? 'files that cannot be read' : 'no files'} '
        'are told ${covered ? 'where the sheet is not seen' : 'by the sheet'}',
        (tester) async {
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          final said = <String>[];
          try {
            await tester.pumpWidget(
              _buildHarness(
                _FakeServerFilePickerApiService(
                  pageResponses: {1: (items: [], total: 0, isPaginated: true)},
                )..away = away,
                home: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showServerFilePicker(
                      context,
                      onSelected: (_) {},
                      sayInstead: (message) {
                        if (covered) said.add(message);
                        return covered;
                      },
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            );
            await tester.tap(find.text('open'));
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(seconds: 1));

            expect(said, covered ? [words] : isEmpty);
            expect(find.text(words), covered ? findsNothing : findsOneWidget);
            expect(
              find.byType(ServerFilePickerSheet),
              covered ? findsNothing : findsOneWidget,
            );
          } finally {
            debugDefaultTargetPlatformOverride = null;
          }
          await tester.pumpWidget(const SizedBox());
        },
      );
    }
  }

  testWidgets('on the iPhone, a file picked in its own list is handed over', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentOptionsSelector',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final list =
          (message! as List<Object?>).single!
              as PlatformNativeSheetOptionsSelectorRequest;
      return <Object?>[list.options.last.id];
    });
    final picked = <String>[];
    try {
      await tester.pumpWidget(
        _buildHarness(
          _FakeServerFilePickerApiService(
            pageResponses: {
              1: (
                items: [_fileInfo('kiln'), _fileInfo('glaze')],
                total: 2,
                isPaginated: true,
              ),
            },
          ),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showServerFilePicker(
                context,
                onSelected: (file) => picked.add(file.id),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(picked, ['glaze']);
      expect(find.byType(ServerFilePickerSheet), findsNothing);
    } finally {
      messenger.setMockDecodedMessageHandler<Object?>(channel, null);
      NativeSheetBridge.instance.debugIsIOSOverride = null;
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('search refresh waits for the refreshed query to resolve', (
    WidgetTester tester,
  ) async {
    final refreshCompleter = Completer<List<FileInfo>>();
    final api = _FakeServerFilePickerApiService(
      pageResponses: {
        1: (items: [_fileInfo('server-file-1')], total: 1, isPaginated: true),
      },
      searchResponses: [
        Future<List<FileInfo>>.value([_fileInfo('search-initial')]),
        refreshCompleter.future,
      ],
    );

    await tester.pumpWidget(_buildHarness(api));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'search');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(find.text('search-initial.txt'), findsOneWidget);
    expect(api.searchQueries, ['search']);

    final refreshIndicator = tester.widget<RefreshIndicator>(
      find.byType(RefreshIndicator),
    );

    var refreshCompleted = false;
    final refreshFuture = refreshIndicator.onRefresh().then((_) {
      refreshCompleted = true;
    });

    await tester.pump();

    expect(api.searchQueries, ['search', 'search']);
    expect(refreshCompleted, isFalse);

    refreshCompleter.complete([_fileInfo('search-refreshed')]);
    await refreshFuture;
    await tester.pumpAndSettle();

    expect(refreshCompleted, isTrue);
    expect(find.text('search-refreshed.txt'), findsOneWidget);
  });

  for (final query in ['', 'glaze']) {
    final what = query.isEmpty ? 'the list' : 'a search';
    // Every answer takes a second, as a server's does.
    Future<_FakeServerFilePickerApiService> open(WidgetTester tester) async {
      final api = _FakeServerFilePickerApiService(
        pageResponses: {
          1: (items: [_fileInfo('kiln')], total: 1, isPaginated: true),
        },
        takes: const Duration(seconds: 1),
        found: [_fileInfo('kiln')],
      )..away = query.isEmpty;
      await tester.pumpWidget(_buildHarness(api));
      if (query.isNotEmpty) {
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        api.away = true;
        await tester.enterText(find.byType(TextField), query);
        await tester.pump(const Duration(milliseconds: 300));
      }
      return api;
    }

    final words = find.text('Failed to load files');
    final spinner = find.byType(AdaptiveProgressIndicator);

    testWidgets('$what that fails says so and stays so while it is tried '
        'again, until it is there', (tester) async {
      final api = await open(tester);
      expect((spinner.evaluate().length, words.evaluate().length), (1, 0));
      await tester.pump(const Duration(seconds: 1));
      final asked = api.asked;
      for (var frame = 0; frame < 100; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(words, findsOneWidget, reason: 'after $frame frames');
        expect(spinner, findsNothing, reason: 'after $frame frames');
      }
      expect(api.asked, greaterThan(asked + 2));

      api.away = false;
      await tester.pump(const Duration(seconds: 8));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('kiln.txt'), findsOneWidget);
      expect(words, findsNothing);
    });

    testWidgets('Retry on $what spins until it is answered', (tester) async {
      final api = await open(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 50));
      for (final away in [true, false]) {
        api.away = away;
        final asked = api.asked;
        await tester.tap(find.text('Retry'));
        await tester.pump();
        expect(api.asked, asked + 1);
        expect((spinner.evaluate().length, words.evaluate().length), (1, 0));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(spinner, findsNothing);
        expect(words, away ? findsOneWidget : findsNothing);
      }
      expect(find.text('kiln.txt'), findsOneWidget);
      // No try is left behind.
      await tester.pump(const Duration(minutes: 2));
    });
  }
}

Widget _buildHarness(ApiService api, {Widget? home}) {
  return ProviderScope(
    overrides: [
      isAuthenticatedProvider2.overrideWithValue(true),
      apiServiceProvider.overrideWithValue(api),
    ],
    child: MaterialApp(
      theme: AppTheme.light(TweakcnThemes.t3Chat),
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: home ?? ServerFilePickerSheet(onSelected: (_) {})),
    ),
  );
}

class _FakeServerFilePickerApiService extends ApiService {
  _FakeServerFilePickerApiService({
    this.pageResponses = const {},
    this.searchResponses = const [],
    this.takes = Duration.zero,
    this.found = const [],
  }) : super(
         serverConfig: const ServerConfig(
           id: 'test',
           name: 'Test',
           url: 'https://example.com',
         ),
         workerManager: WorkerManager(),
       );

  final Map<int, ({List<FileInfo> items, int? total, bool isPaginated})>
  pageResponses;
  final List<Future<List<FileInfo>>> searchResponses;
  final Duration takes;
  final List<FileInfo> found;
  bool away = false;
  int get asked => requestedPages.length + searchQueries.length;
  final List<int> requestedPages = <int>[];

  Future<void> _answered() async {
    if (takes > Duration.zero) await Future<void>.delayed(takes);
    if (away) throw Exception('Service Unavailable');
  }

  final List<String> searchQueries = <String>[];

  @override
  Future<({List<FileInfo> items, int? total, bool isPaginated})>
  getUserFilesPage({int page = 1}) async {
    requestedPages.add(page);
    await _answered();
    return pageResponses[page] ??
        (items: const <FileInfo>[], total: null, isPaginated: true);
  }

  @override
  Future<List<FileInfo>> searchFiles({
    String? query,
    String? contentType,
    int? limit,
    int? offset,
  }) async {
    final trimmedQuery = query?.trim() ?? '';
    searchQueries.add(trimmedQuery);
    final index = searchQueries.length - 1;
    await _answered();
    if (index < searchResponses.length) {
      return searchResponses[index];
    }
    return found;
  }
}

FileInfo _fileInfo(String id) {
  return FileInfo(
    id: id,
    filename: '$id.txt',
    originalFilename: '$id.txt',
    size: 128,
    mimeType: 'text/plain',
    createdAt: DateTime.utc(2026, 1, 1),
    updatedAt: DateTime.utc(2026, 1, 2),
  );
}
