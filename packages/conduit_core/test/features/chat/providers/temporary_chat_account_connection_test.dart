/// A connection kept in an Open WebUI account, on a server before 0.13.4: the
/// server hands the request, with the whole chat, back to this device, which
/// sends it to the provider. A temporary chat asks before that, too.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _home = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://home.example.test',
);

DirectConnectionProfile _at(String id, {String? url, String? key}) =>
    DirectConnectionProfile(
      id: id,
      name: 'The $id',
      adapterKey: key ?? kOpenAiCompatibleAdapterKey,
      baseUrl: url ?? 'https://$id.example.test/v1',
    );

/// The account's server. What it is asked for a model of the account's own
/// connection it hands back to this device, unless it fails before.
final class _Server implements HttpClientAdapter {
  final asked = <Map<String, dynamic>>[];
  void Function(String messageId)? handBack;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = const <String, dynamic>{};
    var status = 200;
    switch (options.path) {
      case '/api/v1/users/user/settings':
        body = const {'ui': <String, dynamic>{}};
      case '/api/chat/completions':
        final request =
            jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>;
        asked.add(request);
        handBack?.call(request['id'] as String);
        body = const {
          'choices': [
            {
              'message': {'content': 'Low at six.'},
            },
          ],
        };
      default:
        status = 404;
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Socket extends SocketService {
  _Socket() : super(serverConfig: _home);

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => 'socket-a';

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}

final class _Accounts extends OpenWebUiDirectConnectionsController {
  _Accounts(this.all);
  final List<DirectConnectionProfile> all;

  OpenWebUiDirectConnectionsSnapshot _of(List<DirectConnectionProfile> all) =>
      OpenWebUiDirectConnectionsSnapshot(
        serverId: _home.id,
        accountId: 'heron',
        ui: const {},
        documentRevision: '$all',
        records: [
          for (final (index, profile) in all.indexed)
            OpenWebUiDirectConnectionRecord(
              index: index,
              profile: profile,
              revision: '$index',
              contentRevision: '$index',
              rawConfig: const {},
              authType: 'bearer',
              compatibility: OpenWebUiDirectConnectionCompatibility.compatible,
            ),
        ],
      );

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() async => _of(all);

  void use(List<DirectConnectionProfile> all) => state = AsyncData(_of(all));
}

final class _Here extends DirectConnectionProfilesController {
  _Here(this.all);
  final List<DirectConnectionProfile> all;

  @override
  Future<List<DirectConnectionProfile>> build() async => all;
}

final class _Models extends Models {
  _Models(this.all);
  final List<Model> all;

  @override
  Future<List<Model>> build() async => all;
}

final class _Picked extends SelectedModel {
  @override
  Model? build() => null;
}

void main() {
  const chatId = 'local:socket-a:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
  const own = Model(id: 'harbor', name: 'Harbor');
  final [reef, bay] = [_at('reef'), _at('bay')];
  final pier = _at('pier', key: kOllamaAdapterKey);
  late _Server server;
  late Map<String, Model> listed;

  Model on(DirectConnectionProfile connection) => listed[connection.id]!;

  /// A temporary chat the account's server answered in, or [pier], a connection
  /// of this device's.
  Future<ProviderContainer> opened({
    bool byPier = false,
    bool begun = true,
  }) async {
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    final models = DirectModelRegistry();
    listed = {
      for (final (index, profile) in [reef, bay].indexed)
        profile.id: models
            .replaceProfileModels(
              profile,
              [DirectRemoteModel(id: 'tides')],
              source: DirectModelSource.openWebUi,
              openWebUiUrlIndex: index,
            )
            .single,
      pier.id: models.replaceProfileModels(pier, [
        DirectRemoteModel(id: 'tides'),
      ]).single,
    };
    server = _Server();
    final api = ApiService(serverConfig: _home, workerManager: WorkerManager());
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: store),
        isAuthenticatedProvider2.overrideWithValue(true),
        activeServerProvider.overrideWith((_) async => _home),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(_Socket()),
        selectedModelProvider.overrideWith(_Picked.new),
        reviewerModeProvider.overrideWithValue(false),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        modelsProvider.overrideWith(() => _Models([own, ...listed.values])),
        openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
        openWebUiDirectConnectionsProvider.overrideWith(
          () => _Accounts([reef, bay]),
        ),
        directConnectionProfilesProvider.overrideWith(() => _Here([pier])),
        directModelRegistryProvider.overrideWithValue(models),
        webSearchEnabledProvider.overrideWithBuild((_, _) => false),
        imageGenerationEnabledProvider.overrideWithBuild((_, _) => false),
        codeInterpreterEnabledProvider.overrideWithBuild((_, _) => false),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {})
      ..listen(temporaryChatEnabledProvider, (_, _) {})
      ..read(temporaryChatEnabledProvider.notifier).set(true);
    await container.read(openWebUiDirectConnectionsProvider.future);
    await container.read(
      effectiveDirectConnectionProfilesFutureProvider.future,
    );
    await container.read(activeServerProvider.future);
    await container.read(modelsProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_home.id);
    if (!begun) return container;
    final chat = Conversation(
      id: chatId,
      title: 'Tides',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      messages: [
        for (final (index, (role, content)) in const [
          ('user', 'High tide?'),
          ('assistant', 'At noon.'),
          ('user', 'And low?'),
          ('assistant', 'At six.'),
        ].indexed)
          ChatMessage(
            id: 'm$index',
            role: role,
            content: content,
            timestamp: DateTime.utc(2026),
            metadata: {
              if (role == 'assistant' && byPier) 'transport': 'direct',
              if (index > 0) 'parentId': 'm${index - 1}',
            },
          ),
      ],
    );
    container
        .read(activeConversationProvider.notifier)
        .set(byPier ? asToldTo(chat, pier) : chat);
    return container;
  }

