@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

const _temporaryOnly = <String, dynamic>{
  'chat': {'temporary': true, 'temporary_enforced': true},
};

final _refused = throwsA(
  isA<RpcError>()
      .having((e) => e.code, 'code', ConduitErrorCodes.unsupported)
      .having((e) => e.args['reason'], 'reason', 'temporaryChatsOnly'),
);

final _ruledOut = NotifierProvider<_RuledOut, bool>(_RuledOut.new);

class _RuledOut extends Notifier<bool> {
  @override
  bool build() => false;

  void arrive() => state = true;
}

/// An account whose administrator lets it have temporary chats only.
void main() {
  late CoreRuntime runtime;
  late ProviderContainer app;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late ChatsService chats;
  late ComposerService composer;
  late AppDatabase store;

  Future<void> start({
    String role = 'user',
    bool enforced = true,
    List<Override> overrides = const [],
  }) async {
    final temporary = Directory.systemTemp.createTempSync('temporary-only');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary, overrides: overrides);
    addTearDown(runtime.dispose);
    app = runtime.container;
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
          )
          ..models = const ['gpt-5', 'gpt-6']
          ..role = role
          ..permissions = enforced ? _temporaryOnly : const {};
    addTearDown(owui.close);
    events = EventBus();
    final accounts = AccountsService(app, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(app);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await app.read(activeServerProvider.future);
    final opened = Completer<AppDatabase>();
    app.listen(appDatabaseProvider, (_, next) {
      if (next != null && !opened.isCompleted) opened.complete(next);
    }, fireImmediately: true);
    store = await opened.future;
    final services = ProtocolServices(
      events: events,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(window: await WindowPorts.open()),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    services.attach(app);
    turns = services.turns;
    chats = services.chats;
    composer = services.composer;
    await app.read(modelsProvider.future);
    await app.read(userPermissionsProvider.future);
  }

  /// Sends as the Mac's window does, and waits until the answer is kept, once
  /// [meanwhile] is done, which runs while it answers.
  Future<String> say(
    String text, {
    String? chatId,
    bool temporary = false,
    List<ContextAttachmentDto> context = const [],
    Future<void> Function(String chatId)? meanwhile,
  }) async {
    final hold = meanwhile == null ? null : Completer<void>();
    owui.chats.holdStream = hold;
    final over = Completer<TurnFinished>();
    final untap = events.tap((event, _, payload) {
      if (event == ConduitEvents.turnFinished && !over.isCompleted) {
        over.complete(TurnFinished.fromJson(payload));
      }
    });
    final sent = await turns.send(
      SendTurn(
        text: text,
        model: 'gpt-5',
        chatId: chatId,
        temporary: temporary,
        context: context,
      ),
    );
    await meanwhile?.call(sent.chatId);
    hold?.complete();
    final finished = await over.future.timeout(const Duration(seconds: 8));
    untap();
    expect(finished.ok, isTrue);
    // The transcript is kept after `turn.finished`.
    await turns.settled(sent.chatId);
    return sent.chatId;
  }

  Future<List<String>> onDevice() async => [
    for (final chat in await store.select(store.chats).get()) chat.id,
  ];

  test('its new chat is temporary though the window asked for a stored one, '
      'goes on so, and is not saved', () async {
    await start();
    Future<void> refused(String chatId) =>
        expectLater(turns.saveTemporary(chatId), _refused);
    final chatId = await say('Herons?');
    // Refused first of all: not for the answer still coming.
    expect(
      await say('And egrets?', chatId: chatId, meanwhile: refused),
      chatId,
    );

    final shown = (await chats.get(chatId))!;
    expect(shown.temporary, isTrue);
    expect(shown.messages, hasLength(4));
    expect(shown.abilities.saveTemporary, isFalse);
    expect(shown.summary.menu.delete, isTrue);
    await refused(chatId);
    // Refused, it still answers.
    expect((await chats.get(chatId))!.messages, hasLength(4));
    expect(owui.chats.stored, isEmpty);
    expect(await onDevice(), isEmpty);
  });

  test('a rule that arrives while a chat is saved stops the save', () async {
    await start(
      enforced: false,
      overrides: [
        temporaryChatEnforcedProvider.overrideWith(
          (ref) => ref.watch(_ruledOut),
        ),
      ],
    );
    final chatId = await say('Herons?', temporary: true);
    final saving = expectLater(turns.saveTemporary(chatId), _refused);
    app.read(_ruledOut.notifier).arrive();
    await saving;
    expect(owui.chats.stored, isEmpty);
    expect((await chats.get(chatId))!.messages, hasLength(2));
  });

  test('a chat stored before goes on as it is', () async {
    await start(enforced: false);
    final chatId = await say('Herons?');
    expect(owui.chats.stored.keys, [chatId]);

    owui.permissions = _temporaryOnly;
    app.invalidate(userPermissionsProvider);
    await app.read(userPermissionsProvider.future);
    expect(app.read(temporaryChatEnforcedProvider), isTrue);
    expect(await say('And egrets?', chatId: chatId), chatId);
    expect((await chats.get(chatId))!.temporary, isFalse);
    expect(owui.chats.stored.keys, [chatId]);
    expect(await onDevice(), [chatId]);
  });

  test('an account that may not have temporary ones starts none, and an open '
      'one goes on and can be saved', () async {
    await start(enforced: false);
    final chatId = await say('Herons?', temporary: true);

    owui.permissions = const {
      'chat': {'temporary': false},
    };
    app.invalidate(userPermissionsProvider);
    await app.read(userPermissionsProvider.future);
    await expectLater(
      turns.send(
        const SendTurn(text: 'Terns?', model: 'gpt-5', temporary: true),
      ),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.unsupported)
            .having((e) => e.args['reason'], 'why', 'temporaryChatNotAllowed'),
      ),
    );
    // Nor do its files go anywhere, as the window's own switch says.
    for (final on in [true, false]) {
      final options = await composer.options(
        ComposerOptionsQuery(modelId: 'gpt-5', temporary: on),
      );
      expect(
        options.attachmentRoute?.sendRefusal,
        on ? 'temporaryChatNotAllowed' : null,
      );
      expect(
        options.attachmentRoute?.destination,
        on ? 'refused' : 'openWebUi',
      );
    }
    // Not saved instead.
    expect(owui.chats.stored, isEmpty);
    expect(await onDevice(), isEmpty);

    expect(await say('And egrets?', chatId: chatId), chatId);
    expect((await chats.get(chatId))!.messages, hasLength(4));
    final saved = await turns.saveTemporary(chatId);
    expect(owui.chats.stored.keys, [saved.chatId]);
  });

  test("an administrator's chats are stored all the same", () async {
    await start(role: 'admin');
    final chatId = await say('Herons?');
    expect((await chats.get(chatId))!.temporary, isFalse);
    expect(owui.chats.stored.keys, [chatId]);
  });

  test('what is taken from the account leaves its composer, and the windows '
      'are told', () async {
    await start(enforced: false);
    await app
        .read(appSettingsProvider.notifier)
        .setAdvancedFeaturesEnabled(true);
    final models = await app.read(modelsProvider.future);
    app
        .read(selectedModelProvider.notifier)
        .set(models.firstWhere((model) => model.id == 'gpt-5'));
    Future<List<String>> offered({
      ComposerOptionsQuery window = const ComposerOptionsQuery(
        modelId: 'gpt-5',
      ),
    }) async {
      final options = await composer.options(window);
      final attachments = options.attachments;
      return [
        if (attachments.files) 'files',
        if (attachments.images) 'images',
        if (attachments.serverFiles) 'serverFiles',
        if (attachments.webPage) 'webPage',
        if (attachments.notesAndKnowledge) 'notesAndKnowledge',
        if (options.context) 'context',
        if (options.compareModels) 'compareModels',
        if (options.dictation) 'dictation',
        if (options.voiceCallAllowed) 'call',
      ];
    }

    // A window that shows no model goes by the account's selection. Files wait
    // there for one.
    const noModel = ComposerOptionsQuery(chatId: 'chat-elsewhere');
    expect(await offered(window: noModel), [
      'files',
      'images',
      'webPage',
      'notesAndKnowledge',
      'context',
      'compareModels',
      'dictation',
      'call',
    ]);
    expect(await offered(), [
      'files',
      'images',
      'serverFiles',
      'webPage',
      'notesAndKnowledge',
      'context',
      'compareModels',
      'dictation',
      'call',
    ]);

    Future<void> allow(Map<String, bool> chat) async {
      final told = Completer<void>();
      final untap = events.tap((event, _, _) {
        if (event == ConduitEvents.modelsChanged && !told.isCompleted) {
          told.complete();
        }
      });
      owui.permissions = {'chat': chat};
      await app.read(userPermissionsRereadsProvider).changed();
      await told.future;
      untap();
    }

    // Without files, a web page may still be added, and it goes with its
    // message. So does the note the message had already.
    await allow({'file_upload': false});
    final left = [
      'webPage',
      'context',
      'compareModels',
      'dictation',
      'call',
    ];
    expect(await offered(), left);
    expect(await offered(window: noModel), left);
    final chatId = await say(
      'When do herons nest?',
      context: const [
        ContextAttachmentDto(
          id: 'page-1',
          kind: ContextAttachmentKind.web,
          name: 'Heron calendar',
          url: 'https://herons.example/calendar',
          content: 'Herons nest in March.',
        ),
        ContextAttachmentDto(
          id: 'note-1',
          kind: ContextAttachmentKind.note,
          name: 'Marsh walks',
        ),
      ],
    );
    expect((await chats.get(chatId))!.messages, hasLength(2));
    final files = owui.chats.completions.last['files'] as List<dynamic>;
    expect(files.map((file) => (file as Map)['type']), ['text', 'note']);

    await allow({
      'file_upload': false,
      'web_upload': false,
      'multiple_models': false,
      'stt': false,
      'call': false,
    });
    expect(await offered(), ['context']);
    expect(await offered(window: noModel), ['context']);
  });
}
