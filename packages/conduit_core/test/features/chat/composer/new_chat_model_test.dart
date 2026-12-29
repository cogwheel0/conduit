import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/draft_model.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart'
    show VoiceCallEligibility, resolveVoiceCallEligibility;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show TailscaleRefusalReason;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/voice/voice_session.dart' show VoiceCallRefusal;
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/legacy.dart' show StateProvider;
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart' show FutureProvider;
import 'package:test/test.dart';

import '../../../support/draft_input.dart';
import '../providers/lost_direct_model_test.dart'
    show
        ModelsApp,
        hide,
        holdFolders,
        localId,
        mint,
        open,
        profileOf,
        refused,
        selected,
        setDefault,
        start;

final _chat = withChatStorageProvenance(
  Conversation(
    id: 'saved',
    title: 'Kites',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.directLocal,
);

/// What changes while a call waits as the app starts.
enum _Start { signedIn, client, box }

/// Direct connections that say who was asked.
final class _Services implements DirectProviderAdapter {
  final asked = <String>[];

  List<Override> get overrides => [
    directProviderAdapterRegistryProvider.overrideWithValue(
      DirectProviderAdapterRegistry([this]),
    ),
    directConnectionProfilesProvider.overrideWith(_Profiles.new),
  ];

  @override
  String get key => kOllamaAdapterKey;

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
    asked.add(profile.id);
    return DirectCompletionRun(
      id: 'run-${asked.length}',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: Stream.fromIterable(const [
        DirectContentDelta('At six.'),
        DirectStreamDone(),
      ]),
      cancelToken: CancelToken(),
      done: Future.value(),
    );
  }
}

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => [
    for (final id in ['cloud', 'local']) profileOf(id),
  ];
}

final class _Unread extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() => Completer<Never>().future;
}