  void pick(ProviderContainer container, Model model) {
    container.read(selectedModelProvider.notifier).set(model);
    container.read(isManualModelSelectionProvider.notifier).set(true);
  }

  /// The device sends what the server hands back to [profile].
  void reaches(ProviderContainer container, DirectConnectionProfile profile) =>
      server.handBack = (messageId) => container
          .read(openWebUiRelayedAnswersProvider.notifier)
          .left(messageId, profile);

  String? askedAbout(ProviderContainer container) =>
      earlierMessagesNotSent(container)?.server;

  final starts =
      <String, Future<void> Function(ProviderContainer, EarlierMessagesYes?)>{
        'a message': (c, yes) => durableSend(c, 'Neap?', null, agreed: yes),
        'a regenerated answer': (c, yes) =>
            regenerateHistoricalMessageById(c, 'm3', agreed: yes),
        'an edit': (c, yes) => resendEditedUserMessage(
          c,
          messageId: 'm2',
          newText: 'Spring tide?',
          agreed: yes,
        ),
      };

  for (final MapEntry(key: what, value: start) in starts.entries) {
    test('$what goes to a connection of the account\'s own only after a yes, '
        'and the next one there unasked', () async {
      final container = await opened();
      pick(container, on(reef));
      late final EarlierMessages earlier;
      await check(start(container, null)).throws<EarlierMessagesNotSent>(
        (it) => it.has((e) => earlier = e.earlier, 'earlier')
          ..has((e) => e.server, 'server').equals('The reef')
          ..has((e) => e.sendsDocuments, 'documents').isFalse(),
      );
      check(server.asked).isEmpty();

      reaches(container, reef);
      final yes = EarlierMessagesYes(earlier);
      // Another one is picked while the question is up.
      pick(container, on(bay));
      await start(container, yes);
      check(server.asked).length.equals(1);
      check(container.read(activeConversationProvider)?.id).equals(chatId);

      pick(container, on(reef));
      check(askedAbout(container)).isNull();
      await durableSend(container, 'And then?', null);
      check(server.asked).length.equals(2);

      // The server has had all of it, the other connection has not.
      pick(container, own);
      check(askedAbout(container)).isNull();
      pick(container, on(bay));
      check(askedAbout(container)).equals('The bay');
      // Said to the server alone, it is new to the connection.
      pick(container, own);
      await durableSend(container, 'Thanks. And at night?', null);
      pick(container, on(reef));
      check(askedAbout(container)).equals('The reef');
    });
  }

