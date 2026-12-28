/// A temporary chat asks before what was said in it goes to a Direct connection
/// that has not had it, as it asks before that goes to the account's server.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/apple_pcc_providers.dart'
    show appleOnDeviceOfferedProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Answers every question at once, and keeps what it was asked and where.
final class _Provider implements DirectProviderAdapter {
  _Provider(this.key);

  /// What it does with a question instead: throws as it is handed over, turns it
  /// down itself, or sends it and has no answer.
  _Trouble? trouble;

  @override
  final String key;
  final asked = <(String url, DirectCompletionRequest)>[];

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    if (trouble == _Trouble.thrown) throw StateError('no route');
    if (trouble != _Trouble.turnedDown) {
      asked.add((profile.baseUrl, request));
      request.leaving(CancelToken());
    }
    return DirectCompletionRun(
      id: 'run-${asked.length}',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: Stream.fromIterable(
        trouble == null
            ? const [DirectContentDelta('Low at six.'), DirectStreamDone()]
            : const [DirectStreamError('No.')],
      ),
      cancelToken: CancelToken(),
      done: Future.value(),
    );
  }
}

enum _Trouble { thrown, turnedDown, unanswered }

/// The account's server, asked for a file.
final class _Files extends ApiService {
  _Files() : super(serverConfig: _home, workerManager: WorkerManager());

  Future<void> Function()? asked;

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    await asked?.call();
    return const {};
  }
}

final class _Connections extends DirectConnectionProfilesController {
  _Connections(this.all);
  final List<DirectConnectionProfile> all;

  @override
  Future<List<DirectConnectionProfile>> build() async => all;

  void use(List<DirectConnectionProfile> all) => state = AsyncData(all);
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

const _begun = [
  ('user', 'High tide?'),
  ('assistant', 'At noon.'),
  ('user', 'And low?'),
  ('assistant', 'At six.'),
];

const _home = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://home.example.test',
);

DirectConnectionProfile _at(String id, {String? url, String? name}) =>
    DirectConnectionProfile(
      id: id,
      name: name ?? 'The $id',
      adapterKey: kOllamaAdapterKey,
      baseUrl: url ?? 'http://$id.example.test:11434',
    );

