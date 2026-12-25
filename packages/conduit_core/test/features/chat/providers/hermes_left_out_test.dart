import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _hermes = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  apiKey: 'key',
  sessionKey: 'memory',
);

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => _hermes;

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Selected extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

/// A Hermes API server that keeps no chain of answers: each turn carries the
/// chat's history.
final class _Api extends HermesApiService {
  _Api() : super(config: _hermes, dio: Dio());

  List<Map<String, dynamic>>? history;

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    history = conversationHistory;
    return HermesResponseStream(
      events: Stream<HermesRunEvent>.fromIterable(const [
        HermesTokenDelta('A bird.'),
        HermesRunDone(),
      ]),
      sessionId: 'session-1',
    );
  }

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session-1';

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    history = conversationHistory;
    return 'run-1';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) =>
      Stream.fromIterable(const [HermesTokenDelta('A bird.'), HermesRunDone()]);
}

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
  });
  tearDown(PreferencesStore.debugReset);

  Future<(_Api, ProviderContainer)> open() async {
    final service = _Api();
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_Config.new),
        hermesApiServiceProvider.overrideWithValue(service),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(inputImages: true),
        ),
        selectedModelProvider.overrideWith(_Selected.new),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesConfigProvider);
    await container.read(hermesCapabilitiesProvider.future);
    return (service, container);
  }

  Iterable<String?> leftOutAt(ChatMessage answer) => [
    for (final status in answer.statusHistory)
      if (status.action == kAttachmentsLeftOutAction) status.description,
  ];

  // Such a turn has no way to carry a picture.
  test('a picture another model was shown is missing from a turn of words '
      'alone, and told', () async {
    final (service, container) = await open();
    await durableSend(container, 'Hello', null);
    final messages = container.read(chatMessagesProvider.notifier);
    messages.setMessages([
      ...container.read(chatMessagesProvider),
      ChatMessage(
        id: 'shown',
        role: 'user',
        content: 'Which flag?',
        timestamp: DateTime.utc(2026),
        files: const [
          {'type': 'image', 'url': 'flag', 'name': 'flag.png'},
        ],
      ),
      ChatMessage(
        id: 'seen',
        role: 'assistant',
        content: 'A pennant.',
        timestamp: DateTime.utc(2026),
      ),
    ]);
    await durableSend(container, 'Its colours?', null);
    check(leftOutAt(container.read(chatMessagesProvider).last))
        .deepEquals([CoreStrings.of('en').attachmentLeftOut('flag.png')]);
    check(service.history!.map((message) => message['content']))
        .contains('Which flag?\n\n$kDirectOmittedAttachmentsReplayText');
  });

  test('a picture the history a turn carries has no room for is told to Hermes '
      'and, once, at the answer', () async {
    final (service, container) = await open();

    /// The statuses of the answer to [text], sent with the picture [name].
    Future<List<String?>> ask(String text, [String? name]) async {
      final image = name == null
          ? null
          : 'data:image/png;base64,${base64Encode(utf8.encode(name))}';
      await durableSend(
        container,
        text,
        [?image],
        attachmentStates: [
          if (image != null)
            FileUploadState(
              file: File('/synthetic/tray/$name'),
              fileName: name!,
              fileSize: 3,
              progress: 1,
              status: FileUploadStatus.completed,
              fileId: image,
              isImage: true,
              base64DataUrl: image,
            ),
        ],
      );
      final answer = container.read(chatMessagesProvider).last;
      check(answer.content).equals('A bird.');
      return [...leftOutAt(answer)];
    }

    for (var i = 0; i <= kHermesMaxReplayImages; i++) {
      check(await ask('Bird $i?', 'bird-$i.png')).isEmpty();
    }
    final words = CoreStrings.of('en').attachmentLeftOut('bird-0.png');
    check(await ask('Which is tallest?')).deepEquals([words]);
    check(service.history!.first['content'])
        .equals('Bird 0?\n\n$kDirectOmittedAttachmentsReplayText');
    check(jsonEncode(service.history!.skip(1).toList()))
        .not((it) => it.contains('left out of this request'));

    check(await ask('And smallest?')).isEmpty();
    check(service.history!.first['content'])
        .isA<String>()
        .contains(kDirectOmittedAttachmentsReplayText);

    // Asked again, the answer is the first without it once more.
    final messages = container.read(chatMessagesProvider.notifier);
    messages.setMessages(container.read(chatMessagesProvider).sublist(0, 12));
    await regenerateMessage(container, 'Which is tallest?', null);
    check(
      container
          .read(chatMessagesProvider)
          .last
          .statusHistory
          .map((status) => status.description),
    ).deepEquals([words]);
  });
}
