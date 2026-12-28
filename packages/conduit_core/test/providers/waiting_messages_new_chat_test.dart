/// What waits behind the first answer of a new chat, as its account is left:
/// the chat has its id before it is stored.
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/draft_items.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show newChatStoredLimit;
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:drift/drift.dart' show Value;
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/scripted_librechat_chat.dart';
import '../support/two_kinds_device.dart';

/// Holds whatever writes a chat's rows until [free].
mixin _Holding on ChatLocks {
  final free = Completer<void>();

  @override
  Future<T> runExclusive<T>(String key, Future<T> Function() action) async {
    await free.future;
    return super.runExclusive(key, action);
  }
}

final class _LibreChatLocks extends ChatLocks with _Holding {}

final class _OpenWebUiLocks extends ConversationLocks with _Holding {}

Future<void> _until<T>(
  ProviderContainer container,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = container.listen(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}

/// A device whose account, LibreChat's where [libre], has a message waiting
/// behind the first answer of a new chat, which is not stored until
/// [_Holding.free].
Future<_Bench> _waiting({required bool libre}) async {
  final device = await TwoKindsDevice.open();
  addTearDown(device.close);
  ScriptedLibreChat(device.libreChat);
  final libreChat = _LibreChatLocks();
  final openWebUi = _OpenWebUiLocks();
  final process = await device.start(
    save: ['owui'],
    overrides: [
      libre
          ? libreChatChatLocksProvider.overrideWithValue(libreChat)
          : chatLocksProvider.overrideWithValue(openWebUi),
    ],
  );
  final app = process.container;
  final account = await device.addLibreChat(process);
  await process.opened();
  if (libre) await process.switcher.useLibreChat(account.id);
  app.read(draftItemsProvider);
  app
      .read(selectedModelProvider.notifier)
      .set(
        libre
            ? libreChatCatalog(
                startupConfig: const {},
                endpoints: const {
                  'Ollama': {'order': 1, 'type': 'custom'},
                },
                models: const {
                  'Ollama': ['llama3.2'],
                },
              ).single
            : const Model(id: 'kettle', name: 'Kettle'),
      );
  durableSend(app, 'Is the kettle on?', null).ignore();
  await _until(app, activeConversationProvider, (chat) => chat != null);
  final bench = _Bench(
    process,
    account.id,
    app.read(activeConversationProvider)!.id,
    libre ? libreChat : openWebUi,
    libre: libre,
  );
  check(await bench.database.chatsDao.getChat(bench.chatId)).isNull();
  check(bench.queue.enqueue('And the lid?')).isNotNull();
  return bench;
}

final class _Bench {
  _Bench(
    this.process,
    this.libreChatId,
    this.chatId,
    this.locks, {
    required this.libre,
  });

  final TwoKindsProcess process;
  final String libreChatId;
  final String chatId;
  final _Holding locks;
  final bool libre;

  ProviderContainer get app => process.container;
  ChatDraftQueueController get queue =>
      app.read(chatDraftQueueProvider.notifier);
  AppDatabase get database =>
      app.read(libre ? libreChatDatabaseProvider : appDatabaseProvider)!;

  Future<PrimarySwitchResult> _use({required bool libreChat}) => libreChat
      ? process.switcher.useLibreChat(libreChatId, force: true)
      : process.switcher.useOpenWebUi('owui', force: true);
  Future<PrimarySwitchResult> leave() => _use(libreChat: !libre);
  Future<PrimarySwitchResult> comeBack() => _use(libreChat: libre);

  Future<void> stored() async {
    locks.free.complete();
    await database
        .select(database.chats)
        .watch()
        .firstWhere((rows) => rows.isNotEmpty);
  }

  /// The words in the chat's message box, as they are stored.
  Future<Object?> words() async {
    final row = await database.composerDraftsDao.readDraft('chat', chatId);
    return row == null ? null : (jsonDecode(row.content) as Map)['text'];
  }
}

void main() {
  for (final libre in [true, false]) {
    group(libre ? 'LibreChat:' : 'Open WebUI:', () {
      test('a message that waits in a new chat is in its message box, though '
          'the chat is stored only as its account is left', () async {
        final bench = await _waiting(libre: libre);
        final leaving = bench.leave();
        await pumpEventQueue();
        bench.locks.free.complete();
        check(await leaving).equals(PrimarySwitchResult.done);
        check(bench.app.read(chatDraftQueueProvider)).isEmpty();

        check(await bench.comeBack()).equals(PrimarySwitchResult.done);
        check(await bench.words()).equals('And the lid?');
      });

      test('its account stays while the chat is not stored', () async {
        final bench = await _waiting(libre: libre);
        // The wait for it is over at once.
        await check(
          runZoned(
            bench.leave,
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, end) =>
                  parent.createTimer(
                    zone,
                    duration == newChatStoredLimit ? Duration.zero : duration,
                    end,
                  ),
            ),
          ),
        ).throws<StateError>();
        check(bench.process.primary.kind)
            .equals(
              libre ? PrimaryAccountKind.libreChat : PrimaryAccountKind.openWebUi,
            );
        check(bench.queue.enqueue('Then pour.')).isNotNull();
        check([
          for (final draft
              in bench.app.read(chatDraftQueueProvider).single.drafts)
            draft.text,
        ]).deepEquals(['And the lid?', 'Then pour.']);
        bench.locks.free.complete();
      });

      test('a stored chat whose draft no box has shown since the account is in '
          'use takes them, too', () async {
        final bench = await _waiting(libre: libre);
        await bench.stored();
        bench.app.read(activeConversationProvider.notifier).clear();
        bench.app.read(draftItemsProvider).leaving();
        check(await bench.leave()).equals(PrimarySwitchResult.done);
        await bench.comeBack();
        check(await bench.words()).equals('And the lid?');
      });

      test('a deleted chat keeps nobody in its account', () async {
        final bench = await _waiting(libre: libre);
        await bench.stored();
        await bench.database
            .update(bench.database.chats)
            .write(
          const ChatsCompanion(deleted: Value(true)),
        );
        bench.app.read(activeConversationProvider.notifier).clear();
        check(await bench.leave()).equals(PrimarySwitchResult.done);
      });
    });
  }
}
