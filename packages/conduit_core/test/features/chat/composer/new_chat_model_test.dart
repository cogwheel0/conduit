import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/draft_model.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/draft_input.dart';
import '../providers/lost_direct_model_test.dart'
    show ModelsApp, hide, localId, mint, open, refused, selected, start;

final _chat = withChatStorageProvenance(
  Conversation(
    id: 'saved',
    title: 'Kites',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.directLocal,
);

/// What somebody wrote in New Chat goes to the model they picked for it, also
/// after the app was started again; never to the usual one by itself.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase account;
  late AppDatabase device;
  setUp(() {
    account = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    addTearDown(account.close);
    addTearDown(device.close);
  });

  for (final signedIn in [true, false]) {
    /// The app starts, and shows New Chat with its message box.
    Future<({ModelsApp app, DraftInput box})> run() async {
      final app = await start(
        signedIn: signedIn,
        database: account,
        accountStorage: signedIn,
        overrides: [
          directLocalDatabaseProvider.overrideWithValue(device),
        ],
      );
      final box = DraftInput();
      final boxes = app.container.read(messageBoxesProvider);
      final binding = ComposerDraftBinding(
        box,
        onFailure: (_, _) {},
        boxes: boxes,
      );
      addTearDown(binding.dispose);
      app.container
        ..listen(newChatModelProvider, (_, _) {})
        ..listen(
          composerDraftContextProvider,
          (_, context) => binding.bind(context),
          fireImmediately: true,
        );
      return (app: app, box: box);
    }

    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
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
        test('no account: what is written on ${profile.name}, the one used last, '
            'comes back on it', () async {
          Model listed(ModelsApp app) => app.registry
              .replaceProfileModels(profile, [DirectRemoteModel(id: 'sample')])
              .single;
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
        });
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

      test('a message that never got there comes back for the one it was sent to',
          () async {
        final (app: first, box: typed) = await run();
        final local = mint(first, 'local');
        first.discovery.list([mint(first, 'cloud'), local]);
        await settle();
        chooseModelByHand(first.container, local);
        typed.replacePlainText('{"v":1,"text":"When is it low?"}');
        await settle();
        // Its connection never answers, and the app ends.
        durableSend(first.container, 'When is it low?', null).ignore();
        await settle();
        first.container.dispose();

        final (:app, :box) = await run();
        final again = mint(app, 'local');
        app.discovery.list([mint(app, 'cloud'), again]);
        await settle();
        check(box.text).contains('When is it low?');
        check(selected(app)).identicalTo(again);
      });

      if (signedIn) {
        // Only the server can tell what became of a model its list leaves out.
        for (final hidden in [true, false]) {
          test('one the list leaves out is ${hidden ? 'hidden: it is still for '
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
          });
        }
      }

      test('nobody picked one: the usual one, whatever it is by then',
          () async {
        final (app: first, box: typed) = await run();
        first.discovery.list([mint(first, 'cloud')]);
        await settle();
        typed.replacePlainText('When is it low?');
        await settle();
        first.container.dispose();
        final database = signedIn ? account : device;
        check(await database.composerItemsDao.everyPayload()).isEmpty();
      });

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
