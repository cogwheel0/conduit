import 'package:cached_network_image_ce/cached_network_image.dart';
import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/enhanced_image_attachment.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/raster_media_policy.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A 1x1 transparent PNG.
const _pixel =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAA'
    'C0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

void main() {
  Future<void> pump(
    WidgetTester tester, {
    String? label,
    Locale locale = const Locale('en'),
    String attachmentId = _pixel,
    ApiService? api,
    bool loads = true,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(api)],
        child: MaterialApp(
          locale: locale,
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: EnhancedImageAttachment(
                attachmentId: attachmentId,
                isMarkdownFormat: true,
                disableAnimation: true,
                semanticLabel: label,
              ),
            ),
          ),
        ),
      ),
    );
    if (loads) await tester.pump();
  }

  testWidgets('a markdown image\'s description reaches screen readers', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pump(tester, label: 'A red apple');

    expect(find.bySemanticsLabel('A red apple'), findsOneWidget);
    semantics.dispose();
  });

  // What stands under a picture would move as it is loaded, or can't be.
  testWidgets('a markdown image takes the same room while it loads, shown, and '
      'where it can\'t be shown', (tester) async {
    double room() =>
        tester.getSize(find.byType(EnhancedImageAttachment)).height;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await pump(tester, loads: false);
    expect(find.byKey(const ValueKey('loading')), findsOneWidget);
    final loading = room();

    await tester.runAsync(() => pumpEventQueue());
    await tester.pump();
    expect(find.byKey(const ValueKey('loading')), findsNothing);
    expect(find.byKey(const ValueKey('error')), findsNothing);
    check(room()).equals(loading);

    await tester.pumpWidget(const SizedBox.shrink());
    await pump(tester, attachmentId: 'data:image/png;base64,!!!');
    await tester.runAsync(() => pumpEventQueue());
    await tester.pump();
    expect(find.byKey(const ValueKey('error')), findsOneWidget);
    check(room()).equals(loading);
  });

  testWidgets('a markdown image without one is called an image, in the '
      'user\'s language', (tester) async {
    final semantics = tester.ensureSemantics();
    await pump(tester, label: '  ', locale: const Locale('de'));

    final german = await AppLocalizations.delegate.load(const Locale('de'));
    check(german.imageFileType).not((it) => it.equals('Image'));
    expect(find.bySemanticsLabel(german.imageFileType), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a picture the server gives by its path loads from under the '
      'path the server is served under', (tester) async {
    final workerManager = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workerManager.dispose);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'https://example.test/webui',
      ),
      workerManager: workerManager,
    );
    addTearDown(api.dispose);
    await pump(tester, attachmentId: '/api/v1/files/f1/content', api: api);
    await tester.pump();

    final image = tester.widget<Image>(find.byType(Image)).image;
    final picture = (image as RasterCoverResizeImage).imageProvider;
    check((picture as CachedNetworkImageProvider).url)
        .equals('https://example.test/webui/api/v1/files/f1/content');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