/// What somebody wrote in New Chat goes to the model they picked for it, also
/// after the app was started again; never to the usual one by itself.
void main() {
  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );
  late AppDatabase account;
  late AppDatabase device;
  setUp(() {
    account = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    addTearDown(account.close);
    addTearDown(device.close);
  });

  /// Where the drafts of this run are, and how often something changed on which one
  /// is asked for again.
  final stores = <ComposerDraftStore>{};
  var asks = 0;

  for (final signedIn in [true, false]) {
    /// The app starts, and shows New Chat with its message box.
    Future<({ModelsApp app, DraftInput box})> run([
      List<Override> overrides = const [],
      List<Model> more = const [],
      StateProvider<AuthStatus>? status,
      StateProvider<bool>? client,
    ]) async {
      final app = await start(
        signedIn: signedIn,
        database: account,
        accountStorage: signedIn,
        overrides: [
          directLocalDatabaseProvider.overrideWithValue(device),
          ...overrides,
        ],
        more: more,
        status: status,
        client: client,
      );
      final box = DraftInput();
      final boxes = app.container.read(messageBoxesProvider);
      final binding = ComposerDraftBinding(
        box,
        onFailure: (_, _) {},
        boxes: boxes,
      );
      addTearDown(binding.dispose);
      stores.clear();
      void changed() => asks++;
      app.container
        ..listen(newChatModelProvider, (_, _) {})
        ..listen(waitingModelProvider, (_, _) => changed())
        ..listen(selectedModelProvider, (_, _) => changed())
        ..listen(composerDraftContextProvider, (_, context) {
          changed();
          stores.addAll([?context.store]);
          binding.bind(context);
        }, fireImmediately: true);
      return (app: app, box: box);
    }

    /// The account keeps the chat, and has nothing for its server to answer.
    Future<void> noneForTheServer() async {
      final kept = await account.select(account.messages).get();
      check(kept.map((message) => message.model).toSet()).deepEquals({localId});
      final waiting = await account.select(account.outboxOps).get();
      check(
        waiting.map((op) => op.kind),
      ).not((it) => it.contains('requestCompletion'));
    }

    /// All that was asked of the drafts' storage has been answered, and what came
    /// of that, too.
    Future<void> settle() async {
      var before = -1;
      while (before != asks) {
        before = asks;
        await pumpEventQueue();
        for (final store in stores) {
          await store.flush();
        }
        await pumpEventQueue();
      }
    }

    /// A run in which [words] are written for the Direct model `local`, beside
    /// the usual one.
    Future<void> written(String words) async {
      final (:app, :box) = await run();
      final usual = mint(app, 'cloud');
      final local = mint(app, 'local');
      app.discovery.list([usual, local]);
      await settle();
      check(selected(app)?.id).not((it) => it.equals(localId));
      chooseModelByHand(app.container, local);
      box.replacePlainText(words);
      await settle();
      app.container.dispose();
    }

    if (!signedIn) {
      for (final profile in [
        for (final (id, adapter, url) in [
          ('shed', kOllamaAdapterKey, 'http://shed.example'),
          ('pier', kOpenAiCompatibleAdapterKey, 'https://pier.example/v1'),
          ('router', kOpenAiCompatibleAdapterKey, kOpenRouterApiBaseUrl),
        ])
          DirectConnectionProfile(
            id: id,
            name: id,
            adapterKey: adapter,
            baseUrl: url,
          ),
        DirectConnectionProfile.appleOnDevice(),
        DirectConnectionProfile.applePrivateCloudCompute(),
      ]) {
        test(
          'no account: what is written on ${profile.name}, the one used last, '
          'comes back on it',
          () async {
            Model listed(ModelsApp app) => app.registry.replaceProfileModels(
              profile,
              [DirectRemoteModel(id: 'sample')],
            ).single;
            final (app: first, box: typed) = await run();
            final last = listed(first);
            first.discovery.list([mint(first, 'cloud'), last]);
            await settle();
            // A chat on it, whose model nobody picked here.
            open(first, _chat.copyWith(model: last.id));
            await settle();
            check(selected(first)).identicalTo(last);
            startNewChat(first.container);
            await settle();
            check(selected(first)).identicalTo(last);
            typed.replacePlainText('When is it low?');
            await settle();
            first.container.dispose();

            final (:app, :box) = await run();
            final again = listed(app);
            app.discovery.list([mint(app, 'cloud'), again]);
            await settle();
            check(box.text).equals('When is it low?');
            check(selected(app)).identicalTo(again);
            app.container.dispose();

            final (app: gone, box: left) = await run();
            gone.discovery.list([mint(gone, 'cloud')]);
            await settle();
            check(selected(gone)).isNull();
            check(left.text).equals('When is it low?');
            await refused(gone);
          },
        );
      }
    }

    group(signedIn ? 'signed in:' : 'no account:', () {
      test('they are for that one after a start', () async {
        await written('When is it low?');
        final (:app, :box) = await run();
        final usual = mint(app, 'cloud');
        final local = mint(app, 'local');
        app.discovery.list([usual, local]);
        await settle();
        check(box.text).equals('When is it low?');
        check(selected(app)).identicalTo(local);
        await prepareChatTurnBackend(app.container);
        check(selected(app)).identicalTo(local);
      });

      if (!signedIn) {
        test("a call does not take the usual Direct model's side for words "
            'written for a server that is signed out', () async {
          final (:app, box: _) = await run();
          final usual = mint(app, 'cloud');
          app.discovery.list([usual]);
          await settle();
          check(selected(app)).identicalTo(usual);
          app.container
              .read(waitingModelProvider.notifier)
              .wait(
                storedModel(
                  app.container.read,
                  const Model(id: 'kestrel', name: 'Kestrel'),
                ),
              );
          final call = await app.container.read(
            FutureProvider((ref) => resolveVoiceCallEligibility(ref)).future,
          );
          check(call.refusal).equals(VoiceCallRefusal.signInRequired);
        });
      }

      if (signedIn) {
        test('a call has its whole time for the model after a slow read of the '
            'draft', () async {
          await written('When is it low?');
          final held = Completer<void>();
          addTearDown(() => held.isCompleted ? null : held.complete());
          final holds = [
            for (final drafts in [account, device])
              drafts.transaction(() => held.future),
          ];
          final (:app, box: _) = await run();
          await pumpEventQueue();
          check(draftsModel(app.container.read).isAsked).isTrue();

          var now = DateTime.utc(2026);
          VoiceCallEligibility? told;
          final call = withClock(
            Clock(() => now),
            () => app.container
                .read(
                  FutureProvider(
                    (ref) => resolveVoiceCallEligibility(ref),
                  ).future,
                )
                .then((it) => told = it),
          );
          await pumpEventQueue();
          now = now.add(const Duration(seconds: 10));
          held.complete();
          await Future.wait(holds);
          await settle();
          check(told).isNull();
          final local = mint(app, 'local');
          app.discovery.list([mint(app, 'cloud'), local]);
          check((await call).model).identicalTo(local);
        });

        // Not among the models kept from the last run.
        const kestrel = Model(id: 'kestrel', name: 'Kestrel');
        for (final (what, change, goesTo) in [
          ('the sign-in, still being read', _Start.signedIn, kestrel.id),
          (
            "the server's client, made a moment later",
            _Start.client,
            kestrel.id,
          ),
          ('neither, once the box has no model of its own', _Start.box, null),
        ]) {
          test('a call asked for as the app starts waits for $what', () async {
            final status = StateProvider(
              (_) => change == _Start.client
                  ? AuthStatus.authenticated
                  : AuthStatus.loading,
            );
            final client = StateProvider((_) => change != _Start.client);
            final (:app, box: _) = await run(
              [
                authNavigationStateProvider.overrideWith(
                  (ref) => ref.watch(status) == AuthStatus.loading
                      ? AuthNavigationState.loading
                      : AuthNavigationState.authenticated,
                ),
              ],
              [kestrel],
              status,
              client,
            );
            final usual = mint(app, 'cloud');
            app.discovery.list([usual]);
            await settle();
            app.container
                .read(waitingModelProvider.notifier)
                .wait(storedModel(app.container.read, kestrel));
            VoiceCallEligibility? told;
            final call = app.container
                .read(
                  FutureProvider(
                    (ref) => resolveVoiceCallEligibility(ref),
                  ).future,
                )
                .then((it) => told = it);
            await settle();
            check(told).isNull();
            switch (change) {
              case _Start.signedIn:
                app.container.read(status.notifier).state =
                    AuthStatus.authenticated;
              case _Start.client:
                app.container.read(client.notifier).state = true;
              case _Start.box:
                chooseModelByHand(app.container, usual);
            }
            check((await call).model?.id).equals(goesTo ?? usual.id);
          });
        }
      }

      // Without an account the words are not shown before a Direct model is there.
      if (signedIn) {
        test('Send waits while it is looked for', () async {
          await written('When is it low?');
          final (:app, box: _) = await run();
          await settle();
          final sent = Future.sync(() => chatTurnModel(app.container, null));
          final local = mint(app, 'local');
          app.discovery.list([mint(app, 'cloud'), local]);
          check(await sent).identicalTo(local);
        });
      }

      // The drafts' storage answers late.
      for (final (how, back) in <(String, void Function(ModelsApp, Model))>[
        ('back from a chat', (app, _) => startNewChat(app.container)),
        (
          'by a New Chat that brings the usual one',
          (app, usual) => startNewChat(
            app.container,
            modelForNewConversation: usual,
            pickedFor: PickedFor.usual,
          ),
        ),
      ]) {
        for (final theirs in [true, false]) {
          test('sent before the draft has said its model, $how, they go to '
              '${theirs ? 'that one' : 'the one selected, as it has none'}',
              () async {
            final service = _Services();
            final (:app, :box) = await run(service.overrides);
            final usual = mint(app, 'cloud');
            final local = mint(app, 'local');
            app.discovery.list([usual, local]);
            await settle();
            if (theirs) chooseModelByHand(app.container, local);
            box.replacePlainText('When is it low?');
            await settle();
            open(app, _chat.copyWith(model: usual.id));
            await settle();
            check(selected(app)).identicalTo(usual);

            final held = Completer<void>();
            addTearDown(() => held.isCompleted ? null : held.complete());
            final holds = [
              for (final drafts in [account, device])
                drafts.transaction(() => held.future),
            ];
            back(app, usual);
            await pumpEventQueue();
            final shown = selected(app)!;
            final asked = captureChatSendOwner(app.container);
            check(asked.model.now(app.container)).isNull();
            final found = draftsModel(
              app.container.read,
            ).answered.then((_) => selected(app)?.id);
            final call = app.container.read(
              FutureProvider((ref) => resolveVoiceCallEligibility(ref)).future,
            );
            final sending = durableSend(
              app.container,
              'When is it low?',
              null,
              askedBy: asked,
            );
            await pumpEventQueue();
            check(service.asked).isEmpty();
            held.complete();
            await Future.wait(holds);
            check(
              await found,
              because: 'who is let go finds it selected',
            ).equals(theirs ? localId : shown.id);
            check((await call).model?.id).equals(theirs ? localId : shown.id);
            await sending;
            final kept = [
              for (final drafts in [account, device])
                ...await drafts.select(drafts.messages).get(),
            ];
            check(kept.map((message) => message.model).toSet())
                .deepEquals({
                  theirs ? localId : shown.id,
                  // A question for the server names none.
                  if (!theirs && shown.id == 'account-default') null,
                });
            if (theirs) check(service.asked).deepEquals(['local']);
          });
        }
      }

      test('one picked before the draft has said its model is taken at once',
          () async {
        final service = _Services();
        final (:app, :box) = await run(service.overrides);
        final usual = mint(app, 'cloud');
        final local = mint(app, 'local');
        app.discovery.list([usual, local]);
        await settle();
        chooseModelByHand(app.container, local);
        box.replacePlainText('When is it low?');
        await settle();
        open(app, _chat.copyWith(model: local.id));
        await settle();
        final held = Completer<void>();
        final holds = [
          for (final drafts in [account, device])
            drafts.transaction(() => held.future),
        ];
        startNewChat(app.container);
        await pumpEventQueue();
        final before = captureChatSendOwner(app.container);
        final sending = durableSend(
          app.container,
          'When is it low?',
          null,
          askedBy: before,
        );
        final call = app.container.read(
          FutureProvider((ref) => resolveVoiceCallEligibility(ref)).future,
        );
        await pumpEventQueue();
        check(before.model.now(app.container)).isNull();
        chooseModelByHand(app.container, usual);
        check(
          captureChatSendOwner(app.container).model.now(app.container),
        ).identicalTo(usual);
        await pumpEventQueue();
        check(
          before.model.now(app.container),
          because: 'who waited goes on with it, before the storage answers',
        ).identicalTo(usual);
        check((await call).model).identicalTo(usual);
        held.complete();
        await sending;
        check(service.asked).deepEquals(['cloud']);
        await Future.wait(holds);
        await settle();
        check(selected(app)).identicalTo(usual);
      });

      test('where the draft cannot be read, Send goes on, and a pick is stored '
          'once it can', () async {
        await written('When is it low?');
        final drafts = signedIn ? account : device;
        await drafts.customStatement(
          'ALTER TABLE composer_items RENAME TO away',
        );
        final service = _Services();
        final (:app, box: _) = await run(service.overrides);
        final usual = mint(app, 'cloud');
        app.discovery.list([usual, mint(app, 'local')]);
        await settle();
        final turn = captureChatSendOwner(app.container).model;
        await prepareChatTurnBackend(app.container, model: turn);
        check(turn.now(app.container)).isNotNull();

        await drafts.customStatement(
          'ALTER TABLE away RENAME TO composer_items',
        );
        chooseModelByHand(app.container, usual);
        await settle();
        app.container.dispose();
        final (app: next, box: _) = await run();
        final again = mint(next, 'cloud');
        next.discovery.list([again, mint(next, 'local')]);
        await settle();
        check(selected(next)).identicalTo(again);
      });

      // In the same run, and after the next start.
      for (final (how, meanwhile)
          in <(String, Future<void> Function(ModelsApp app, Model usual))>[
            (
              'back from a chat that goes on with another one',
              (app, usual) async {
                open(app, _chat.copyWith(model: usual.id));
                await settle();
                chooseModelByHand(app.container, usual);
                await settle();
                check(selected(app)).identicalTo(usual);
                startNewChat(app.container);
              },
            ),
            (
              'back by a New Chat that brings the usual one',
              (app, usual) async {
                open(app, _chat.copyWith(model: usual.id));
                await settle();
                startNewChat(
                  app.container,
                  modelForNewConversation: usual,
                  pickedFor: PickedFor.usual,
                );
              },
            ),
            (
              'after a call on another one',
              (app, usual) async {
                startNewChat(
                  app.container,
                  modelForNewConversation: usual,
                  pickedFor: PickedFor.chatAlone,
                );
                await settle();
                check(selected(app)).identicalTo(usual);
                check(waitingModel(app.container.read)).isNull();
                startNewChat(app.container);
              },
            ),
            (
              'though another one is made the default',
              (app, usual) => setDefault(app, usual.id),
            ),
          ]) {
        test('they are still for it $how', () async {
          final (app: first, box: typed) = await run();
          final usual = mint(first, 'cloud');
          final local = mint(first, 'local');
          first.discovery.list([usual, local]);
          await settle();
          chooseModelByHand(first.container, local);
          typed.replacePlainText('When is it low?');
          await settle();
          await meanwhile(first, usual);
          await settle();
          check(typed.text).equals('When is it low?');
          check(selected(first)).identicalTo(local);
          await prepareChatTurnBackend(first.container);
          check(selected(first)).identicalTo(local);
          first.container.dispose();

          final (:app, :box) = await run();
          final again = mint(app, 'local');
          app.discovery.list([mint(app, 'cloud'), again]);
          await settle();
          check(box.text).equals('When is it low?');
          check(selected(app)).identicalTo(again);
        });
      }

      // Whatever is shown by the time the connection has answered. Without an
      // account the words are not shown before.
      for (final (how, meanwhile) in <(String, void Function(ModelsApp app))>[
        if (signedIn) ...[
          (
            'another one is picked',
            (app) => chooseModelByHand(app.container, mint(app, 'cloud')),
          ),
          (
            'the wait is over',
            (app) => app.container.read(waitingModelProvider.notifier).picked(),
          ),
          (
            'the page of a folder is opened',
            (app) => app.container
                .read(pendingFolderIdProvider.notifier)
                .set('shore'),
          ),
        ],
      ]) {
        test(
          'sent while it is looked for, they go to it, though $how',
          () async {
            await written('When is it low?');
            final service = _Services();
            final (:app, box: _) = await run(service.overrides);
            await settle();
            check(selected(app)?.id).equals('account-default');
            final sending = durableSend(
              app.container,
              'When is it low?',
              null,
              askedBy: captureChatSendOwner(app.container),
            );
            await settle();
            meanwhile(app);
            await settle();
            app.discovery.list([mint(app, 'cloud'), mint(app, 'local')]);
            await sending;
            await settle();

            check(service.asked).deepEquals(['local']);
            await noneForTheServer();
          },
        );
      }

      if (signedIn) {
        test('the reason told is that of the model they were for, not of one '
            'picked meanwhile', () async {
          await written('When is it low?');
          final service = _Services();
          final (:app, box: _) = await run(service.overrides);
          await settle();
          final sending = durableSend(
            app.container,
            'When is it low?',
            null,
            askedBy: captureChatSendOwner(app.container),
          );
          final refusal = check(sending).throws<ChatBackendNotReadyException>(
            (it) => it
                .has((e) => e.reason, 'reason')
                .equals(ChatBackendNotReady.tailscaleNotConnected),
          );
          await settle();
          final other = mint(app, 'cloud');
          chooseModelByHand(app.container, other);
          app.discovery.list(
            [other],
            refused: const {'local': TailscaleRefusalReason.off},
          );
          await refusal;
          check(service.asked).isEmpty();
        });

        for (final late in [true, false]) {
          test('written in a folder that saves two models, they go to neither, '
              'though the folder answers ${late ? 'late' : 'first'}', () async {
            await account.foldersDao.replaceServerFolders([
              {
                'id': 'shore',
                'name': 'Shore',
                'created_at': 1,
                'updated_at': 2,
                'data': {
                  'model_ids': ['account-default', 'tern'],
                },
              },
            ]);
            final (app: first, box: typed) = await run();
            final local = mint(first, 'local');
            first.discovery.list([local]);
            first.container.read(pendingFolderIdProvider.notifier).set('shore');
            await settle();
            chooseModelByHand(first.container, local);
            typed.replacePlainText('When is it low?');
            await settle();
            first.container.dispose();

            final service = _Services();
            final (:app, :box) = await run(service.overrides, const [
              Model(id: 'tern', name: 'Tern'),
            ]);
            final again = mint(app, 'local');
            app.discovery.list([again]);
            await settle();
            // It is the one selected as the folder's page opens.
            chooseModelByHand(app.container, again);
            check(
              app.container.read(modelsProvider).value!.map((m) => m.id),
            ).contains('tern');
            final answer = Completer<void>();
            holdFolders(answer.future);
            if (!late) answer.complete();
            // As the folder's page does.
            app.container.read(pendingFolderIdProvider.notifier).set('shore');
            final restored = restoreFolderDraftModel(app.container, 'shore');
            await settle();
            if (late) {
              check(waitingModel(app.container.read)?.id).equals(localId);
              answer.complete();
            }
            await restored;
            await settle();
            check(box.text).equals('When is it low?');

            // As the message box sends it.
            check(app.container.read(folderDraftComparisonModelsProvider))
                .isNull();
            await durableSend(app.container, box.text, null);
            check(service.asked).deepEquals(['local']);
            await noneForTheServer();
          });
        }
      }

      test('it is gone: the words stay, none is chosen, Send asks for one, and '
          'one that is picked counts', () async {
        await written('When is it low?');
        final (:app, :box) = await run();
        final usual = mint(app, 'cloud');
        app.discovery.list([usual]);
        await settle();
        check(selected(app)).isNull();
        check(box.text).equals('When is it low?');
        check(
          await takeModelForSend(
            app.container,
            captureChatSendOwner(app.container),
            stillSends: () => true,
          ),
        ).equals(ModelForSend.taken);
        await refused(app);
        await app.container.read(modelsProvider.notifier).refresh();
        await settle();
        check(selected(app)).isNull();

        chooseModelByHand(app.container, usual);
        await settle();
        await prepareChatTurnBackend(app.container);
        check(selected(app)).identicalTo(usual);
        check(box.text).equals('When is it low?');
      });

      test('they are still for it back from another chat, or on the page of a '
          'folder, whose own words are not', () async {
        final (:app, :box) = await run();
        final local = mint(app, 'local');
        app.discovery.list([mint(app, 'cloud'), local]);
        await settle();
        chooseModelByHand(app.container, local);
        box.replacePlainText('When is it low?');
        await settle();
        open(app, _chat);
        await settle();
        startNewChat(app.container);
        await settle();
        check(box.text).equals('When is it low?');
        check(selected(app)).identicalTo(local);

        app.container.read(pendingFolderIdProvider.notifier).set('shore');
        await settle();
        check(box.text).isEmpty();
        check(waitingModel(app.container.read)).isNull();
      });

      test('sent, the next new chat is on the usual one, also while that is on '
          'its way', () async {
        final (:app, :box) = await run();
        final local = mint(app, 'local');
        app.discovery.list([mint(app, 'cloud'), local]);
        await settle();
        chooseModelByHand(app.container, local);
        // As the app's own box stores it.
        box.replacePlainText('{"v":1,"text":"When is it low?"}');
        await settle();
        app.container
            .read(sentMessagesProvider)
            .keep(
              app.container.read(composerDraftContextProvider),
              'When is it low?',
              model: storedModel(app.container.read, local),
            );
        startNewChat(app.container);
        await settle();
        check(waitingModel(app.container.read)).isNull();
      });

      test(
        'a message that never got there comes back for the one it was sent to',
        () async {
          // Its connection is never read to the end, and the app ends.
          final (app: first, box: typed) = await run([
            directConnectionProfilesProvider.overrideWith(_Unread.new),
          ]);
          final local = mint(first, 'local');
          first.discovery.list([mint(first, 'cloud'), local]);
          await settle();
          chooseModelByHand(first.container, local);
          typed.replacePlainText('{"v":1,"text":"When is it low?"}');
          await settle();
          final drafts = signedIn ? account : device;
          Stream<bool> kept() => drafts
              .select(drafts.composerDrafts)
              .watch()
              .map((rows) => rows.any((row) => row.scope.contains(':sent:')));
          final sending = kept().firstWhere((there) => there);
          durableSend(first.container, 'When is it low?', null).ignore();
          await sending;
          // The message box let go of it: nothing else has the words.
          typed.replacePlainText('');
          await settle();
          check(await kept().first).isTrue();
          first.container.dispose();

          final (:app, :box) = await run();
          final again = mint(app, 'local');
          app.discovery.list([mint(app, 'cloud'), again]);
          await settle();
          check(box.text).contains('When is it low?');
          check(selected(app)).identicalTo(again);
        },
      );

      if (signedIn) {
        // Only the server can tell what became of a model its list leaves out.
        for (final hidden in [true, false]) {
          test(
            'one the list leaves out is ${hidden ? 'hidden: it is still for '
                      'these words' : 'gone: Send asks, and does not wait'}',
            () async {
              const tern = Model(id: 'tern', name: 'Tern');
              final (app: first, box: typed) = await run();
              first.discovery.list(const []);
              await settle();
              chooseModelByHand(first.container, tern);
              typed.replacePlainText('When is it low?');
              await settle();
              first.container.dispose();

              final (:app, :box) = await run();
              hide(hidden ? [tern] : const []);
              app.discovery.list(const []);
              await settle();
              check(box.text).equals('When is it low?');
              check(selected(app)?.id).equals(hidden ? 'tern' : null);
              hidden
                  ? await prepareChatTurnBackend(app.container)
                  : await refused(app);
            },
          );
        }
      }

      test(
        'nobody picked one: the usual one, whatever it is by then',
        () async {
          final (app: first, box: typed) = await run();
          first.discovery.list([mint(first, 'cloud')]);
          await settle();
          typed.replacePlainText('When is it low?');
          await settle();
          first.container.dispose();
          final database = signedIn ? account : device;
          check(await database.composerItemsDao.everyPayload()).isEmpty();
        },
      );

      test('emptied, the next words are for the usual one', () async {
        await written('When is it low?');
        final (app: second, box: emptied) = await run();
        second.discovery.list([mint(second, 'cloud'), mint(second, 'local')]);
        await settle();
        emptied.replacePlainText('');
        await settle();
        startNewChat(second.container);
        await settle();
        emptied.replacePlainText('And high?');
        await settle();
        second.container.dispose();
        final (:app, :box) = await run();
        app.discovery.list([mint(app, 'cloud'), mint(app, 'local')]);
        await settle();
        check(box.text).equals('And high?');
        // Without an account New Chat goes on with the one used last.
        check(selected(app)?.id == localId).equals(!signedIn);
      });
    });
  }
}
