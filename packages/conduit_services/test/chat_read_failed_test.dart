@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show LibreChatChatUnavailableException;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/chats_service_fakes.dart';

/// A window takes a chat without messages as one that has none any more: what it
/// shows of it goes. So a read that failed is said, whatever failed.
void main() {
  DioException answered(int status) {
    final options = RequestOptions(path: '/api/v1/chats/loom-1');
    return DioException(
      requestOptions: options,
      type: DioExceptionType.badResponse,
      response: Response(requestOptions: options, statusCode: status),
    );
  }

  final at = DateTime.utc(2026, 3, 1);
  for (final (what, failure, code) in <(String, Object, String?)>[
    (
      'not reached',
      DioException.connectionError(
        requestOptions: RequestOptions(path: '/'),
        reason: 'refused',
      ),
      ConduitErrorCodes.connectionFailed,
    ),
    ('a failing server', answered(503), ConduitErrorCodes.connectionFailed),
    (
      'an answer that is no chat',
      const FormatException('odd'),
      ConduitErrorCodes.internal,
    ),
    ('a store that fails', StateError('closed'), ConduitErrorCodes.internal),
    ('gone at Open WebUI', answered(404), null),
    ('gone at LibreChat', LibreChatChatUnavailableException(), null),
    ('gone from this device', ChatNotKeptException('gone'), null),
  ]) {
    test('$what: ${code ?? 'the listed chat, empty'}', () {
      fakeAsync((async) {
        final app = ProviderContainer(
          overrides: [
            syncEngineProvider.overrideWith(PullCountingEngine.new),
            apiServiceProvider.overrideWithValue(null),
            currentUserProvider2.overrideWithValue(null),
            foldersProvider.overrideWith(NoFolders.new),
            conversationsProvider.overrideWith(
              () => ListedConversations([
                Conversation(
                  id: 'loom-1',
                  title: 'Looms',
                  createdAt: at,
                  updatedAt: at,
                ),
              ]),
            ),
            loadConversationProvider('loom-1')
                .overrideWith((ref) => throw failure),
          ],
        );
        final chats = ChatsService(app);
        Object? answer;
        unawaited(
          chats
              .get('loom-1')
              .then<void>(
                (chat) => answer = chat,
                onError: (Object e) => answer = e,
              ),
        );
        async.elapse(const Duration(minutes: 1));
        if (code == null) {
          expect(
            answer,
            isA<ChatDetail>().having((c) => c.messages, 'messages', isEmpty),
          );
        } else {
          expect(answer, isA<RpcError>().having((e) => e.code, 'code', code));
        }
        app.dispose();
        async.flushMicrotasks();
      });
    });
  }
}