  test('a turn the server never handed back leaves the connection told '
      'nothing', () async {
    final container = await opened();
    pick(container, on(reef));
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    await durableSend(container, 'Neap?', null, agreed: yes);
    check(server.asked).length.equals(1);
    check(askedAbout(container)).equals('The reef');
  });

  test('one yes takes a call\'s words, or all that waited in the queue, to '
      'where it was given for', () async {
    final container = await opened();
    pick(container, on(reef));
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    await readyToTakeEarlierMessages(container, yes);
    // The chat is the account's already: it stays.
    check(takeAgreedEarlierMessages(container, yes)).isFalse();
    pick(container, on(bay));
    // The first is never handed back.
    await durableSend(container, 'Neap?', null, agreed: yes);
    reaches(container, reef);
    await durableSend(container, 'And then?', null, agreed: yes);
    check([
      for (final request in server.asked)
        (request['model_item'] as Map)['urlIdx'],
    ]).deepEquals([0, 0]);
    check(askedAbout(container)).equals('The bay');
    pick(container, on(reef));
    check(askedAbout(container)).isNull();
  });

  test('a new chat begun with such a connection asks nothing there', () async {
    final container = await opened(begun: false);
    pick(container, on(reef));
    await durableSend(container, 'High tide?', null);
    check(server.asked).length.equals(1);
    check(askedAbout(container)).isNull();
    await durableSend(container, 'And low?', null);
    check(server.asked).length.equals(2);
    pick(container, on(bay));
    check(askedAbout(container)).equals('The bay');
  });

  test('from a connection of this device\'s, the question names both who get '
      'it', () async {
    final container = await opened(byPier: true);
    pick(container, on(reef));
    final earlier = earlierMessagesNotSent(container)!;
    check(earlier.server).equals('Home, The reef');
    reaches(container, reef);
    await durableSend(
      container,
      'Neap?',
      null,
      agreed: EarlierMessagesYes(earlier),
    );
    check(server.asked).length.equals(1);
    check(askedAbout(container)).isNull();
    pick(container, own);
    check(askedAbout(container)).isNull();
    // What was said since is new to this device's connection.
    pick(container, on(pier));
    check(askedAbout(container)).equals('The pier');
  });

  for (final (what, file, sent, stays) in [
    (
      'a document the server read',
      {'type': 'file', 'id': 'f1', 'url': 'f1'},
      true,
      false,
    ),
    (
      'a document this device read',
      {'type': 'file', 'url': 'direct-local:f1', 'source': 'direct_local'},
      false,
      true,
    ),
    ('a picture', {'type': 'image', 'url': 'f1'}, false, false),
  ]) {
    test('the question says where the text of $what goes', () async {
      final container = await opened();
      final open = container.read(activeConversationProvider.notifier);
      final chat = container.read(activeConversationProvider)!;
      final [first, ...rest] = chat.messages;
      open.set(
        chat.copyWith(
          messages: [
            first.copyWith(files: [file]),
            ...rest,
          ],
        ),
      );
      pick(container, on(reef));
      check(earlierMessagesNotSent(container)!)
        ..has((it) => it.sendsDocuments, 'sent').equals(sent)
        ..has((it) => it.hasDocuments, 'stays').equals(stays);
    });
  }

  test('a yes holds for the address it was given for', () async {
    final container = await opened();
    pick(container, on(reef));
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    final moved = _at('reef', url: 'https://sea.example.test/v1');
    (container.read(openWebUiDirectConnectionsProvider.notifier) as _Accounts)
        .use([moved, bay]);
    await check(durableSend(container, 'Neap?', null, agreed: yes))
        .throws<EarlierMessagesNotSent>();
    check(server.asked).isEmpty();
  });
}
