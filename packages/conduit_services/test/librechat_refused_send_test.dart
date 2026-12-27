@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kTailscaleNotConnectedMessage;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';

/// The real server, but for a send: what [onSend] gives for it instead.
final class _Sends implements HttpClientAdapter {
  final _server = IOHttpClientAdapter();
  Future<ResponseBody> Function(Future<ResponseBody> Function() send)? onSend;
  bool away = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    if (away) throw const SocketException('no route');
    Future<ResponseBody> send() =>
        _server.fetch(options, requestStream, cancelFuture);
    return options.path.startsWith('/api/agents/chat/')
        ? onSend!(send)
        : send();
  }

  // The sessions of a test share it, and each closes it as it ends.
  @override
  void close({bool force = false}) {}
}

enum _Refusal { plain, signedInAgain, noTailscale }

void main() {
  const key = 'tide-table-9f3k2';
  for (final (name, refusal) in [
    ('no header value the server quotes', _Refusal.plain),
    // The answer is in, and worked up under another session.
    ('none once signed in again meanwhile', _Refusal.signedInAgain),
    ("that Tailscale isn't connected", _Refusal.noTailscale),
  ]) {
    test(
      'a LibreChat send refused before an answer tells the window $name',
      () async {
        final folder = Directory.systemTemp.createTempSync('librechat-refused');
        addTearDown(() => folder.deleteSync(recursive: true));
        final adapter = _Sends();
        final runtime = await startTestCore(
          folder,
          overrides: [libreChatHttpAdapterProvider.overrideWithValue(adapter)],
        );
        addTearDown(runtime.dispose);
        final server = await FakeLibreChatChat.start();
        addTearDown(server.close);
        server.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
        final events = EventBus();
        final turns = TurnsService(runtime.container, events);
        addTearDown(turns.dispose);
        // Saved as the phone does: a sign-in on the Mac takes no headers.
        Future<LibreChatAccount> signIn(String gate) async {
          final address = LibreChatServer(
            baseUrl: server.url,
            customHeaders: {'X-Gate': gate},
          );
          final auth = LibreChatAuthService(address);
          addTearDown(auth.close);
          final signedIn = await auth.signIn(
            email: 'avery@example.com',
            password: 'pw-avery',
          );
          return runtime.container
              .read(libreChatAccountsProvider)
              .saveSignedIn(
                server: address,
                session: (signedIn as LibreChatSignedIn).session,
              );
        }

        final account = await signIn(key);
        final accounts = AccountsService(
          runtime.container,
          events: events,
          turns: turns,
        );
        addTearDown(accounts.dispose);
        await accounts.switchTo(AccountRef(accountId: account.id));
        await runtime.container.read(libreChatSessionProvider.future);
        await runtime.container.read(libreChatModelCatalogProvider.future);
        server.fake.on(
          'POST',
          '/api/agents/chat/([^/]+)',
          (request, match) => FakeLibreChatResponse.json({
            'message': 'No entry for $key.',
          }, statusCode: 403),
        );
        adapter.onSend = (send) async {
          if (refusal == _Refusal.noTailscale) {
            throw const TailscaleRouteRefused(
              TailscaleRefusalReason.off,
              always: true,
            );
          }
          final answer = await send();
          if (refusal == _Refusal.plain) return answer;
          final body = await answer.stream.expand((bytes) => bytes).toList();
          await signIn('ridge-gate-7c1x4');
          runtime.container.invalidate(libreChatSessionProvider);
          await runtime.container.read(libreChatSessionProvider.future);
          expect(
            runtime.container.read(libreChatApiServiceProvider)!.sentSecrets,
            isNot(contains(key)),
          );
          return ResponseBody.fromBytes(
            body,
            answer.statusCode,
            headers: answer.headers,
          );
        };
        await expectLater(
          turns.send(
            const SendTurn(model: FakeLibreChatChat.model, text: 'Plan a walk'),
          ),
          throwsA(
            isA<RpcError>().having(
              (e) => e.args['detail'],
              'detail',
              refusal == _Refusal.noTailscale
                  ? kTailscaleNotConnectedMessage
                  : 'No entry for [REDACTED].',
            ),
          ),
        );
        if (refusal != _Refusal.plain) return;
        // Nor does a copy of a chat it refuses.
        server.fake.on(
          'POST',
          '/api/convos/duplicate',
          (request, match) => FakeLibreChatResponse.json({
            'message': 'No entry for $key.',
          }, statusCode: 403),
        );
        final service = LibreChatService(
          runtime.container,
          events: events,
          accounts: accounts,
        );
        await expectLater(
          service.duplicate(const ChatRef(id: 'conv-ridge')),
          throwsA(
            isA<RpcError>().having(
              (e) => (e.code, e.args['detail'], e.debugMessage),
              'what it says',
              (
                ConduitErrorCodes.serverError,
                'No entry for [REDACTED].',
                'the chat could not be copied: No entry for [REDACTED].',
              ),
            ),
          ),
        );
        // One that never got there is told as that, and so is a branch.
        adapter.away = true;
        final chats = ChatsService(runtime.container, events: events);
        for (final copy in [
          () => service.duplicate(const ChatRef(id: 'conv-ridge')),
          () => chats.fork(
            const ForkChat(chatId: 'conv-ridge', messageId: 'ridge-1'),
          ),
        ]) {
          await expectLater(
            copy(),
            throwsA(
              isA<RpcError>().having(
                (e) => e.code,
                'code',
                ConduitErrorCodes.connectionFailed,
              ),
            ),
          );
        }
      },
    );
  }

  test(
    'a new chat while only the list of models cannot be read is told so, and '
    'goes once it can',
    () async {
      final folder = Directory.systemTemp.createTempSync('librechat-unread');
      addTearDown(() => folder.deleteSync(recursive: true));
      final runtime = await startTestCore(folder);
      addTearDown(runtime.dispose);
      final server = await FakeLibreChatChat.start();
      addTearDown(server.close);
      server.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
      var readable = false;
      server.fake.on(
        'GET',
        '/api/models',
        (request, match) => readable
            ? FakeLibreChatResponse.json({
                'Ollama': ['llama3.2'],
              })
            : FakeLibreChatResponse.json({
                'message': 'Broken',
              }, statusCode: 500),
      );
      final events = EventBus();
      final turns = TurnsService(runtime.container, events);
      addTearDown(turns.dispose);
      // As the app starts: listed before the account is known.
      await runtime.container.read(modelsProvider.future);
      await runtime.container.read(libreChatModelCatalogProvider.future);
      final address = LibreChatServer(baseUrl: server.url);
      final auth = LibreChatAuthService(address);
      addTearDown(auth.close);
      final signedIn = await auth.signIn(
        email: 'avery@example.com',
        password: 'pw-avery',
      ) as LibreChatSignedIn;
      final account = await runtime.container
          .read(libreChatAccountsProvider)
          .saveSignedIn(server: address, session: signedIn.session);
      final accounts = AccountsService(
        runtime.container,
        events: events,
        turns: turns,
      );
      addTearDown(accounts.dispose);
      await accounts.switchTo(AccountRef(accountId: account.id));
      await runtime.container.read(libreChatSessionProvider.future);

      final models = ModelsService(runtime.container);
      addTearDown(models.dispose);
      for (final send in <Future<Object?> Function()>[
        // A window asks for the model first.
        () => models.modelFor(null),
        () => turns.send(const SendTurn(text: 'Plan a walk')),
      ]) {
        await expectLater(
          send(),
          throwsA(
            isA<RpcError>().having(
              (e) => e.args['reason'],
              'reason',
              'modelsUnread',
            ),
          ),
        );
      }
      readable = true;
      expect(await models.modelFor(null), FakeLibreChatChat.model);
      unawaited(turns.send(const SendTurn(text: 'Plan a walk')));
      await server.streamOpened;
    },
  );
}
