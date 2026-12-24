import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/features/chat/widgets/enhanced_attachment.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');

/// Answers for the files in [contents], as `getFileContent` gives them, and
/// knows nothing more of any.
class _Api extends ApiService {
  _Api(this.contents)
    : super(
        serverConfig: const ServerConfig(
          id: 'account',
          name: 'files',
          url: 'https://owui.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final Map<String, FutureOr<String> Function()> contents;

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => throw StateError('no record');

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => await contents[fileId]!();
}

void main() {
  late Directory temp;
  late Map<String, List<int>> shared;
  late Completer<void> sharing;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('shared-attachment-test');
    shared = {};
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathChannel, (_) async => temp.path);
    messenger.setMockMethodCallHandler(_shareChannel, (call) async {
      for (final path in (call.arguments as Map)['paths'] as List) {
        shared['$path'.split('/').last] = File('$path').readAsBytesSync();
      }
      sharing.complete();
      return 'shared';
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathChannel, null);
    messenger.setMockMethodCallHandler(_shareChannel, null);
    temp.deleteSync(recursive: true);
  });

  Future<void> show(
    WidgetTester tester,
    ApiService api,
    Map<String, dynamic> file,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(api)],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          home: Scaffold(
            body: EnhancedAttachment(
              key: ValueKey(file['url']),
              attachmentId: '${file['url']}',
              file: file,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// Taps the row and waits until its file is shared.
  Future<void> share(WidgetTester tester) => tester.runAsync(() async {
    sharing = Completer<void>();
    await tester.tap(find.byType(EnhancedAttachment));
    await sharing.future;
  });

  final small = utf8.encode('Low tide at six.');
  final large = utf8.encode('Low tide at six, high tide at noon. ' * 40);
  const picture = [137, 80, 78, 71];
  for (final (what, content, bytes) in [
    ('a small text file', base64Encode(small), small),
    ('a larger one', base64Encode(large), large),
    ('an image', 'data:image/png;base64,${base64Encode(picture)}', picture),
  ]) {
    testWidgets('$what is shared as the bytes it has', (tester) async {
      await show(tester, _Api({'file-1': () => content}), {
        'url': 'file-1',
        'name': 'tides.bin',
      });
      await share(tester);
      expect(shared, {'tides.bin': bytes});
    });
  }

  testWidgets('a file is shared by the name its row shows when that is its '
      'only one', (tester) async {
    // Its id can be longer than a file system takes a name.
    final id = 'file-' * 60;
    await show(tester, _Api({id: () => base64Encode(small)}), {
      'url': id,
      'file': {
        'meta': {'name': 'Tide tables.txt'},
      },
    });
    await share(tester);
    expect(shared.keys, ['Tide tables.txt']);
  });

  testWidgets('a file whose row is gone once it is here is not shared', (
    tester,
  ) async {
    // Made in [WidgetTester.runAsync]: the test's own zone runs none of them.
    late Completer<void> asked;
    late Completer<String> content;
    final api = _Api({
      'file-1': () {
        asked.complete();
        return content.future;
      },
      'file-2': () => base64Encode(small),
    });
    await show(tester, api, {'url': 'file-1', 'name': 'gone.txt'});
    await tester.runAsync(() async {
      sharing = Completer<void>();
      asked = Completer<void>();
      content = Completer<String>();
      await tester.tap(find.byType(EnhancedAttachment));
      await asked.future;
    });
    await show(tester, api, {'url': 'file-2', 'name': 'here.txt'});
    // What the first would still do comes before the second is shared.
    await tester.runAsync(() async {
      content.complete(base64Encode(small));
      await pumpEventQueue();
    });
    if (shared.isEmpty) await share(tester);
    expect(shared.keys, ['here.txt']);
  });
}
