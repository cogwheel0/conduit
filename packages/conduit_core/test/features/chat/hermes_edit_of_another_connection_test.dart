/// An edit in a chat of one Hermes connection while another is in use, and the app
/// ends before that Hermes answered: where its words are after the next start.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart'
    show messageModelNameFallback;
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_connection_switch_prompt.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopHttpException;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/features/push/services/push_backend_factory.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _harbour = HermesConnectionProfile(
  id: 'harbour',
  name: 'Harbour',
  baseUrl: 'https://harbour.example',
  documentTrustPrincipalId: 'harbour-principal',
);

/// The chat's own.
const _orchard = HermesConnectionProfile(
  id: 'orchard',
  name: 'Orchard',
  baseUrl: 'https://orchard.example',
  documentTrustPrincipalId: 'orchard-principal',
);

final class _Connections extends HermesConfigController {
  _Connections(this.first);

  final HermesConnectionProfile first;

  HermesConfig _on(HermesConnectionProfile profile) => HermesConfig(
    enabled: true,
    baseUrl: profile.baseUrl,
    apiKey: 'key',
    connectionId: profile.id,
    name: profile.name,
  );

  HermesConnectionProfile get _inUse =>
      connections.firstWhere((profile) => profile.id == state.connectionId);

  @override
  HermesConfig build() => _on(first);

  @override
  String documentTrustPrincipalId() => _inUse.documentTrustPrincipalId;

  @override
  List<HermesConnectionProfile> get connections => const [_harbour, _orchard];

  @override
  Future<void> setActiveConnection(
    String connectionId, {
    bool Function()? wanted,
  }) async => state = _on(
    connections.firstWhere((profile) => profile.id == connectionId),
  );
}

/// Takes a message, and never answers.
final class _Gateway extends HermesApiService
    implements HermesSessionHistoryService {
  _Gateway(HermesConnectionProfile profile)
    : super(
        config: HermesConfig(
          enabled: true,
          baseUrl: profile.baseUrl,
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  final sessions = <String, List<Map<String, dynamic>>>{};
  final asked = Completer<void>();
  bool away = false;
  late void Function() arrives;
  var _rows = 10;

  void put(String session, String role, String content) =>
      sessions[session]!.add({
        'id': ++_rows,
        'role': role,
        'content': content,
      });

  @override
  Future<bool> takesSessionHistory() async => true;

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    List<Map<String, String>> history = const [],
  }) async {
    sessions['fresh'] = [];
    for (final message in history) {
      put('fresh', message['role']!, message['content']!);
    }
    return 'fresh';
  }

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => away
      ? throw const HermesDesktopHttpException(502)
      : [...?sessions[id]];

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    arrives = () {
      sessions[sessionId]!.removeWhere(
        (row) =>
            truncateBeforeRowId != null &&
            row['id'] as int >= truncateBeforeRowId,
      );
      put(sessionId!, 'user', (input as HermesTextChatInput).text);
    };
    asked.complete();
    return Completer<HermesResponseStream>().future;
  }

  @override
  void close() {}
}

/// Opens the gateway of a connection that is not in use.
final class _Clients implements PushBackendFactory {
  _Clients(this.gateways);

  final Map<String, _Gateway> gateways;

  @override
  Future<HermesBackendService> openHermesService(String connectionId) async =>
      gateways[connectionId]!;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _HermesModel extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

/// The agent of the connection in use at the start. Read again after a switch,
/// the list takes its time.
final class _SlowModels extends Models {
  static var _reads = 0;

  @override
  Future<List<Model>> build() {
    final name = ref.watch(hermesConfigProvider.select((c) => c.name));
    return _reads++ == 0
        ? Future.value([hermesSyntheticModel(name: name)])
        : Completer<List<Model>>().future;
  }
}

ChatMessage _message(String id, String role, String content) => ChatMessage(
  id: id,
  role: role,
  content: content,
  timestamp: DateTime.utc(2026, 7, 14),
  metadata: const {'transport': kHermesTransport},
);

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  late AppDatabase onDevice;
  late Map<String, _Gateway> gateways;
  late ProviderContainer app;

