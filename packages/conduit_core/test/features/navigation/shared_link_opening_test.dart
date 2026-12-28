import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/shared_link_bench.dart';

final _selection =
    NotifierProvider<
      ConversationSelectionController,
      ConversationSelectionState
    >(ConversationSelectionController.new);

void main() {
  late SharedLinkBench bench;
  setUp(() async => bench = await SharedLinkBench.start());

  Future<SharedLinkOpening> open([ChatLink? link]) =>
      bench.container.read(_selection.notifier).selectLink(link ?? sharedLink);

  test('shows the shared chat, and who shared it', () async {
    check(await open()).equals(SharedLinkOpening.opened);
    check(bench.shown!.id).equals('shared:share-1');
    check(bench.shown!.title).equals('Kite repairs');
    check(sharedLinkOwnerName(bench.shown)).equals('Avery');
    check(bench.container.read(chatMessagesProvider).map((m) => m.content))
        .deepEquals(['How do I mend a spar?', 'Splint it.']);
  });

  test('opens once the server in use is read, right after a sign-in', () async {
    final serverRead = Completer<void>();
    bench = await SharedLinkBench.start(serverRead: serverRead.future);
    final opening = open();
    await pumpEventQueue();
    serverRead.complete();
    check(await opening).equals(SharedLinkOpening.opened);
    check(bench.shown!.id).equals('shared:share-1');
  });

  test('stays readable as the account connects anew', () async {
    await open();
    final asked = bench.askedOfChats.length;
    final socket = bench.reconnect();
    await pumpEventQueue();
    check(bench.shown!.id).equals('shared:share-1');
    check(bench.container.read(chatMessagesProvider).map((m) => m.content))
        .deepEquals(['How do I mend a spar?', 'Splint it.']);
    check(bench.askedOfChats.skip(asked)).isEmpty();
    check(socket.sent).isEmpty();
  });

  test('a server no account in charge is on is asked nothing', () async {
    for (final (url, opening) in [
      (
        'https://elsewhere.example.invalid/s/share-1',
        SharedLinkOpening.noAccount,
      ),
      ('http://home.example.invalid/s/share-1', SharedLinkOpening.noAccount),
      ('$sharedLinkHome:8443/s/share-1', SharedLinkOpening.noAccount),
      (
        'https://home.example.invalid.evil.invalid/s/x',
        SharedLinkOpening.noAccount,
      ),
      ('$sharedLinkWork/s/share-1', SharedLinkOpening.otherAccount),
    ]) {
      check(
        because: url,
        await open(parseSharedChatLink(url)!),
      ).equals(opening);
      check(
        because: '/c/ $url',
        await open(parseChatLink(url.replaceFirst('/s/', '/c/'))!),
      ).equals(opening);
    }
    check(bench.server.asked).isEmpty();
    check(bench.shown).isNull();
  });

  test('with LibreChat in charge, an Open WebUI account is another one, and '
      'is not asked', () async {
    bench = await SharedLinkBench.start(inCharge: PrimaryAccountKind.libreChat);
    check(await open()).equals(SharedLinkOpening.otherAccount);
    check(bench.server.asked).isEmpty();
  });

  test('says why a shared chat does not open, and leaves the page', () async {
    // The words of 0.11 to 0.14.3 (`ERROR_MESSAGES`).
    const ended =
        'Your session has expired or the token is invalid. '
        'Please sign in again.';
    const refused =
        'You do not have permission to access this resource. '
        'Please contact your administrator for assistance.';
    for (final (status, body, opening) in <(int, Object?, SharedLinkOpening)>[
      (401, {'detail': ended}, SharedLinkOpening.signedOut),
      (401, {'detail': refused}, SharedLinkOpening.unavailable),
      (
        401,
        {'detail': "We could not find what you're looking for :/"},
        SharedLinkOpening.unavailable,
      ),
      (
        401,
        {'detail': 'Words of some later version'},
        SharedLinkOpening.unavailable,
      ),
      (401, null, SharedLinkOpening.unavailable),
      (404, {'detail': 'Not Found'}, SharedLinkOpening.unavailable),
      (500, {'detail': ended}, SharedLinkOpening.failed),
    ]) {
      bench.server.share = (status: status, body: body);
      check(because: '$status $body', await open()).equals(opening);
      check(bench.shown).isNull();
    }
    bench.server.unreachable = true;
    check(await open()).equals(SharedLinkOpening.offline);
    check(bench.container.read(isLoadingConversationProvider)).isFalse();
  });

  test('a share the server cannot find is gone only for a session that '
      'counts', () async {
    bench.server.share = (
      status: 401,
      body: {'detail': "We could not find what you're looking for :/"},
    );
    for (final (status, detail, opening) in [
      (200, null, SharedLinkOpening.unavailable),
      (401, '401 Unauthorized', SharedLinkOpening.signedOut),
      (401, 'Invalid token', SharedLinkOpening.signedOut),
      // Nothing is known of the session: the server's word on the share holds.
      (500, 'Internal Server Error', SharedLinkOpening.unavailable),
      (403, 'Not for this key', SharedLinkOpening.unavailable),
    ]) {
      bench.server.pinned = (
        status: status,
        body: detail == null ? const <Object>[] : {'detail': detail},
      );
      check(because: '$status $detail', await open()).equals(opening);
    }

    // Asked as the session that read the share, or not at all.
    bench.server
      ..asked.clear()
      ..heldAt = '/share-1'
      ..held = Completer<void>();
    final opening = open();
    await pumpEventQueue();
    bench.container.read(apiServiceProvider)!.updateAuthToken('another');
    bench.server.held!.complete();
    await opening;
    check(bench.askedOfChats)
        .deepEquals(['GET $sharedLinkHome/api/v1/chats/share/share-1']);
  });

  test('only the last link opened shows', () async {
    bench.server.held = Completer<void>();
    final first = open();
    await pumpEventQueue();
    bench.server.share = (status: 200, body: sharedChat(owner: 'riley'));
    final second = open(parseSharedChatLink('$sharedLinkHome/s/share-2')!);
    await pumpEventQueue();
    bench.server.held!.complete();
    check(await first).equals(SharedLinkOpening.canceled);
    check(await second).equals(SharedLinkOpening.opened);
    check(bench.shown!.id).equals('shared:share-2');
  });

  test('gives way to a page opened meanwhile, whatever it waits for', () async {
    // Asked for the share, or, for one the account may write in, for the chat.
    for (final (pending, heldAt, share) in [
      ('shared:share-1', '/share/share-1', sharedChat()),
      ('chat-1', '/chats/chat-1', sharedChat(id: 'chat-1', write: true)),
    ]) {
      bench = await SharedLinkBench.start();
      bench.server
        ..share = (status: 200, body: share)
        ..heldAt = heldAt
        ..held = Completer<void>();
      final opening = open();
      await pumpEventQueue();
      check(bench.container.read(_selection).pendingConversationId)
          .isNotNull()
          .contains(pending);
      bench.container.read(_selection.notifier).cancelShared();
      check(await opening).equals(SharedLinkOpening.canceled);
      check(bench.container.read(isLoadingConversationProvider)).isFalse();
      bench.server.held!.complete();
      await pumpEventQueue();
      check(because: pending, bench.shown).isNull();
    }
    // Only a shared chat's opening gives way, and only while it goes on.
    bench = await SharedLinkBench.start();
    await open();
    final before = bench.container.read(_selection).generation;
    bench.container.read(_selection.notifier).cancelShared();
    check(bench.container.read(_selection).generation).equals(before);
    check(bench.shown!.id).equals('shared:share-1');
  });

  group("a link to a chat of the account's own", () {
    final link = parseChatLink('$sharedLinkHome/c/chat-1')!;

    /// The chat as the server answers it, of [owner]'s.
    void answer({String owner = 'riley'}) => bench.server.share = (
      status: 200,
      body: sharedChat(id: 'chat-1', owner: owner, write: owner == 'riley'),
    );

    test('opens it from the server, and then without one', () async {
      answer();
      check(await open(link)).equals(SharedLinkOpening.opened);
      check(bench.shown!.id).equals('chat-1');
      check(bench.shown!.title).equals('Kite repairs');
      check(bench.askedOfChats)
          .contains('GET $sharedLinkHome/api/v1/chats/chat-1');
      check(bench.container.read(activeConversationReadOnlyProvider)).isFalse();

      // Another chat comes in between; the server is away.
      check(await open()).equals(SharedLinkOpening.opened);
      bench.server.unreachable = true;
      check(await open(link)).equals(SharedLinkOpening.opened);
      check(bench.shown!.id).equals('chat-1');
    });

    test("leaves the chat already on screen as it is", () async {
      answer();
      await open(link);
      final shown = bench.shown;
      final asked = bench.askedOfChats.length;
      check(await open(link)).equals(SharedLinkOpening.opened);
      check(bench.shown).identicalTo(shown);
      check(bench.askedOfChats.length).equals(asked);
    });

    test("another person's chat the account may read is read-only", () async {
      answer(owner: 'avery');
      check(await open(link)).equals(SharedLinkOpening.opened);
      check(bench.container.read(activeConversationReadOnlyProvider)).isTrue();
      check(await bench.stored()).equals(0);
    });

    test('says why it does not open, and leaves the page', () async {
      await open();
      final before = bench.shown;
      for (final (status, detail, opening) in [
        (
          401,
          "We could not find what you're looking for :/",
          SharedLinkOpening.unavailable,
        ),
        (
          401,
          'Your session has expired or the token is invalid. '
              'Please sign in again.',
          SharedLinkOpening.signedOut,
        ),
        (500, 'Internal Server Error', SharedLinkOpening.failed),
      ]) {
        bench.server.share = (status: status, body: {'detail': detail});
        check(because: detail, await open(link)).equals(opening);
        check(bench.shown).identicalTo(before);
      }
      bench.server.unreachable = true;
      check(await open(link)).equals(SharedLinkOpening.offline);
      check(bench.shown).identicalTo(before);
      check(bench.container.read(isLoadingConversationProvider)).isFalse();
    });
  });

  group('a chat named by its id alone', () {
    Future<SharedLinkOpening> openId(String id) =>
        bench.container.read(_selection.notifier).selectById(id);

    test('opens from the server, and then without one', () async {
      bench.server.share = (
        status: 200,
        body: sharedChat(id: 'chat-1', owner: 'riley', write: true),
      );
      check(await openId('chat-1')).equals(SharedLinkOpening.opened);
      check(bench.shown!.id).equals('chat-1');
      await open();
      bench.server.unreachable = true;
      check(await openId('chat-1')).equals(SharedLinkOpening.opened);
      check(bench.shown!.id).equals('chat-1');
      check(await openId('chat-2')).equals(SharedLinkOpening.offline);
      check(bench.shown!.id).equals('chat-1');
    });

    test(
      'one the server refuses, or no server has, is said to be gone',
      () async {
        bench.server.share = (
          status: 401,
          body: {'detail': "We could not find what you're looking for :/"},
        );
        check(await openId('chat-1')).equals(SharedLinkOpening.unavailable);
        final asked = bench.server.asked.length;
        // The app's own ids are no server's.
        check(await openId('local:c1')).equals(SharedLinkOpening.unavailable);
        check(bench.server.asked.length).equals(asked);
        check(bench.shown).isNull();
      },
    );
  });

  test('a share that is a link needs no model until it is text', () {
    final imports = bench.container.read(shareImportProvider);
    const link = IncomingShare(text: '$sharedLinkHome/s/share-1');
    const words = IncomingShare(text: 'Kite repairs');
    bool taken(IncomingShare share, {bool chat = true, bool model = false}) =>
        imports.canTake(share, chatReady: chat, hasModel: model);
    check(imports.linkToOpen(link)?.chatId).equals('shared:share-1');
    check(taken(link)).isTrue();
    check(taken(link, chat: false)).isFalse();
    check(taken(words)).isFalse();
    check(taken(words, model: true)).isTrue();

    // No account is on its server.
    imports.leaveAsText(link);
    check(imports.linkToOpen(link)).isNull();
    check(taken(link)).isFalse();
    check(taken(link, model: true)).isTrue();
  });

  test('a share is a link only when it is nothing else', () {
    ChatLink? link(String text, [List<String> files = const []]) =>
        chatLinkIn(IncomingShare(text: text, filePaths: files));
    check(link(' $sharedLinkHome/s/share-1\n')?.chatId)
        .equals('shared:share-1');
    check(link('$sharedLinkHome/c/chat-1')?.chatId).equals('chat-1');
    for (final text in [
      'Look: $sharedLinkHome/s/share-1',
      '$sharedLinkHome/s/share-1 this one',
      'Kite repairs\n$sharedLinkHome/s/share-1',
      '$sharedLinkHome/c/chat-1 and more',
      '',
    ]) {
      check(because: text, link(text)).isNull();
    }
    check(link('$sharedLinkHome/s/share-1', ['/tmp/a.png'])).isNull();
  });
}
