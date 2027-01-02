import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/draft_model.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/voice/voice_session.dart' show VoiceCallRefusal;
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

import 'lost_direct_model_test.dart' show localId;
import '../../../support/on_fake_time.dart';

part 'folder_chat_defaults_fakes.dart';
part 'folder_first_message_cases.dart';

void main() {
  late AppDatabase db;
  late Completer<List<Model>> modelsGate;
  late _Storage storage;
  late _ServerApi api;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    modelsGate = Completer<List<Model>>();
    storage = _Storage();
    api = _ServerApi();
    PreferencesStore.debugReset();
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    // The user's own default, which the real default resolution applies when a
    // draft has no usable saved model.
    return SettingsService.setDefaultModel(_fallback.id);
  });

  tearDown(() async {
    await db.close();
    PreferencesStore.debugReset();
  });

  /// A signed-in account with a folder list read from the real database, a
  /// draft inside folder `f-1`, and a model list that arrives when
  /// [modelsGate] is completed.
  Future<ProviderContainer> draftIn({
    List<Object?>? saved,
    Conversation? active,
    String pendingFolder = 'f-1',
    bool lean = false,
    Future<Model?>? defaultModel,
    AppSettings settings = const AppSettings(),
  }) async {
    await db.foldersDao.replaceServerFolders([
      _folder('f-1', modelIds: saved, lean: lean),
      _folder('f-2', modelIds: ['m-a']),
    ]);
    final c = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWith((ref) => ref.watch(_tokenProvider)),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epochProvider),
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_Selected.new),
        activeConversationProvider.overrideWith(() => _Active(active)),
        modelsProvider.overrideWith(() => _GatedModels(modelsGate)),
        optimizedStorageServiceProvider.overrideWithValue(storage),
        appSettingsProvider.overrideWithValue(settings),
        isAuthLoadingProvider2.overrideWithValue(false),
        settledActiveAccountIdProvider.overrideWith(_Account.new),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        if (defaultModel != null)
          defaultModelProvider.overrideWith((ref) => defaultModel),
      ],
    );
    addTearDown(c.dispose);
    c.read(pendingFolderIdProvider.notifier).set(pendingFolder);
    return c;
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  group('a new draft inside a folder', () {
    test('starts on the first saved model the server still offers', () async {
      final c = await draftIn(saved: ['retired', 'm-b', 'm-a']);

      final started = restoreFolderDraftModel(c, 'f-1');
      modelsGate.complete([_previous, _modelA, _modelB]);
      await started;

      check(c.read(selectedModelProvider)).identicalTo(_modelB);
      check(c.read(isManualModelSelectionProvider)).isFalse();
      // The draft stays in the folder, which is what lets the server apply the
      // project's knowledge and system prompt to the chat.
      check(c.read(pendingFolderIdProvider)).equals('f-1');
      check(c.read(folderDraftModelNoticeProvider)).isNull();
    });

    test('a lean folder list after a save keeps the saved models', () async {
      final c = await draftIn(saved: ['m-b']);
      await c.read(foldersProvider.future);

      // The server's list has no project data, whatever was saved; the server
      // cannot be reached for the folder itself here.
      await db.foldersDao.replaceServerFolders([
        _folder('f-1', lean: true),
        _folder('f-2', lean: true),
      ]);
      await settle();

      final started = restoreFolderDraftModel(c, 'f-1');
      modelsGate.complete(_offered);
      await started;

      check(c.read(selectedModelProvider)).identicalTo(_modelB);
    });

    test('a folder listed without project data starts on what the folder '
        'itself has saved', () async {
      final c = await draftIn(lean: true);
      api.answers['f-1'] = _detail('f-1', modelIds: ['retired', 'm-b', 'm-a']);

      final started = restoreFolderDraftModel(c, 'f-1');
      modelsGate.complete(_offered);
      await started;

      check(c.read(selectedModelProvider)).identicalTo(_modelB);
      check(c.read(folderDraftModelNoticeProvider)).isNull();
    });

    test(
      'defaults changed in another client replace the cached ones',
      () async {
        final c = await draftIn(saved: ['m-a']);
        api.answers['f-1'] = _detail('f-1', modelIds: ['m-b']);

        final started = restoreFolderDraftModel(c, 'f-1');
        modelsGate.complete(_offered);
        await started;

        check(c.read(selectedModelProvider)).identicalTo(_modelB);
      },
    );

    for (final (name, answer) in <(String, Map<String, dynamic>)>[
      ('an emptied model list', _detail('f-1')),
      ('no project data at all', {..._detail('f-1'), 'data': null}),
    ]) {
      test('defaults cleared in another client ($name) leave the user '
          'default', () async {
        final c = await draftIn(saved: ['m-b']);
        api.answers['f-1'] = answer;

        final started = restoreFolderDraftModel(c, 'f-1');
        modelsGate.complete(_offered);
        await started;

        check(c.read(selectedModelProvider)).identicalTo(_fallback);
        check(c.read(folderDraftModelNoticeProvider)).isNull();
      });
    }

    for (final saved in [
      null,
      ['retired'],
    ]) {
      test(
        "takes the user default after a chat on another service's model, "
        "${saved == null ? 'with no saved model' : 'once none is offered'}",
        () async {
          final c = await draftIn(saved: saved);
          c.read(selectedModelProvider.notifier).set(hermesSyntheticModel());

          final started = restoreFolderDraftModel(c, 'f-1');
          await settle();
          modelsGate.complete([..._offered, hermesSyntheticModel()]);
          await started;

          check(c.read(selectedModelProvider)).identicalTo(_fallback);
        },
      );
    }

    test('never picks a hidden or a Hermes model from a saved list', () async {
      final hermes = hermesSyntheticModel();
      const hidden = Model(
        id: 'hidden-model',
        name: 'Hidden',
        metadata: {'hidden': true},
      );
      final c = await draftIn(saved: [hermes.id, hidden.id, 'm-a']);

      final started = restoreFolderDraftModel(c, 'f-1');
      modelsGate.complete([hermes, hidden, _modelA]);
      await started;

      check(c.read(selectedModelProvider)).identicalTo(_modelA);
    });

    test('uses the user default and says so when no saved model is offered', () async {
      final c = await draftIn(saved: ['retired-1', 'retired-2']);

      final started = restoreFolderDraftModel(c, 'f-1');
      modelsGate.complete(_offered);
      await started;

      check(c.read(selectedModelProvider)).identicalTo(_fallback);
      check(c.read(folderDraftModelNoticeProvider)).equals('f-1');
      // Reading the saved list is not editing it: the slots are still there for
      // when a model comes back.
      final folders = await c.read(foldersProvider.future);
      check(folders.firstWhere((folder) => folder.id == 'f-1').projectModelIds)
          .deepEquals(['retired-1', 'retired-2']);
    });

    test('claims nothing is missing when no model list is available', () async {
      final c = await draftIn(saved: ['m-a']);

      final started = restoreFolderDraftModel(c, 'f-1');
      await settle();
      modelsGate.completeError(StateError('models unavailable'));
      await started;

      // Nor is the chat before's taken for it.
      check(c.read(selectedModelProvider)).isNull();
      check(c.read(folderDraftModelNoticeProvider)).isNull();
    });

    test("a send that does not wait for the default takes the folder's saved "
        'model, else has the default asked for', () async {
      for (final (saved, takes) in [
        (['retired', 'm-b'], _modelB),
        (['retired'], _fallback),
        (null, _fallback),
      ]) {
        modelsGate = Completer<List<Model>>();
        final c = await draftIn(saved: saved);
        final started = restoreFolderDraftModel(c, 'f-1', awaitDefault: false);
        modelsGate.complete(_offered);
        await started;
        if (takes == _fallback) {
          check(because: '$saved', c.read(defaultModelProvider)).has(
            (answer) => answer.isLoading,
            'is asked for',
          ).isTrue();
          await c.read(defaultModelProvider.future);
        }

        check(because: '$saved', c.read(selectedModelProvider))
            .identicalTo(takes);
        check(because: '$saved', c.read(folderDraftModelNoticeProvider))
            .equals(saved != null && takes == _fallback ? 'f-1' : null);
      }
    });

    test(
      'a folder without saved models leaves the user default alone',
      () async {
        final c = await draftIn();

        final started = restoreFolderDraftModel(c, 'f-1');
        modelsGate.complete(_offered);
        await started;

        check(c.read(selectedModelProvider)).identicalTo(_fallback);
        check(c.read(folderDraftModelNoticeProvider)).isNull();
      },
    );
  });

  group('a folder that saves models to compare', () {
    List<String>? comparing(ProviderContainer c) => c
        .read(folderDraftComparisonModelsProvider)
        ?.map((model) => model.id)
        .toList();

    Future<ProviderContainer> restored(
      List<Object?> saved, {
      List<Model> offered = _offered,
    }) async {
      final c = await draftIn(saved: saved);
      final started = restoreFolderDraftModel(c, 'f-1');
      modelsGate.complete(offered);
      await started;
      return c;
    }

    test('two saved models start the draft comparing them, in slot order, '
        'with Advanced off', () async {
      final c = await restored(['m-b', 'm-a']);

      check(c.read(appSettingsProvider).advancedFeaturesEnabled).isFalse();
      check(c.read(selectedModelProvider)).identicalTo(_modelB);
      check(comparing(c)).isNotNull().deepEquals(['m-b', 'm-a']);
      check(c.read(folderDraftModelNoticeProvider)).isNull();
      check(c.read(folderDraftComparisonNoticeProvider)).isNull();
      check(c.read(pendingFolderIdProvider)).equals('f-1');

      // A separate window's new folder draft does not inherit the model or
      // the temporary switch of the chat open in this container.
      c.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
      c.read(temporaryChatEnabledProvider.notifier).set(true);
      final draft = await resolveFolderDefaultModels(c, 'f-1');
      check(draft.usable.map((m) => m.id)).deepEquals(['m-b', 'm-a']);
      check(draft.compare).isTrue();
      check(draft.comparisonFallback).isFalse();
      check(c.read(temporaryChatEnabledProvider)).isTrue();
      check(c.read(selectedModelProvider)?.id)
          .equals(hermesSyntheticModel().id);
    });

    test('the same model saved twice is two slots', () async {
      final c = await restored(['m-a', 'm-a']);

      check(comparing(c)).isNotNull().deepEquals(['m-a', 'm-a']);
      check((await resolveFolderDefaultModels(c, 'f-1')).compare).isTrue();
    });

    // Anything but exactly two usable slots cannot be one comparison. The draft
    // keeps the first usable model and says so, and the saved list is not edited.
    for (final (name, saved, usable, expectedComparing) in <
      (String, List<Object?>, List<Model>, List<String>?)
    >[
      ('three usable slots', ['m-a', 'm-b', 'fallback'], _offered, null),
      ('one slot gone', ['m-a', 'retired'], _offered, null),
      ('a Hermes slot', [hermesSyntheticModel().id, 'm-a'], [
        hermesSyntheticModel(),
        _modelA,
      ], null),
      // Two still make a comparison; the one that is gone is still explained.
      ('two usable slots and one gone', ['m-a', 'retired', 'm-b'], _offered, [
        'm-a',
        'm-b',
      ]),
    ]) {
      test('$name keeps the first usable model and says the saved models '
          'were not all used', () async {
        final c = await restored(saved, offered: usable);

        check(c.read(selectedModelProvider)).identicalTo(
          usable.firstWhere((model) => model.id == 'm-a'),
        );
        if (expectedComparing == null) {
          check(comparing(c)).isNull();
        } else {
          check(comparing(c)).isNotNull().deepEquals(expectedComparing);
        }
        check(c.read(folderDraftComparisonNoticeProvider)).equals('f-1');
        final draft = await resolveFolderDefaultModels(c, 'f-1');
        check(draft.compare).equals(expectedComparing != null);
        check(draft.comparisonFallback).isTrue();
        final folders = await c.read(foldersProvider.future);
        check(folders.firstWhere((f) => f.id == 'f-1').projectModelIds)
            .deepEquals(saved);
      });
    }

    test('one saved model is no comparison and needs no notice', () async {
      final c = await restored(['m-a']);

      check(comparing(c)).isNull();
      check(c.read(folderDraftComparisonNoticeProvider)).isNull();
    });

    // The saved comparison belongs to the draft it was made for, so anything
    // that changes that draft ends it with nothing to clear.
    for (final (name, meanwhile) in <(String, void Function(ProviderContainer))>[
      ('another model is picked', (c) {
        c.read(selectedModelProvider.notifier).set(_fallback);
      }),
      ('a chat is opened', (c) {
        c
            .read(activeConversationProvider.notifier)
            .set(
              Conversation(
                id: 'opened',
                title: 'Opened',
                createdAt: DateTime.utc(2026, 7, 13),
                updatedAt: DateTime.utc(2026, 7, 13),
              ),
            );
      }),
      ("another folder's draft opens", (c) {
        c.read(pendingFolderIdProvider.notifier).set('f-2');
      }),
      ('a different account signs in', (c) {
        c.read(_epochProvider.notifier).rotate();
      }),
      ('the draft becomes a temporary chat', (c) {
        c.read(temporaryChatEnabledProvider.notifier).set(true);
      }),
    ]) {
      test('ends when $name', () async {
        final c = await restored(['m-a', 'm-b']);
        check(comparing(c)).isNotNull();

        meanwhile(c);

        check(comparing(c)).isNull();
      });
    }

    test('a new draft in the same folder starts from the models it saves now',
        () async {
      final c = await restored(['m-a', 'm-b']);
      check(comparing(c)).isNotNull();

      // Another client dropped the second slot; the next draft here asks again.
      api.answers['f-1'] = _detail('f-1', modelIds: ['m-a']);
      await restoreFolderDraftModel(c, 'f-1');

      check(comparing(c)).isNull();
      check(c.read(selectedModelProvider)).identicalTo(_modelA);
    });

    test('a later draft in another folder starts from its own models',
        () async {
      final c = await restored(['m-a', 'm-b']);
      check(comparing(c)).isNotNull();

      c.read(pendingFolderIdProvider.notifier).set('f-2');
      await restoreFolderDraftModel(c, 'f-2');

      // f-2 saves one model, so nothing of f-1's comparison is left.
      check(comparing(c)).isNull();
      check(c.read(selectedModelProvider)).identicalTo(_modelA);
    });

    for (final (name, meanwhile) in <(String, void Function(ProviderContainer))>[
      ('a model the person picked', (c) {
        chooseModelByHand(c, _fallback);
      }),
      ('a different account signing in', (c) {
        c.read(_epochProvider.notifier).rotate();
      }),
      ("another folder's draft", (c) {
        c.read(pendingFolderIdProvider.notifier).set('f-2');
      }),
    ]) {
      test('a restore that finishes after $name starts no comparison and '
          'says nothing', () async {
        final c = await draftIn(saved: ['m-a', 'm-b']);

        final started = restoreFolderDraftModel(c, 'f-1');
        await settle();
        meanwhile(c);
        modelsGate.complete(_offered);
        await started;
        await settle();

        check(c.read(folderDraftComparisonProvider)).isNull();
        check(comparing(c)).isNull();
        check(c.read(folderDraftComparisonNoticeProvider)).isNull();
      });
    }
  });

  group('a message with no model picked', () {
    Future<ProviderContainer> waiting(Future<Model?> defaultModel) async {
      modelsGate.complete(_offered);
      final c = await draftIn(defaultModel: defaultModel);
      await c.read(modelsProvider.future);
      c.read(selectedModelProvider.notifier).clear();
      return c;
    }

    for (final (what, answer, meanwhile, stands, says, selected) in [
      (
        'takes the default, which becomes the selection',
        _fallback,
        (ProviderContainer _) {},
        true,
        ModelForSend.taken,
        _fallback,
      ),
      (
        'takes the model picked while it waits for the default',
        _fallback,
        (ProviderContainer c) {
          c.read(isManualModelSelectionProvider.notifier).set(true);
          c.read(selectedModelProvider.notifier).set(_modelA);
        },
        true,
        ModelForSend.taken,
        _modelA,
      ),
      (
        'finds none without a default',
        null,
        (ProviderContainer _) {},
        true,
        ModelForSend.none,
        null,
      ),
      (
        'is overtaken by another account',
        _fallback,
        (ProviderContainer c) => c.read(_epochProvider.notifier).rotate(),
        true,
        ModelForSend.overtaken,
        null,
      ),
      (
        'is overtaken by another draft',
        _fallback,
        clearSelectedFiltersForConversationBoundary,
        true,
        ModelForSend.overtaken,
        null,
      ),
      (
        'selects nothing itself once its page takes it back',
        _fallback,
        (ProviderContainer _) {},
        false,
        ModelForSend.overtaken,
        null,
      ),
    ]) {
      test(what, () async {
        final answers = Completer<Model?>();
        final c = await waiting(answers.future);
        final taking = takeModelForSend(
          c,
          captureChatSendOwner(c),
          stillSends: () => stands,
        );
        await settle();
        meanwhile(c);
        answers.complete(answer);

        check(await taking).equals(says);
        check(c.read(selectedModelProvider)).equals(selected);
      });
    }
  });

  // The default is the real [defaultModelProvider], which selects its answer
  // itself.
  group('Send in a folder whose default is slow to come', () {
    /// What the folder page does on Send: the folder's own models, then the
    /// message's.
    Future<ModelForSend> send(
      ProviderContainer c,
      String folderId, {
      bool stands = true,
    }) async {
      final owner = captureChatSendOwner(c);
      await restoreFolderDraftModel(c, folderId, awaitDefault: false);
      return takeModelForSend(c, owner, stillSends: () => stands);
    }

    Future<ProviderContainer> draft() async {
      await SettingsService.setDefaultModel(null);
      modelsGate.complete(_offered);
      final c = await draftIn();
      await c.read(modelsProvider.future);
      c.read(selectedModelProvider.notifier).clear();
      return c;
    }

    test('pressed again, it waits for the answer already asked for', () async {
      api.answersOnce = true;
      final c = await draft();
      unawaited(restoreFolderDraftModel(c, 'f-1'));
      await api.defaultAsked.future;
      unawaited(send(c, 'f-1'));
      await settle();
      final again = send(c, 'f-1');
      await settle();
      api.defaultAnswer.complete(_modelB.id);

      check(await again).equals(ModelForSend.taken);
      check(c.read(selectedModelProvider)?.id).equals(_modelB.id);
      check(api.defaultAsks).equals(1);
    });

    for (final (what, folderBefore, ended) in [
      ("the last folder's lookup is still out", 'f-1', false),
      ("the last folder's lookup came to nothing", 'f-1', true),
      ("a deleted chat's lookup is still out", null, false),
    ]) {
      test('it asks anew where $what', () async {
        final c = await draft();
        // Deleting the open chat asks for the default of any new one.
        final before = folderBefore == null
            ? restoreDefaultModel(
                c,
                isCurrent: () => c.read(activeConversationProvider) == null,
              )
            : restoreFolderDraftModel(c, folderBefore);
        await api.defaultAsked.future;
        c.read(pendingFolderIdProvider.notifier).set('f-3');
        if (ended) {
          api.defaultAnswer.complete(_modelB.id);
          await before;
          check(c.read(selectedModelProvider)).isNull();
        }
        final sent = send(c, 'f-3');
        await settle();
        check(api.defaultAsks).equals(2);
        if (!ended) api.defaultAnswer.complete(_modelB.id);

        check(await sent).equals(ModelForSend.taken);
        check(c.read(selectedModelProvider)?.id).equals(_modelB.id);
      });
    }

    test('taken back, it leaves the draft on the default that opening the '
        'folder gives it', () async {
      final shown = <String?>[];
      for (final sends in [false, true]) {
        api = _ServerApi();
        modelsGate = Completer<List<Model>>();
        final c = await draft();
        final opening = restoreFolderDraftModel(c, 'f-1');
        await api.defaultAsked.future;
        final sent = sends ? send(c, 'f-1', stands: false) : null;
        await settle();
        api.defaultAnswer.complete(_modelB.id);
        await opening;
        if (sent != null) {
          check(await sent).equals(ModelForSend.overtaken);
        }
        shown.add(c.read(selectedModelProvider)?.id);
        check(c.read(isManualModelSelectionProvider)).isFalse();
      }
      check(shown).deepEquals([_modelB.id, _modelB.id]);
    });
  });

  // Each wait is an await of the restore where the draft can move on: reading
  // the saved models, asking for the server default, and the user default's own
  // resolution. The user default is the real [defaultModelProvider], so its
  // late application is what is being fenced, not a stand-in for it.
  group('nothing is applied to a draft that has moved on', () {
    final scenarios = <(String, void Function(ProviderContainer), Model?)>[
      (
        'a model the person picked',
        (c) {
          c.read(selectedModelProvider.notifier).set(_modelA);
          c.read(isManualModelSelectionProvider.notifier).set(true);
        },
        _modelA,
      ),
      (
        'a chat opened',
        (c) => c
            .read(activeConversationProvider.notifier)
            .set(
              Conversation(
                id: 'opened',
                title: 'Opened',
                createdAt: DateTime.utc(2026, 7, 13),
                updatedAt: DateTime.utc(2026, 7, 13),
              ),
            ),
        null,
      ),
      (
        "another folder's draft",
        (c) => c.read(pendingFolderIdProvider.notifier).set('f-2'),
        null,
      ),
      (
        'a different account signing in',
        (c) => c.read(_epochProvider.notifier).rotate(),
        null,
      ),
    ];

    for (final wait in _Wait.values) {
      for (final (name, meanwhile, expected) in scenarios) {
        test('$name while ${wait.label}', () async {
          final c = await draftIn(saved: wait.saved);
          if (wait == _Wait.serverDefault) {
            await SettingsService.setDefaultModel(null);
          }
          if (wait == _Wait.folderDetail) {
            api.answers['f-1'] = _detail('f-1', modelIds: ['m-b']);
            api.hold();
          }

          final started = restoreFolderDraftModel(c, 'f-1');
          if (wait == _Wait.serverDefault) {
            // Asked for once the models are there to check it against.
            modelsGate.complete(_offered);
            await api.defaultAsked.future;
          } else {
            await settle();
          }
          meanwhile(c);
          if (wait == _Wait.serverDefault) {
            api.defaultAnswer.complete(_fallback.id);
          }
          if (wait == _Wait.folderDetail) api.release();
          if (!modelsGate.isCompleted) modelsGate.complete(_offered);
          await started;
          await settle();

          check(c.read(selectedModelProvider)).identicalTo(expected);
          check(c.read(folderDraftModelNoticeProvider)).isNull();
        });
      }
    }

    fakeTimeTest('a host waits so long for a new list, then the one at hand '
        'says', () async {
      for (final (saved, found) in [
        (['m-new', 'm-b'], ['m-b']),
        (['m-new'], <String>[]),
      ]) {
        modelsGate = Completer()..complete(_offered);
        final c = await draftIn(saved: saved);
        await c.read(modelsProvider.future);
        (c.read(modelsProvider.notifier) as _GatedModels).gate = Completer();
        c.invalidate(modelsProvider);
        final draft = await resolveFolderDefaultModels(
          c,
          'f-1',
          patience: kFolderModelWait,
        );
        check([for (final model in draft.usable) model.id]).deepEquals(found);
        // Nobody knows yet that it is gone.
        check(draft.missing).isFalse();
      }
    });

    test('a host\'s lookup of the defaults answers none once another '
        'account signs in', () async {
      final c = await draftIn(saved: ['m-a']);

      final resolving = resolveFolderDefaultModels(c, 'f-1');
      c.read(_epochProvider.notifier).rotate();
      modelsGate.complete(_offered);
      final resolved = await resolving;

      check(resolved.usable).isEmpty();
      check(resolved.missing).isFalse();
      check(resolved.compare).isFalse();
      check(resolved.comparisonFallback).isFalse();
    });

    test('an existing chat is never given a folder default', () async {
      final c = await draftIn(
        active: Conversation(
          id: 'existing',
          title: 'Existing',
          createdAt: DateTime.utc(2026, 7, 13),
          updatedAt: DateTime.utc(2026, 7, 13),
          folderId: 'f-1',
        ),
      );

      final started = restoreFolderDraftModel(c, 'f-1');
      modelsGate.complete(_offered);
      await started;
      await settle();

      check(c.read(selectedModelProvider)).identicalTo(_previous);
      check(c.read(folderDraftModelNoticeProvider)).isNull();
    });
  });

  _firstMessageTests(
    () => api,
    ({required saved, required lean, required settings}) {
      modelsGate = Completer()..complete(_offered);
      return draftIn(saved: saved, lean: lean, settings: settings);
    },
  );

  group('the folder chosen for new chats', () {
    /// A new chat begun nowhere in particular, with `f-1` chosen.
    Future<ProviderContainer> newChat({List<Object?>? saved}) async {
      final c = await draftIn(saved: saved);
      await c.read(newChatFolderChoiceProvider.notifier).choose('f-1');
      await c.read(foldersProvider.future);
      c.read(pendingFolderIdProvider.notifier).clear();
      return c;
    }

    /// New Chat, on the usual model that it picks itself.
    void startUsual(ProviderContainer c) => startNewChat(
      c,
      modelForNewConversation: _fallback,
      pickedFor: PickedFor.usual,
    );

    /// One started for a call, on the call's model.
    void startCall(ProviderContainer c) => startNewChat(
      c,
      modelForNewConversation: _fallback,
      pickedFor: PickedFor.chatAlone,
    );

    test('takes New Chat, on the first model the folder saved', () async {
      final c = await newChat(saved: ['m-b', 'm-a']);
      modelsGate.complete(_offered);
      c.read(pendingFolderIdProvider.notifier).set('f-2');

      startNewChat(c);
      check(c.read(pendingFolderIdProvider)).equals('f-1');
      await settle();

      check(c.read(selectedModelProvider)).identicalTo(_modelB);
      check(c.read(isManualModelSelectionProvider)).isFalse();
      // Its page alone shows a comparison.
      check(c.read(folderDraftComparisonModelsProvider)).isNull();
    });

    test('gives a New Chat that picked its model the folder\'s, unless '
        'another was picked since, a call began, or the folder has none', () async {
      for (final (saved, since, takes) in <(List<Object?>?, _Since?, Model)>[
        (['retired', 'm-b'], null, _modelB),
        (['m-b'], (c) => chooseModelByHand(c, _modelA), _modelA),
        (['m-b'], startCall, _fallback),
        (null, null, _fallback),
      ]) {
        modelsGate = Completer()..complete(_offered);
        final c = await newChat(saved: saved);
        await c.read(modelsProvider.future);
        startUsual(c);
        check(c.read(pendingFolderIdProvider)).equals('f-1');
        final taking = takeNewChatFolderModel(c);
        since?.call(c);
        await taking;
        check(because: '$saved, $since', c.read(selectedModelProvider))
            .identicalTo(takes);
      }
    });

    test('gives it to a New Chat that picked its model from the list at hand, '
        'until the next list has one before it', () async {
      const added = Model(id: 'm-new', name: 'New');
      modelsGate = Completer()..complete(_offered);
      final c = await newChat(saved: ['m-new', 'm-b']);
      await c.read(modelsProvider.future);
      final next = (c.read(modelsProvider.notifier) as _GatedModels).gate =
          Completer();
      c.invalidate(modelsProvider);
      startUsual(c);
      final taking = takeNewChatFolderModel(c);
      await settle();
      check(c.read(selectedModelProvider)).identicalTo(_modelB);
      check(c.read(folderModelLookupProvider)).isNull();
      next.complete([..._offered, added]);
      await taking;
      check(c.read(selectedModelProvider)).identicalTo(added);
    });

    /// Starts New Chat in [c], whose folder is then asked for its model: one that
    /// picked its own first if it [picks], or any other.
    void start(ProviderContainer c, {required bool picks}) {
      if (picks) {
        startUsual(c);
        unawaited(takeNewChatFolderModel(c));
      } else {
        startNewChat(c);
      }
    }

    /// [newChat], whose folder names `m-b`, started like that.
    Future<ProviderContainer> asking({bool picks = false}) async {
      modelsGate = Completer();
      final c = await newChat(saved: ['m-b']);
      start(c, picks: picks);
      return c;
    }

    for (final picks in [true, false]) {
      final how = picks ? 'New Chat picked a model' : 'New Chat picked none';

      test('is waited for by a message and by a call, where $how', () async {
        final c = await asking(picks: picks);
        final shown = c.read(selectedModelProvider);
        final asked = TurnModel.chosenNow(c, null);
        check(asked.now(c)).identicalTo(shown);
        final turn = Future.value(
          asked.find(c, askedAs: captureChatMutationOwner(c, null)),
        );
        final call = c.read(_callProvider.future);
        await settle();
        modelsGate.complete(_offered);
        check(await turn).identicalTo(_modelB);
        check(asked.now(c)).identicalTo(_modelB);
        check((await call).model).identicalTo(_modelB);
      });

      test('gives way to the model shown after a while, to all that wait by '
          'then, where $how', () async {
        modelsGate = Completer();
        final c = await newChat(saved: ['m-b']);
        // Its one clock, which begins as the folder is asked.
        final clocks = <void Function()>[];
        runZoned(
          () => start(c, picks: picks),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, ring) {
              if (duration == kFolderModelWait) clocks.add(ring);
              return parent.createTimer(zone, duration, ring);
            },
          ),
        );
        final went = <Model?>[];
        final sends = [
          for (var i = 0; i < 2; i++)
            Future.value(chatTurnModel(c, null)).then(went.add),
        ];
        await settle();
        check(went).isEmpty();
        clocks.single();
        await Future.wait(sends);
        final shown = c.read(selectedModelProvider);
        check(went).deepEquals([shown, shown]);
      });

      test('lets a message go at once as a model is picked, where $how', () async {
        final c = await asking(picks: picks);
        final turn = Future.value(chatTurnModel(c, null));
        await settle();
        chooseModelByHand(c, _modelA);
        check(await turn).identicalTo(_modelA);
      });

      test('holds up nothing once a model is picked, where $how', () async {
        final c = await asking(picks: picks);
        chooseModelByHand(c, _modelA);
        check(chatTurnModel(c, null)).identicalTo(_modelA);
        modelsGate.complete(_offered);
        await settle();
        check(chatTurnModel(c, null)).identicalTo(_modelA);
      });
    }

    // The app sets its default by itself: that is nobody's pick.
    for (final defaultFirst in [true, false]) {
      test('is the new chat\'s at the start of the app, with the default there '
          '${defaultFirst ? 'before' : 'after'} the folder\'s answer', () async {
        await PreferencesStore.put(PreferenceKeys.newChatFolder, 'f-1');
        modelsGate = Completer()..complete(_offered);
        final c = await draftIn(lean: true);
        api.answers['f-1'] = _detail('f-1', modelIds: ['m-b']);
        api.hold();
        c.read(pendingFolderIdProvider.notifier).clear();
        c.read(selectedModelProvider.notifier).clear();
        c.listen(chatMessagesProvider, (_, _) {});
        await c.read(foldersProvider.future);
        await settle();
        Future<void> byDefault() async {
          await c.read(defaultModelProvider.future);
          await settle();
        }

        if (defaultFirst) {
          await byDefault();
          // Not shown: words written under it would keep the folder's away.
          check(c.read(selectedModelProvider)).isNull();
        }
        final turn = Future.value(chatTurnModel(c, null));
        await settle();
        api.release();
        check(await turn).identicalTo(_modelB);
        await settle();
        if (!defaultFirst) await byDefault();
        check(c.read(selectedModelProvider)).identicalTo(_modelB);
      });
    }

    // Each comes in its own time.
    for (final (order, start) in <(String, _Start)>[
      (
        'the folder and the default are there before the chat is on show',
        (c, showChat) async {
          await c.read(foldersProvider.future);
          await c.read(defaultModelProvider.future);
          await settle();
          showChat();
        },
      ),
      (
        'the folder is there before the sign-in',
        (c, showChat) async {
          c.read(_tokenProvider.notifier).settle(null);
          showChat();
          await c.read(foldersProvider.future);
          await settle();
          c.read(_tokenProvider.notifier).settle('token');
          await c.read(defaultModelProvider.future);
        },
      ),
      (
        'the session is another one while the folder is asked',
        (c, showChat) async {
          showChat();
          await c.read(foldersProvider.future);
          api.hold();
          await settle();
          c.read(_epochProvider.notifier).rotate();
          await settle();
          api.release();
          await c.read(defaultModelProvider.future);
        },
      ),
    ]) {
      test('is the new chat\'s at the start of the app where $order', () async {
        await PreferencesStore.put(PreferenceKeys.newChatFolder, 'f-1');
        modelsGate = Completer()..complete(_offered);
        final c = await draftIn(lean: true);
        api.answers['f-1'] = _detail('f-1', modelIds: ['m-b']);
        c.read(pendingFolderIdProvider.notifier).clear();
        c.read(selectedModelProvider.notifier).clear();
        await start(c, () => c.listen(chatMessagesProvider, (_, _) {}));
        await settle();
        check(c.read(pendingFolderIdProvider)).equals('f-1');
        check(c.read(selectedModelProvider)).identicalTo(_modelB);
        check((await Future.value(chatTurnModel(c, null)))?.id)
            .equals(_modelB.id);
      });
    }

    test('is waited for at the start of the app by a message sent before the '
        'sign-in has said who it is', () async {
      await PreferencesStore.put(PreferenceKeys.newChatFolder, 'f-1');
      modelsGate = Completer()..complete(_offered);
      final c = await draftIn(lean: true);
      api
        ..answers['f-1'] = _detail('f-1', modelIds: ['m-b'])
        ..hold();
      c.read(pendingFolderIdProvider.notifier).clear();
      c.read(selectedModelProvider.notifier).clear();
      c.listen(chatMessagesProvider, (_, _) {});
      await c.read(foldersProvider.future);
      await c.read(defaultModelProvider.future);
      await settle();
      final turn = captureChatSendOwner(c).model;
      final found = <String?>[];
      unawaited(() async {
        for (
          var coming = folderModelToCome(c.read);
          coming != null;
          coming = folderModelToCome(c.read)
        ) {
          await coming();
          found.add(turn.now(c)?.id);
        }
      }());
      c.read(_epochProvider.notifier).rotate();
      await settle();
      check(chatModelNow(c.read, null)).isA<FindingModel>();
      api.release();
      await settle();
      // It goes on waiting for the answer that the session it is now gets.
      check(found).deepEquals([_fallback.id, _modelB.id]);
      check(turn.now(c)?.id).equals(_modelB.id);
    });

    test('is found for the new chat though the page that asked is gone',
        () async {
      modelsGate = Completer();
      final c = await newChat(saved: ['m-b']);
      final page = Provider.autoDispose<void>(
        (ref) => unawaited(
          Future(() => restoreFolderDraftModel(ref, 'f-1')),
        ),
      );
      final shown = c.listen(page, (_, _) {});
      await settle();
      shown.close();
      await settle();
      final turn = Future.value(chatTurnModel(c, null));
      await settle();
      modelsGate.complete(_offered);
      check(await turn).identicalTo(_modelB);
    });

    test('holds up no other chat session', () async {
      final c = await asking();
      check(folderModelToCome(c.read)).isNotNull();
      final scope = ChatSessionScope.open(c);
      addTearDown(scope.dispose);
      check(folderModelToCome(scope.container.read)).isNull();
      check(folderModelToCome(c.read)).isNotNull();
    });

    test('gives way to the model that the words there are for', () async {
      final c = await asking();
      final turn = Future.value(chatTurnModel(c, null));
      final call = c.read(_callProvider.future);
      await settle();
      c
          .read(waitingModelProvider.notifier)
          .wait(storedModel(c.read, _modelA));
      check(folderModelToCome(c.read)).isNull();
      modelsGate.complete(_offered);
      await turn;
      await call;
      await settle();
      check(c.read(selectedModelProvider)).not((it) => it.identicalTo(_modelB));
      check(await Future.value(chatTurnModel(c, null)))
          .isNotNull()
          .has((model) => model.id, 'id')
          .equals(_modelA.id);
    });

    for (final own in [true, false]) {
      test('is ${own ? 'not ' : ''}taken where the draft there, still being read, '
          'then says ${own ? 'a model of its own' : 'none'}', () async {
        modelsGate.complete(_offered);
        final c = await newChat(saved: ['m-b']);
        await c.read(modelsProvider.future);
        final place = c.read(composerDraftContextProvider);
        final store = place.store!;
        await store.save(place.scope, place.chatId, 'High tide at noon');
        if (own) {
          await store.saveModel(
            place.scope,
            place.chatId,
            storedModel(c.read, _modelA),
          );
        }
        final held = Completer<void>();
        final hold = db.transaction(() => held.future);
        c.listen(newChatModelProvider, (_, _) {});
        c.listen(chatMessagesProvider, (_, _) {});
        start(c, picks: true);
        await pumpEventQueue();
        check(draftsModel(c.read).isAsked).isTrue();
        check(folderModelToCome(c.read)).isNotNull();
        final owner = captureChatSendOwner(c);
        final turn = Future.value(chatTurnModel(c, null));
        final call = c.read(_callProvider.future);
        await settle();

        held.complete();
        await hold;
        await settle();
        final takes = own ? _modelA : _modelB;
        check((await turn)?.id).equals(takes.id);
        check((await call).model?.id).equals(takes.id);
        await prepareChatTurnBackend(c, model: owner.model);
        check(owner.model.now(c)?.id).equals(takes.id);
      });
    }

    test('is not waited for where the words there have a model of their own '
        'already', () async {
      modelsGate = Completer();
      final c = await newChat(saved: ['m-b']);
      startNewChat(c);
      c
          .read(waitingModelProvider.notifier)
          .wait(storedModel(c.read, _modelA));
      final asked = restoreFolderDraftModel(c, 'f-1');
      check(folderModelToCome(c.read)).isNull();
      modelsGate.complete(_offered);
      await asked;
      check((await c.read(_callProvider.future)).model?.id).equals(_modelA.id);
    });

    test('gives way to the draft\'s own for a call, too, which goes to no other '
        'while that one is looked for', () async {
      Future<ProviderContainer> written(Model own) async {
        modelsGate = Completer();
        final c = await newChat();
        startNewChat(c);
        c.read(waitingModelProvider.notifier).wait(storedModel(c.read, own));
        return c;
      }

      final c = await written(_modelA);
      VoiceCallEligibility? found;
      final call = c.read(_callProvider.future).then((it) => found = it);
      await settle();
      check(found).isNull();
      modelsGate.complete(_offered);
      check((await call).model?.id).equals(_modelA.id);

      // Its time is up.
      check((await (await written(_modelA)).read(_hastyCall.future)).refusal)
          .equals(VoiceCallRefusal.modelsUnread);

      // Its list could not be read; read, and without it.
      _GatedModels.fromServer = true;
      addTearDown(() => _GatedModels.fromServer = false);
      for (final (list, told) in [
        (null, VoiceCallRefusal.modelsUnread),
        (const [_modelB], VoiceCallRefusal.modelRequired),
      ]) {
        api.offers = list ?? _offered;
        final c = await written(_modelA);
        final call = c.read(_callProvider.future);
        await settle();
        list == null
            ? modelsGate.completeError(StateError('models unavailable'))
            : modelsGate.complete(list);
        check((await call).refusal).equals(told);
      }
      api.offers = _offered;

      // The words there are for another one before the first is found, or gone.
      for (final list in [
        _offered,
        const [_modelB],
      ]) {
        api.offers = list;
        final c = await written(_modelA);
        final call = c.read(_callProvider.future);
        await settle();
        c
            .read(waitingModelProvider.notifier)
            .wait(storedModel(c.read, _modelB));
        modelsGate.complete(list);
        check((await call).model?.id).equals(_modelB.id);
      }
      api.offers = _offered;

      final gone = await written(Model(id: localId, name: 'Local'));
      modelsGate.complete(_offered);
      check((await gone.read(_callProvider.future)).refusal)
          .equals(VoiceCallRefusal.directUnavailable);
    });

    test('waits for no list that is just read again', () async {
      modelsGate = Completer()..complete(_offered);
      final c = await newChat(saved: ['m-b']);
      await c.read(modelsProvider.future);
      (c.read(modelsProvider.notifier) as _GatedModels).gate = Completer();
      c.invalidate(modelsProvider);
      check(c.read(modelsProvider).isLoading).isTrue();
      startNewChat(c);
      check(await Future.value(chatTurnModel(c, null))).identicalTo(_modelB);
    });

    test('that only the folder itself says is taken from the list at hand, '
        'though one before it is not there, until the next list has that',
        () async {
      modelsGate = Completer()..complete(_offered);
      for (final sends in [true, false]) {
        final c = await draftIn(lean: true);
        api.answers['f-1'] = _detail('f-1', modelIds: ['m-new', 'm-b']);
        await c.read(foldersProvider.future);
        await c.read(modelsProvider.future);
        final next = (c.read(modelsProvider.notifier) as _GatedModels).gate =
            Completer();
        c.invalidate(modelsProvider);
        final started = restoreFolderDraftModel(c, 'f-1');
        if (sends) {
          final owner = captureChatSendOwner(c);
          check(await takeModelForSend(c, owner, stillSends: () => true))
              .equals(ModelForSend.taken);
          check(owner.model.now(c)).identicalTo(_modelB);
        } else {
          await settle();
          check(c.read(selectedModelProvider)).identicalTo(_modelB);
        }
        const added = Model(id: 'm-new', name: 'New');
        next.complete([..._offered, added]);
        await started;
        if (!sends) check(c.read(selectedModelProvider)).identicalTo(added);
      }
    });

    for (final shown in [true, false]) {
      test('is taken by a message sent while ${shown ? 'another' : 'no'} model '
          'is shown', () async {
        final c = await newChat(saved: ['m-b']);
        startNewChat(c);
        if (!shown) c.read(selectedModelProvider.notifier).clear();
        final owner = captureChatSendOwner(c);
        final taking = takeModelForSend(c, owner, stillSends: () => true);
        await settle();
        modelsGate.complete(_offered);
        check(await taking).equals(ModelForSend.taken);
        check(owner.model.now(c)).identicalTo(_modelB);
      });
    }

    test('changes under a New Chat that picked its model, which then takes the '
        "model of the folder it goes in now, unless it was the user's pick or a "
        "call's", () async {
      for (final (saved, picked, takes) in [
        (['m-b'], null, _modelA),
        (['m-b'], _modelB, _modelB),
        (null, null, _modelA),
        (null, _fallback, _fallback),
      ]) {
        modelsGate = Completer()..complete(_offered);
        final c = await newChat(saved: saved);
        c.listen(chatMessagesProvider, (_, _) {});
        startUsual(c);
        await takeNewChatFolderModel(c);
        check(c.read(selectedModelProvider))
            .identicalTo(saved == null ? _fallback : _modelB);
        if (identical(picked, _fallback)) startCall(c);
        if (identical(picked, _modelB)) chooseModelByHand(c, _modelB);

        await c.read(newChatFolderChoiceProvider.notifier).choose('f-2');
        await settle();
        check(because: '$saved, $picked', c.read(selectedModelProvider))
            .identicalTo(takes);
      }
    });

    test('takes the new chat of a shared text, which is in the message box of '
        'New Chat, on the folder\'s model', () async {
      final c = await newChat(saved: ['m-b']);
      modelsGate.complete(_offered);
      final typed = c.read(composerDraftContextProvider).scope;
      c.read(pendingFolderIdProvider.notifier).set('f-2');

      final result = await c
          .read(shareImportProvider)
          .process(
            const IncomingShare(id: 'share-1', text: 'High tide at noon'),
            attachmentsAvailable: () => true,
            uploads: () => throw StateError('No files.'),
          );
      await settle();

      check(result).equals(SharedPayloadProcessResult.processed);
      check(c.read(prefilledInputTextProvider)).equals('High tide at noon');
      check(c.read(pendingFolderIdProvider)).equals('f-1');
      check(c.read(composerDraftContextProvider).scope).equals(typed);
      check(c.read(selectedModelProvider)).identicalTo(_modelB);
    });

    test('takes the chat shown at launch once the folders are read, on the '
        "folder's model unless one was picked", () async {
      await PreferencesStore.put(PreferenceKeys.newChatFolder, 'f-1');
      for (final picked in [false, true]) {
        modelsGate = Completer()..complete(_offered);
        final c = await draftIn(saved: ['m-b']);
        // As at launch: nothing was chosen for this chat.
        c.read(pendingFolderIdProvider.notifier).clear();
        c.listen(chatMessagesProvider, (_, _) {});
        check(c.read(pendingFolderIdProvider)).isNull();
        if (picked) chooseModelByHand(c, _modelA);

        await c.read(foldersProvider.future);
        await settle();

        check(c.read(pendingFolderIdProvider)).equals('f-1');
        check(because: 'picked: $picked', c.read(selectedModelProvider))
            .identicalTo(picked ? _modelA : _modelB);
      }
    });

    test('leaves the one chat put elsewhere alone, and takes the next', () async {
      for (final elsewhere in ['f-2', null]) {
        final c = await newChat();
        final chat = c.read(pendingFolderIdProvider.notifier)..set(elsewhere);
        await db.foldersDao.replaceServerFolders([
          _folder('f-1'),
          _folder('f-2'),
          _folder('f-3'),
        ]);
        await settle();
        await c.read(newChatFolderChoiceProvider.notifier).choose('f-3');
        check(c.read(pendingFolderIdProvider)).equals(elsewhere);

        chat.clear();
        check(c.read(pendingFolderIdProvider)).equals('f-3');
      }
    });

    test('leaves what is in the message box there, wherever the chat goes, '
        'and out of the folder\'s own page', () async {
      await PreferencesStore.put(PreferenceKeys.newChatFolder, 'f-1');
      final c = await draftIn();
      final chat = c.read(pendingFolderIdProvider.notifier)..clear();
      String draft() => c.read(composerDraftContextProvider).scope;
      List<String> notes() => [
        for (final note in c.read(contextAttachmentsProvider)) note.id,
      ];
      c.listen(contextAttachmentsProvider, (_, _) {});
      final typed = draft();
      c
          .read(contextAttachmentsProvider.notifier)
          .addNote(noteId: 'tides', displayName: 'Tides');
      final held = notes();
      check(held).isNotEmpty();
      void stays(String what, String? folder) {
        check(because: what, c.read(pendingFolderIdProvider)).equals(folder);
        check(because: what, draft()).equals(typed);
        check(because: what, notes()).deepEquals(held);
      }

      stays('before the folders are read', null);
      await c.read(foldersProvider.future);
      await settle();
      stays('at launch', 'f-1');
      chat.fileIn(null);
      stays('taken out', null);
      chat.clear();
      stays('put back', 'f-1');
      await c.read(newChatFolderChoiceProvider.notifier).choose('f-2');
      stays('another choice', 'f-2');

      // The page of the very folder new chats go to has words of its own.
      chat.set('f-2');
      check(draft()).not((it) => it.equals(typed));
      check(notes()).isEmpty();
      chat.clear();
      stays('New Chat again', 'f-2');
    });

    test('is none once deleted, only readable, or turned off', () async {
      final c = await newChat();
      Future<void> listed(List<Map<String, dynamic>> folders) async {
        await db.foldersDao.replaceServerFolders(folders);
        await settle();
      }

      await listed([_folder('f-2')]);
      check(c.read(pendingFolderIdProvider)).isNull();
      await listed([_folder('f-1'), _folder('f-2')]);
      check(c.read(pendingFolderIdProvider)).equals('f-1');
      await listed([
        {..._folder('f-1'), 'shared': true, 'permission': 'read'},
      ]);
      check(c.read(pendingFolderIdProvider)).isNull();
      await listed([_folder('f-1')]);
      c.read(foldersFeatureEnabledProvider.notifier).setEnabled(false);
      check(c.read(pendingFolderIdProvider)).isNull();
    });

    test("is the account's own, and so is what was chosen for one chat",
        () async {
      final c = await draftIn();
      await c.read(foldersProvider.future);
      final account =
          c.read(settledActiveAccountIdProvider.notifier) as _Account;
      Future<void> use(String id) async {
        await PreferencesStore.put(PreferenceKeys.activeServerId, id);
        account.use(id);
      }

      await use('server-a');
      check(c.read(pendingFolderIdProvider)).equals('f-1');
      await c.read(newChatFolderChoiceProvider.notifier).choose('f-2');

      await use('server-b');
      check(c.read(pendingFolderIdProvider)).isNull();
      await use('server-a');
      check(c.read(pendingFolderIdProvider)).equals('f-2');
    });
  });
}
