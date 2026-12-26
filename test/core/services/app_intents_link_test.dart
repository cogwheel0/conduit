import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/app_intents_service.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide check;
import 'package:shared_preferences/shared_preferences.dart';

const _page = 'https://tides.example/week';
const _servers = Model(id: 'server-model', name: 'Server model');

/// Reads [_page] for whoever asks, as Open WebUI does: it doesn't look at the
/// account's right to web pages.
final class _Api extends ApiService {
  _Api(this.words)
    : super(
        serverConfig: const ServerConfig(
          id: 'home',
          name: 'Home',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      );

  final String words;
  final read = <String>[];

  @override
  Future<Map<String, dynamic>?> processWebpage({
    required String url,
    String? collectionName,
  }) async {
    read.add(url);
    return {
      'file': {
        'data': {'content': words},
      },
    };
  }
}

/// A link from Siri or Shortcuts.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });
  tearDown(PreferencesStore.debugReset);

  var sent = 0;
  for (final (what, words, allowed, model, read, attached) in [
    ('is attached as its page', 'High at six.', true, _servers, true, true),
    ('without words on its page goes', '', true, _servers, true, false),
    (
      'goes, unread, from an account without web pages,',
      'High at six.',
      false,
      _servers,
      false,
      false,
    ),
    (
      'goes to a model that takes no page',
      'High at six.',
      true,
      hermesSyntheticModel(name: 'Agent'),
      true,
      false,
    ),
  ]) {
    test('a link $what ${attached ? '' : 'into the message itself'}', () async {
      final api = _Api(words);
      addTearDown(api.dispose);
      final said = Completer<Map<String, dynamic>>();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          appDatabaseProvider.overrideWithValue(null),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(null),
          chatEntryReadyProvider.overrideWithValue(true),
          // Not known yet as the link comes, as in an app that just started.
          userPermissionsProvider.overrideWith((_) => said.future),
          defaultModelProvider.overrideWith((_) async => model),
          modelsProvider.overrideWith(_NoModels.new),
        ],
      );
      addTearDown(container.dispose);
      container
        ..listen(prefilledInputTextProvider, (_, _) {})
        ..listen(contextAttachmentsProvider, (_, _) {});

      final sending = container
          .read(appIntentCoordinatorProvider.notifier)
          .sendUrl('link-${sent++}', _page);
      await pumpEventQueue();
      check(api.read).isEmpty();
      said.complete({
        'chat': {'web_upload': allowed},
      });

      check((await sending).success).isTrue();
      check(api.read).deepEquals([if (read) _page]);
      check(container.read(contextAttachmentsProvider).map((page) => page.url))
          .deepEquals([if (attached) _page]);
      check(container.read(prefilledInputTextProvider)).isNotNull()
        ..startsWith('Please summarize or analyze this page:')
        ..has((text) => text.contains(_page), 'has the link').equals(!attached);
    });
  }
}

final class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}
