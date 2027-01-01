/// A change of the open LibreChat chat that its server refuses: the app is told, and
/// the chat shows what the server has.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart' show ChatRefusal;
import 'package:conduit_core/testing.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/two_kinds_device.dart';

void main() {
  test('a refused name is told, and the open chat has its old one', () async {
    final device = await TwoKindsDevice.open();
    addTearDown(device.close);
    device.libreChat
      ..addConversation('c1', title: 'Beds')
      ..on(
        'POST',
        '/api/convos/update',
        (_, _) => FakeLibreChatResponse.json({'error': 'No'}, statusCode: 400),
      );
    final before = await device.start(save: ['owui']);
    final account = await device.addLibreChat(before);
    await before.opened();
    await before.switcher.useLibreChat(account.id);
    before.container.dispose();

    final told = <(ChatRefusal, String)>[];
    final app = (await device.start(
      overrides: [
        hostChatChangeRefusedProvider.overrideWithValue(
          (refusal, _, title) => told.add((refusal, title)),
        ),
      ],
    )).container;
    app.listen(chatMessagesProvider, (_, _) {});
    await _reaches(app, libreChatStreamClientProvider, (now) => now != null);
    await app.read(libreChatPrimarySyncProvider).requestPull(reason: 'test');
    app
        .read(activeConversationProvider.notifier)
        .set(await app.read(loadConversationProvider('c1').future));

    await renameLibreChatConversation(
      app,
      conversationScopedId(app.read(activeConversationProvider)!),
      'Beans',
    );
    check(app.read(activeConversationProvider)!.title).equals('Beans');
    await _reaches(
      app,
      activeConversationProvider,
      (open) => open?.title == 'Beds',
    );
    check(told).deepEquals([(ChatRefusal.changed, 'Beans')]);
    await _reaches(
      app,
      conversationsProvider,
      (chats) => chats.value?.singleOrNull?.title == 'Beds',
    );
  });
}

Future<void> _reaches<T>(
  ProviderContainer app,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = app.listen<T>(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}