void main() {
  const chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
  final [reef, bay] = [_at('reef'), _at('bay')];
  late _Provider provider;
  late _Files files;
  late DirectModelRegistry models;

  late Map<String, Model> listed;

  /// The one model of [connection].
  Model on(DirectConnectionProfile connection) =>
      listed[connectionTold(connection)] ??= models.replaceProfileModels(
        connection,
        [DirectRemoteModel(id: 'tides')],
      ).single;

  /// A temporary chat [told] was asked in last; the account's when null.
  Future<ProviderContainer> opened(
    DirectConnectionProfile? told, {
    List<DirectConnectionProfile>? connections,
    String? newChatFolder,
  }) async {
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    provider = _Provider(kOllamaAdapterKey);
    files = _Files();
    models = DirectModelRegistry();
    listed = {};
    final own = DirectConnectionProfile.appleOnDevice();
    [reef, bay, own, ...?connections].forEach(on);
    final container = ProviderContainer(
      overrides: [
        directLocalDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        ...openWebUiStorageOpenOverrides(database: store),
        isAuthenticatedProvider2.overrideWithValue(true),
        activeServerProvider.overrideWith((_) async => _home),
        apiServiceProvider.overrideWithValue(files),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWith(_Picked.new),
        newChatFolderProvider.overrideWithValue(newChatFolder),
        reviewerModeProvider.overrideWithValue(false),
        appleOnDeviceOfferedProvider.overrideWithValue(true),
        applePccPlatformSupportedProvider.overrideWithValue(true),
        modelsProvider.overrideWith(() => _Models(listed.values.toList())),
        directConnectionProfilesProvider.overrideWith(
          () => _Connections(connections ?? [reef, bay]),
        ),
        directModelRegistryProvider.overrideWithValue(models),
        directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
        directProviderAdapterRegistryProvider.overrideWithValue(
          DirectProviderAdapterRegistry([
            provider,
            _Provider(kApplePccAdapterKey),
          ]),
        ),
        webSearchEnabledProvider.overrideWithBuild((_, _) => false),
        imageGenerationEnabledProvider.overrideWithBuild((_, _) => false),
        codeInterpreterEnabledProvider.overrideWithBuild((_, _) => false),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {});
    await container.read(
      effectiveDirectConnectionProfilesFutureProvider.future,
    );
    await container.read(activeServerProvider.future);
    await container.read(modelsProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_home.id);
    final chat = Conversation(
      id: chatId,
      title: 'Tides',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      messages: [
        for (final (index, (role, content)) in _begun.indexed)
          ChatMessage(
            id: 'm$index',
            role: role,
            content: content,
            timestamp: DateTime.utc(2026),
            metadata: {
              if (role == 'assistant' && told != null) 'transport': 'direct',
              if (index > 0) 'parentId': 'm${index - 1}',
            },
          ),
      ],
    );
    container
        .read(activeConversationProvider.notifier)
        .set(told == null ? chat : asToldTo(chat, told));
    return container;
  }

  /// Picks [model] by hand.
  void pick(ProviderContainer container, Model model) {
    container.read(selectedModelProvider.notifier).set(model);
    container.read(isManualModelSelectionProvider.notifier).set(true);
  }

  List<String> said(ProviderContainer container) => [
    for (final message in container.read(chatMessagesProvider))
      if (message.metadata?['archivedVariant'] != true) message.content.trim(),
  ];

  final starts =
      <
        String,
        (
          Future<void> Function(ProviderContainer, EarlierMessagesYes?),
          List<String>,
        )
      >{
        'message': (
          (c, yes) => durableSend(c, 'Low tide?', null, agreed: yes),
          ['High tide?', 'At noon.', 'And low?', 'At six.', 'Low tide?'],
        ),
        'regenerated answer': (
          (c, yes) => regenerateHistoricalMessageById(c, 'm3', agreed: yes),
          ['High tide?', 'At noon.', 'And low?'],
        ),
        'edit': (
          (c, yes) => resendEditedUserMessage(
            c,
            messageId: 'm2',
            newText: 'Spring tide?',
            agreed: yes,
          ),
          ['High tide?', 'At noon.', 'Spring tide?'],
        ),
      };

  for (final MapEntry(key: what, value: (start, told)) in starts.entries) {
    for (final (from, last) in [
      ('the account\'s server', null),
      ('another connection', bay),
      ('this device alone', DirectConnectionProfile.appleOnDevice()),
    ]) {
      test('a $what goes to a connection that was not told what went to $from '
          'only after a yes, and the next one unasked', () async {
        final container = await opened(last);
        final model = on(reef);
        pick(container, model);
        late final EarlierMessages earlier;
        await check(start(container, null)).throws<EarlierMessagesNotSent>(
          (it) => it.has((e) => earlier = e.earlier, 'earlier')
            ..has((e) => e.server, 'server').equals('The reef')
            ..has((e) => e.serverHost, 'host').isNull()
            ..has((e) => e.hasDocuments, 'documents stay').isFalse(),
        );
        check(provider.asked).isEmpty();
        check(said(container))
            .deepEquals([for (final (_, words) in _begun) words]);

        // Another one is picked while the question is up.
        final yes = EarlierMessagesYes(earlier);
        pick(container, on(bay));
        await start(container, yes);
        final (url, request) = provider.asked.single;
        check(url).equals(reef.baseUrl);
        check([
          for (final message in request.messages)
            if (message.role != 'system')
              message.parts
                  .whereType<DirectTextPart>()
                  .map((p) => p.text)
                  .join()
                  .trim(),
        ]).deepEquals(told);
        check(said(container)).last.equals('Low at six.');
        check(container.read(activeConversationProvider)?.id).equals(chatId);

        pick(container, model);
        await durableSend(container, 'And neap?', null);
        check(provider.asked).length.equals(2);
        // The yes was for that connection.
        pick(container, on(bay));
        await check(durableSend(container, 'And there?', null))
            .throws<EarlierMessagesNotSent>();
        check(provider.asked).length.equals(2);
      });
    }

    test('a $what on this device alone is not asked about, and what it says '
        'there is new to a connection', () async {
      final container = await opened(reef);
      final own = DirectConnectionProfile.appleOnDevice();
      pick(container, on(own));
      await start(container, null);
      pick(container, on(reef));
      check(earlierMessagesNotSent(container)?.server).equals('The reef');
    });
  }

  test(
    'a message is asked about for the connection it goes to, though one that '
    'needs no question is picked while it is prepared',
    () async {
      for (var step = 0; step < 20; step++) {
        final container = await opened(bay);
        pick(container, on(reef));
        final sent = sendMessage(container, 'Low tide?', null);
        final ended = sent.then((_) {}, onError: (_) {});
        for (var i = 0; i < step; i++) {
          await Future<void>.value();
        }
        pick(container, on(bay));
        await ended;
        check(because: 'picked at step $step', provider.asked).isEmpty();
        check(said(container))
            .deepEquals([for (final (_, words) in _begun) words]);
      }
    },
  );

  test('a connection whose address is edited is another place', () async {
    final container = await opened(reef);
    pick(container, on(reef));
    check(earlierMessagesNotSent(container)).isNull();
    final moved = _at('reef', url: 'https://sea.example.test');
    (container.read(directConnectionProfilesProvider.notifier) as _Connections)
        .use([moved, bay]);
    await container.read(
      effectiveDirectConnectionProfilesFutureProvider.future,
    );
    pick(container, on(moved));
    check(earlierMessagesNotSent(container)?.server).equals('The reef');
  });

  test('a yes to a connection holds for no other address of it', () async {
    final container = await opened(bay);
    pick(container, on(reef));
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    final moved = _at('reef', url: 'https://sea.example.test');
    (container.read(directConnectionProfilesProvider.notifier) as _Connections)
        .use([moved, bay]);
    await container.read(
      effectiveDirectConnectionProfilesFutureProvider.future,
    );
    pick(container, on(moved));
    await check(durableSend(container, 'Low tide?', null, agreed: yes))
        .throws<Object>();
    check(provider.asked).isEmpty();
    check(earlierMessagesNotSent(container)?.server).equals('The reef');
  });

  test(
    'the text of a document is said to go along to a connection, and to stay '
    'for the account\'s server',
    () async {
      final container = await opened(bay);
      pick(container, on(reef));
      check(earlierMessagesNotSent(container)?.sendsDocuments).equals(false);
      final chat = container.read(activeConversationProvider)!;
      container
          .read(activeConversationProvider.notifier)
          .set(
            chat.copyWith(
              messages: [
                chat.messages.first.copyWith(
                  attachmentIds: ['direct-local:tides'],
                  files: [
                    {'source': 'direct_local', 'url': 'direct-local:tides'},
                  ],
                ),
                ...chat.messages.skip(1),
              ],
            ),
          );
      final connection = earlierMessagesNotSent(container)!;
      check((connection.sendsDocuments, connection.hasDocuments))
          .equals((true, false));
      final account = earlierMessagesNotSent(
        container,
        model: const Model(id: 'harbor', name: 'Harbor'),
      )!;
      check((account.sendsDocuments, account.hasDocuments))
          .equals((false, true));
    },
  );

  test('of two connections called the same, the address says which', () async {
    final twin = _at('bay', name: 'The reef');
    final container = await opened(null, connections: [reef, twin]);
    pick(container, on(twin));
    check(earlierMessagesNotSent(container)?.serverHost)
        .equals('bay.example.test');
  });

  test('of a connection called as its model is, the address says that the '
      'connection is meant', () async {
    final cove = _at('cove', name: 'tides');
    final container = await opened(null, connections: [reef, cove]);
    pick(container, on(cove));
    check(earlierMessagesNotSent(container)?.serverHost)
        .equals('cove.example.test');
  });

  test(
    'a turn refused after a yes leaves the chat told to no one new',
    () async {
      final container = await opened(null);
      pick(container, on(reef));
      final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
      await check(
        durableSend(container, 'This?', ['direct-local:gone'], agreed: yes),
      ).throws<Object>();
      check(provider.asked).isEmpty();
      check(said(container))
          .deepEquals([for (final (_, words) in _begun) words]);
      check(earlierMessagesNotSent(container)?.server).equals('The reef');
    },
  );

  test('an answer stopped before it is asked for leaves the chat told to the '
      'connection it was', () async {
    final container = await opened(bay);
    pick(container, on(reef));
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    takeAgreedEarlierMessages(container, yes);
    final stopped = Completer<bool>();
    var begun = false;
    container.listen(chatMessagesProvider, (_, messages) {
      if (begun || !messages.last.isStreaming) return;
      begun = true;
      // Once the run is there: a Stop can't come in the step that starts it.
      scheduleMicrotask(
        () => stopped.complete(container.read(stopGenerationSettledProvider)()),
      );
    });
    await regenerateMessage(container, 'And low?', null, agreed: yes);
    await stopped.future;
    check(provider.asked).isEmpty();
    check(earlierMessagesNotSent(container)?.server).equals('The reef');
    pick(container, on(bay));
    check(earlierMessagesNotSent(container)).isNull();
  });

  /// What ends a turn before anything of it left, once the chat is marked.
  final endings =
      <String, void Function(ProviderContainer, List<Future<void>> settled)>{
        'its file can\'t be read': (_, _) {},
        'it is stopped': (container, settled) => files.asked = () async {
          settled.add(container.read(stopGenerationSettledProvider)());
        },
        'the account changes': (container, _) =>
            files.asked = () async =>
                container.invalidate(openWebUiAuthSessionEpochProvider),
        'its request can\'t be made': (_, _) =>
            provider.trouble = _Trouble.thrown,
        'its request is turned down here': (_, _) =>
            provider.trouble = _Trouble.turnedDown,
      };

  for (final MapEntry(key: how, value: end) in endings.entries) {
    for (final again in [false, true]) {
      final what = again ? 'an answer given again' : 'a message';
      test('$what of which nothing left, as $how, leaves the chat told to no '
          'one new', () async {
        final container = await opened(bay);
        final needsFile = !how.startsWith('its request');
        if (again && needsFile) {
          final chat = container.read(activeConversationProvider)!;
          container
              .read(activeConversationProvider.notifier)
              .set(
                chat.copyWith(
                  messages: [
                    for (final message in chat.messages)
                      message.id == 'm2'
                          ? message.copyWith(
                              files: const [
                                {'type': 'image', 'url': 'chart'},
                              ],
                            )
                          : message,
                  ],
                ),
              );
        }
        pick(container, on(reef));
        final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
        final settled = <Future<void>>[];
        end(container, settled);
        final turn = again
            ? regenerateHistoricalMessageById(container, 'm3', agreed: yes)
            : durableSend(
                container,
                'This?',
                needsFile ? ['chart'] : null,
                agreed: yes,
              );
        await turn.then<void>((_) {}, onError: (_) {});
        await settled.wait;
        check(provider.asked).isEmpty();
        // The answer has ended, whatever ended it.
        check(container.read(isChatStreamingProvider)).isFalse();
        final answer = container.read(chatMessagesProvider).last;
        check(answer.isStreaming).isFalse();
        // Only a Stop leaves nothing to say.
        final wasStopped = settled.isNotEmpty;
        check(answer.error == null).equals(wasStopped);

        files.asked = null;
        provider.trouble = null;
        pick(container, on(reef));
        await check(durableSend(container, 'And there?', null))
            .throws<EarlierMessagesNotSent>(
              (it) =>
                  it.has((e) => e.earlier.server, 'server').equals('The reef'),
            );
        // The words of the message were for the reef alone; an answer given
        // again adds none.
        pick(container, on(bay));
        check(earlierMessagesNotSent(container)?.server)
            .equals(again ? null : 'The bay');
        check(provider.asked).isEmpty();
      });
    }
  }

  for (final again in [false, true]) {
    test(
      '${again ? 'an answer given again' : 'a message'} that left and has no '
      'answer leaves the chat told to its connection',
      () async {
        final container = await opened(null);
        pick(container, on(reef));
        final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
        provider.trouble = _Trouble.unanswered;
        final turn = again
            ? regenerateHistoricalMessageById(container, 'm3', agreed: yes)
            : durableSend(container, 'This?', null, agreed: yes);
        await turn.then<void>((_) {}, onError: (_) {});
        check(provider.asked).length.equals(1);
        check(earlierMessagesNotSent(container)).isNull();
      },
    );
  }

  test('a chat of the account\'s asks before a message goes there that was '
      'for a connection it never left for', () async {
    final container = await opened(null);
    pick(container, on(reef));
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    await durableSend(container, 'This?', [
      'chart',
    ], agreed: yes).then<void>((_) {}, onError: (_) {});
    check(provider.asked).isEmpty();
    check(
      earlierMessagesNotSent(
        container,
        model: const Model(id: 'harbor', name: 'Harbor'),
      )?.server,
    ).equals('Home');
  });

  test('a chat that ends with its account is told nothing of a picture it '
      'could not read', () async {
    final container = await opened(null);
    pick(container, on(reef));
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    files.asked = () async =>
        container.invalidate(openWebUiAuthSessionEpochProvider);
    await durableSend(container, 'This?', ['chart'], agreed: yes);
    check(provider.asked).isEmpty();
    check(container.read(chatMessagesProvider).last.error).isNull();
  });

  for (final (where, place, folder) in [
    ('where new chats go to a folder', (PendingFolderId _) {}, null),
    (
      'put in another folder while it was on a model of the account',
      (PendingFolderId chat) => chat.fileIn('tides'),
      null,
    ),
    (
      "on a folder's own page",
      (PendingFolderId chat) => chat.set('tides'),
      'tides',
    ),
  ]) {
    test('a new one begun $where is in ${folder == null ? 'none' : 'that one'}',
        () async {
      final container = await opened(null, newChatFolder: 'boats');
      startNewChat(container, modelForNewConversation: on(reef));
      container.read(temporaryChatEnabledProvider.notifier).set(true);
      place(container.read(pendingFolderIdProvider.notifier));
      await durableSend(container, 'High tide?', null);
      final chat = container.read(activeConversationProvider)!;
      check(isTemporaryChat(chat.id)).isTrue();
      check(chat.folderId).equals(folder);
    });
  }

  test('a first message that never left asks nothing as it is sent again to '
      'the same connection', () async {
    final container = await opened(bay);
    final chat = container.read(activeConversationProvider)!;
    container
        .read(activeConversationProvider.notifier)
        .set(chat.copyWith(id: 'local:0b7a', messages: const []));
    pick(container, on(reef));
    await durableSend(container, 'This?', [
      'chart',
    ]).then<void>((_) {}, onError: (_) {});
    check(provider.asked).isEmpty();
    check(earlierMessagesNotSent(container)).isNull();
    pick(container, on(bay));
    check(earlierMessagesNotSent(container)?.server).equals('The bay');
  });
}
