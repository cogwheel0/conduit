@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';

/// The services over what is on the disk, as often as the app is started.
final class _App {
  _App(this.folder, this.server);

  final Directory folder;
  final FakeLibreChatChat server;
  final _preferences = InMemoryKeyValueStore();
  final _secrets = InMemorySecureKeyValueStore();
  late CoreRuntime runtime;
  late TurnsService turns;
  late DraftsService drafts;

  Future<void> start() async {
    runtime = await startTestCore(
      folder,
      preferences: _preferences,
      secureStore: _secrets,
    );
    turns = TurnsService(runtime.container, EventBus());
    drafts = DraftsService(
      runtime.container,
      temporary: turns.temporary,
      windowsPickModels: true,
      items: DraftItemsService(runtime.container),
    );
    turns.keepsSent = drafts.keepSent;
    runtime.container
      ..listen(libreChatSessionProvider, (_, _) {})
      ..listen(libreChatModelCatalogProvider, (_, _) {});
  }

  Future<void> signIn() async {
    final address = LibreChatServer(baseUrl: server.url);
    final auth = LibreChatAuthService(address);
    final signedIn = await auth.signIn(
      email: 'avery@example.com',
      password: 'pw-avery',
    );
    auth.close();
    final account = await runtime.container
        .read(libreChatAccountsProvider)
        .saveSignedIn(
          server: address,
          session: (signedIn as LibreChatSignedIn).session,
        );
    final accounts = AccountsService(
      runtime.container,
      events: EventBus(),
      turns: turns,
    );
    await accounts.switchTo(AccountRef(accountId: account.id));
    accounts.dispose();
    await ready();
  }

  Future<void> ready() async {
    await runtime.container.read(libreChatSessionProvider.future);
    await runtime.container.read(libreChatModelCatalogProvider.future);
  }

  Future<void> end() async {
    await turns.dispose();
    await runtime.dispose();
  }
}

void main() {
  late _App app;
  late Completer<FakeLibreChatResponse> answer;
  late Completer<void> asked;

  const words = 'Which knot holds a kite line?';
  const page = ContextAttachmentDto(
    id: 'page-1',
    kind: ContextAttachmentKind.web,
    name: 'Knots',
    url: 'https://knots.example/bowline',
    content: 'A bowline.',
  );

  setUp(() async {
    final folder = Directory.systemTemp.createTempSync('on-its-way');
    addTearDown(() => folder.deleteSync(recursive: true));
    final server = await FakeLibreChatChat.start();
    addTearDown(server.close);
    server.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
    answer = Completer();
    asked = Completer();
    server.fake.on('POST', '/api/agents/chat/([^/]+)', (_, _) {
      if (!asked.isCompleted) asked.complete();
      return answer.future;
    });
    app = _App(folder, server);
    addTearDown(() async {
      if (!answer.isCompleted) {
        answer.complete(FakeLibreChatResponse.json({}, statusCode: 500));
      }
      await app.end();
    });
    await app.start();
    await app.signIn();
    await app.drafts.save(
      const DraftSave(text: words, items: [DraftItemDto(context: page)]),
    );
  });

  const send = SendTurn(
    model: FakeLibreChatChat.model,
    text: words,
    fromDraft: true,
  );

  test('a message that no server took is in the windows\' draft again after a '
      'quit', () async {
    app.turns.send(send).ignore();
    await asked.future;
    check((await app.drafts.get(const DraftRef())).text).isEmpty();
    // What the window stores once it is told that it went out.
    await app.drafts.save(const DraftSave(text: ''));

    await app.end();
    await app.start();
    await app.ready();

    final back = await app.drafts.get(const DraftRef());
    check(back.text).equals(words);
    check(back.items!.single.context!.url).equals(page.url);
    check(
      (await app.drafts.get(const DraftRef())).text,
      because: 'once',
    ).equals(words);
  });

  test('one that is refused is there at once, below what was typed since',
      () async {
    final sent = app.turns.send(send);
    await asked.future;
    await app.drafts.save(const DraftSave(text: 'And the tail?'));
    answer.complete(
      FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
    );

    await check(sent).throws<RpcError>();

    check(
      (await app.drafts.get(const DraftRef())).text,
    ).equals('And the tail?\n\n$words');
  });

  // Its words begin what is sent, and so do none.
  for (final typed in ['Which knot', '']) {
    for (final refused in [false, true]) {
      test('what Quick Ask or a suggestion sends leaves a draft of '
          '"$typed" and a file as it is, ${refused ? 'refused' : 'on its way'}',
          () async {
        await app.drafts.save(DraftSave(text: typed));
        final sent = app.turns.send(send.copyWith(fromDraft: false));
        sent.ignore();
        await asked.future;
        if (refused) {
          answer.complete(
            FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
          );
          await check(sent).throws<RpcError>();
        }

        final draft = await app.drafts.get(const DraftRef());
        check(draft.text).equals(typed);
        check(draft.items!.single.context!.url).equals(page.url);
      });
    }
  }

  for (final model in ['direct:harbour:demo', 'hermes:agent:default']) {
    test('one to $model that came no further than the press is there again',
        () async {
      final kept = Completer<void>();
      app.turns.keepsSent = (request) async {
        final sent = await app.drafts.keepSent(request);
        kept.complete();
        // Before anything else has it: here the app ends.
        await Completer<void>().future;
        return sent;
      };
      app.turns.send(send.copyWith(model: model)).ignore();
      await kept.future;
      check((await app.drafts.get(const DraftRef())).text).isEmpty();

      await app.runtime.dispose();
      await app.start();
      await app.ready();

      final back = await app.drafts.get(const DraftRef());
      check(back.text).equals(words);
      check(back.items!.single.context!.url).equals(page.url);
    });
  }

  test('a temporary chat keeps nothing', () async {
    await app.drafts.save(const DraftSave(text: '', items: []));
    app.turns
        .send(send.copyWith(temporary: true))
        .then<void>((_) {})
        .ignore();
    await pumpEventQueue();

    await app.end();
    await app.start();
    await app.ready();

    check((await app.drafts.get(const DraftRef())).text).isEmpty();
  });
}