  void start(
    HermesConnectionProfile inUse, {
    bool switches = false,
    bool lists = false,
  }) {
    app = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWithBuild(
          (_, _) => OpenWebUiDatabaseAccessPhase.open,
        ),
        appDatabaseProvider.overrideWithValue(null),
        directLocalDatabaseProvider.overrideWithValue(onDevice),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        hermesConfigProvider.overrideWith(() => _Connections(inUse)),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(hermesConfigProvider).connectionId,
        ),
        hermesConnectionsProvider.overrideWithValue(const [_harbour, _orchard]),
        hermesApiServiceProvider.overrideWith(
          (ref) => gateways[ref.watch(hermesConfigProvider).connectionId],
        ),
        pushBackendFactoryProvider.overrideWithValue(_Clients(gateways)),
        if (lists)
          modelsProvider.overrideWith(_SlowModels.new)
        else
          selectedModelProvider.overrideWith(_HermesModel.new),
        hermesConnectionSwitchPromptProvider.overrideWithValue((
          name, {
          required removed,
          required withoutHistory,
          required chatId,
        }) async => switches),
      ],
    )..listen(chatMessagesProvider, (_, _) {});
  }

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    onDevice = AppDatabase(NativeDatabase.memory());
    gateways = {
      for (final profile in const [_harbour, _orchard])
        profile.id: _Gateway(profile),
    };
    gateways['orchard']!
      ..sessions['tides'] = []
      ..put('tides', 'user', 'When is low tide?')
      ..put('tides', 'assistant', 'At six.')
      ..put('tides', 'user', 'And high tide?')
      ..put('tides', 'assistant', 'At twelve.');
  });
  tearDown(() async {
    app.dispose();
    await onDevice.close();
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  final identity = HermesConfigController.connectionIdentityFor(_orchard)!;

  /// The Orchard session's chat, saved with [model] once it was answered here.
  void openTides({String? model}) {
    final messages = [
      _message('low', 'user', 'When is low tide?'),
      _message('low-told', 'assistant', 'At six.'),
      _message('high', 'user', 'And high tide?'),
      _message('high-told', 'assistant', 'At twelve.'),
    ];
    app
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_tides',
              title: 'Tides',
              createdAt: DateTime.utc(2026, 7, 14),
              updatedAt: DateTime.utc(2026, 7, 14),
              model: model,
              messages: messages,
              metadata: {
                'hermesSessionId': 'tides',
                kHermesConnectionIdentityMetadataKey: identity,
              },
            ),
          ),
        );
    app.read(chatMessagesProvider.notifier).setMessages(messages);
  }

  test('an answer after a switch is named after the connection it was '
      'switched to', () async {
    _SlowModels._reads = 0;
    start(_harbour, switches: true, lists: true);
    final listed = (await app.read(modelsProvider.future)).single;
    check(listed.name).equals('Harbour');
    app.read(selectedModelProvider.notifier).show(listed);
    openTides(model: listed.id);
    await Future.any([
      sendMessageWithContainer(app, 'And on Sunday?', null),
      gateways['orchard']!.asked.future,
    ]);
    check(app.read(hermesActiveConnectionIdProvider)).equals('orchard');
    final answer = app.read(chatMessagesProvider).last;
    check(answer.role).equals('assistant');
    check(answer.id).not((it) => it.equals('high-told'));
    check(messageModelNameFallback(answer)).equals('Orchard');
    check(app.read(selectedModelProvider)?.name).equals('Orchard');
  });

  for (final (switches, arrives, away, name) in [
    (false, false, false, 'not taken there, is in its chat\'s draft'),
    (false, true, false, 'taken there, is no draft'),
    (false, true, true, 'waits while that connection cannot be asked'),
    (true, false, false, 'not taken after the switch, is in its chat\'s draft'),
    (true, true, false, 'taken after the switch, is no draft'),
  ]) {
    test('an edit that ${switches ? 'switches to the chat\'s connection' : 'goes '
                  'on where the app is'}, $name', () async {
      start(_harbour, switches: switches);
      openTides();
      final box = app.read(composerDraftContextProvider).store!;
      resendEditedUserMessage(
        app,
        messageId: 'high',
        newText: 'When is low tide?',
      ).ignore();
      final gateway = gateways[switches ? 'orchard' : 'harbour']!;
      await gateway.asked.future;
      await box.flush();
      if (arrives) gateway.arrives();
      gateways['harbour']!.away = away;

      app.dispose();
      start(_orchard);
      await settleHermesEdits(app, gateways['orchard']!, identity, 'tides');
      final store = ComposerDraftStore(onDevice);
      final scope = 'hermes:${HermesConnectionStore.draftOwner(_orchard)}';
      final draft = await store.read(scope, 'local:hermes_tides');
      arrives
          ? check(draft).isNull()
          : check(draft).isNotNull().contains('When is low tide?');
      check(
        await store.hasUnsettledEdits(scope, 'local:hermes_tides'),
      ).equals(away);
    });
  }
}
