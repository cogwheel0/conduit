import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_memories_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _who = NotifierProvider<_Who, String>(_Who.new);

final class _Who extends Notifier<String> {
  @override
  String build() => 'wren';

  set now(String who) => state = who;
}

/// Answers [who] their own prompts and memories, unless it [refuses] them.
final class _Server implements HttpClientAdapter {
  _Server(this.who, this.refuses);

  final String who;
  final Set<String> refuses;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode(switch (options.uri.path) {
      '/api/prompts/all' => [
        {
          '_id': '$who-prompt',
          'name': who,
          'productionPrompt': {'prompt': 'Which tide?'},
        },
      ],
      '/api/memories' => {
        'memories': [
          {'key': who, 'value': 'Tide table'},
        ],
      },
      _ => {'id': who, 'email': '$who@example.test'},
    }),
    refuses.contains(who) ? 503 : 200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

LibreChatApiService _apiOf(Ref ref, String who, Set<String> refuses) {
  final client = LibreChatHttpClient(
    server: const LibreChatServer(baseUrl: 'http://localhost:0'),
    session: LibreChatSessionHandle(
      session: LibreChatSession(
        accessToken: 'signed-in',
        user: LibreChatUser(id: who),
        cookies: LibreChatCookies.of(const []),
      ),
      store: InMemoryLibreChatSessionStore(),
      renew: (session) async => session,
    ),
    adapter: _Server(who, refuses),
  );
  ref.onDispose(client.close);
  return LibreChatApiService(client);
}

void main() {
  for (final (what, list, read, names)
      in <
        (
          String,
          ProviderListenable<AsyncValue<Object?>>,
          ProviderListenable<Future<Object?>>,
          List<String> Function(Object),
        )
      >[
        (
          'prompts',
          libreChatPromptsProvider,
          libreChatPromptsProvider.future,
          (held) => [for (final prompt in held as List<Prompt>) prompt.title],
        ),
        (
          'memories',
          libreChatMemoriesProvider,
          libreChatMemoriesProvider.future,
          (held) => [
            for (final memory
                in (held as LibreChatMemoryState).memories.memories)
              memory.key,
          ],
        ),
      ]) {
    test('LibreChat\'s $what: nothing of one account for the next', () async {
      final refuses = <String>{};
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatActiveAccountIdProvider.overrideWith(
            (ref) => ref.watch(_who),
          ),
          libreChatApiServiceProvider.overrideWith(
            (ref) => _apiOf(ref, ref.watch(_who), refuses),
          ),
          libreChatComposerOptionsProvider.overrideWith(
            (ref) async => const LibreChatComposerOptions(prompts: true),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(list, (_, _) {});
      check(names((await container.read(read))!)).deepEquals(['wren']);

      refuses.add('robin');
      container.read(_who.notifier).now = 'robin';
      check(container.read(list).value).isNull();
      await check(container.read(read)).throws<LibreChatApiException>();
      check(container.read(list).value).isNull();
    });
  }
}
