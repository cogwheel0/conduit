import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_chat_page.dart';
import 'package:conduit/platform/native_drawer.dart'
    show nativeDrawerChosenProvider;
import 'package:conduit_core/database/models/chat_transcript_window.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart'
    show
        Color,
        GlobalKey,
        NavigatorObserver,
        NavigatorState,
        RouteInformation,
        SizedBox,
        WidgetsApp,
        showGeneralDialog;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

class _MockPageApi extends Mock implements NativeChatPageHostApi {}

typedef _Kind = PlatformNativeChatPageHandOffKind;

Conversation _chat(String id) => Conversation(
  id: id,
  title: 'Tide tables',
  createdAt: DateTime.utc(2026, 1, 1),
  updatedAt: DateTime.utc(2026, 1, 1),
);

void main() {
  setUpAll(() {
    registerFallbackValue(_state());
    registerFallbackValue(PlatformNativeChatPicker.files);
    registerFallbackValue(<PlatformNativeChatValveTarget>[]);
  });

  late _MockPageApi api;
  late NativeChatPage page;
  late List<String> did;

  /// The chat Flutter's composer holds a draft for: an edit for another is
  /// not taken.
  late String? composerChat;

  setUp(() {
    api = _MockPageApi();
    when(() => api.show(any())).thenAnswer((_) async => true);
    when(() => api.update(any())).thenAnswer((_) async {});
    when(() => api.dismiss(any())).thenAnswer((_) async {});
    page = NativeChatPage(api: api);
    did = [];
    composerChat = 'chat-ebb';
  });

  NativeChatPageHandOffs handOffs({
    bool drags = true,
    FutureOr<Conversation?> Function(String chatId)? resolveChat,
    Object? Function()? whereShown,
  }) => NativeChatPageHandOffs(
    openSidebar: () => did.add('sidebar'),
    dragSidebar: () {
      did.add('drag');
      return drags;
    },
    pickModel: () => did.add('model'),
    newChat: () => did.add('new chat'),
    openSettings: () => did.add('settings'),
    openComputer: () => did.add('computer'),
    resolveChat: resolveChat ?? _chat,
    openChat: (chat) async => did.add('open ${chat.id}'),
    whereShown: whereShown,
    applyDraft: (chatId, text) {
      if (chatId != composerChat) return false;
      did.add('draft $text');
      return true;
    },
    openAttachments: () => did.add('attach'),
    startDictation: () => did.add('dictate'),
    stopDictation: () => did.add('stop dictating'),
    cancelDictation: () => did.add('cancel dictating'),
    sendStarted: (send, chatId, {required queued}) =>
        did.add('send $send started${queued ? ', queued' : ''}'),
    sendSettled: (send, accepted) =>
        did.add('send $send ${accepted ? 'taken' : 'refused'}'),
    runAttachAction: (id) => did.add('panel $id'),
    attachFiles: (paths, names, images, token) => did.add(
      'attach ${names.join(',')}${images ? ' as photos' : ''} for $token',
    ),
    pasteImages: (paths, names, owner) =>
        did.add('paste ${names.join(',')} for $owner'),
    startVoiceCall: () => did.add('call'),
    removeAttachment: (key) => did.add('remove $key'),
    attachWebPage: (url, token) async => url.startsWith('https:') && token == 7
        ? null
        : PlatformNativeChatWebPageRefusal(words: 'Bad', retry: true),
    readAloud: (messageIds, version) {
      did.add('read ${messageIds.join(',')} version $version');
      return messageIds.isNotEmpty;
    },
    stopReadAloud: () => did.add('stop reading'),
    keepReadingPosition: (anchor) => did.add(switch (anchor) {
      null => 'read at latest',
      ChatScrollAnchor(:final messageId, fractionWithinMessage: final f?) =>
        'read $f through $messageId',
      ChatScrollAnchor(:final messageId, :final offsetWithinMessage) =>
        'read at $messageId $offsetWithinMessage',
    }),
  );

  /// The page as Flutter's chat page has it once it has drawn: chosen,
  /// visible, told the open chat.
  void shownOn(NativeChatPage page, [PlatformNativeChatPageState? state]) {
    page
      ..handOffs = handOffs()
      ..choose(true)
      ..pageVisible(true)
      ..show(state ?? _state());
  }

  group('the choice', () {
    test('it applies only to a build that is not a release build, where '
        'the chat list is native and the switch is on', () {
      check(nativeChatPageApplies(release: false, chatList: true, chosen: true))
          .isTrue();
      check(
        because: 'offered in debug and profile builds only for now',
        nativeChatPageApplies(release: true, chatList: true, chosen: true),
      ).isFalse();
      check(
        because: 'Flutter\'s sidebar would be drawn under the page',
        nativeChatPageApplies(release: false, chatList: false, chosen: true),
      ).isFalse();
      check(
        nativeChatPageApplies(release: false, chatList: true, chosen: false),
      ).isFalse();
    });

    test('the provider follows the chat list and the switch', () {
      bool chosenWith({required bool chatList, required bool chosen}) {
        final container = ProviderContainer(
          overrides: [
            nativeDrawerChosenProvider.overrideWithValue(chatList),
            nativeScreenChosenProvider(chatPageScreen)
                .overrideWithValue(chosen),
          ],
        );
        addTearDown(container.dispose);
        return container.read(nativeChatPageChosenProvider);
      }

      check(chosenWith(chatList: true, chosen: true)).isTrue();
      check(chosenWith(chatList: true, chosen: false)).isFalse();
      check(chosenWith(chatList: false, chosen: true)).isFalse();
    });
  });

  test('the router rule: a navigation to the chat page opens a chat, '
      'anything else, or the router redrawing its pages, does not', () {
    RouteInformation to(String location, [Object? state]) =>
        RouteInformation(uri: Uri.parse(location), state: state);
    final restore = RouteInformationState<void>(
      type: NavigatingType.restore,
      baseRouteMatchList: RouteMatchList.empty,
    );

    check(routeChangeOpensChatPage(to('/chat', RouteInformationState.go())))
        .isTrue();
    check(
      because: 'a link the platform delivers',
      routeChangeOpensChatPage(to('/chat')),
    ).isTrue();
    check(routeChangeOpensChatPage(to('/notes', RouteInformationState.go())))
        .isFalse();
    check(routeChangeOpensChatPage(to('/folder/f1'))).isFalse();
    check(routeChangeOpensChatPage(to('/chat', restore))).isFalse();
    check(
      because: 'the router reporting the page it shows',
      routeChangeOpensChatPage(to('/chat', <Object?, Object?>{})),
    ).isFalse();
  });

  group('showing', () {
    test('asks for the page once chosen, visible and told the open chat, and '
        'covers Flutter\'s page from the request until iOS says it went', () {
      fakeAsync((async) {
        page
          ..handOffs = handOffs()
          ..choose(true)
          ..pageVisible(true);
        async.flushMicrotasks();
        verifyNever(() => api.show(any()));

        page.show(_state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        verify(() => api.show(_state(chatId: 'chat-ebb'))).called(1);
        check(page.covering.value).isTrue();

        page.choose(false);
        async.flushMicrotasks();
        verify(() => api.dismiss(false)).called(1);
        check(
          because: 'it is still on screen until iOS says it went',
          page.covering.value,
        ).isTrue();
        page.gone();
        check(page.covering.value).isFalse();
      });
    });

    test('tells the page each change of the open chat once, and nothing '
        'while it is not up', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        page.show(_state(chatId: 'chat-ebb'));
        page.show(_state(chatId: 'chat-ebb', title: 'Tide tables'));
        page.show(_state(chatId: 'chat-ebb', title: 'Tide tables'));
        async.flushMicrotasks();
        verify(
          () => api.update(_state(chatId: 'chat-ebb', title: 'Tide tables')),
        ).called(1);

        // A new chat: no id, no title.
        page.show(_state());
        async.flushMicrotasks();
        verify(() => api.update(_state())).called(1);

        page.pageVisible(false);
        async.flushMicrotasks();
        page.gone();
        page.show(_state(chatId: 'chat-flood'));
        async.flushMicrotasks();
        verifyNever(() => api.update(_state(chatId: 'chat-flood')));
        verifyNever(() => api.show(_state(chatId: 'chat-flood')));
      });
    });

    test('an update that failed is sent again when Flutter\'s page next '
        'tells the same state, and only until one arrives', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        final tideTables = _state(chatId: 'chat-ebb', title: 'Tide tables');
        when(() => api.update(any()))
            .thenAnswer((_) async => throw Exception('channel closed'));
        page.show(tideTables);
        async.flushMicrotasks();
        verify(() => api.update(tideTables)).called(1);

        // The chat page builds again with the same state.
        when(() => api.update(any())).thenAnswer((_) async {});
        page.show(tideTables);
        async.flushMicrotasks();
        verify(() => api.update(tideTables)).called(1);

        page.show(tideTables);
        async.flushMicrotasks();
        verifyNever(() => api.update(any()));
      });
    });

    test('a change taken back while its update is on its way is told again '
        'once that update has arrived', () {
      fakeAsync((async) {
        final ebb = _state(chatId: 'chat-ebb');
        shownOn(page, ebb);
        async.flushMicrotasks();

        final tideTables = _state(chatId: 'chat-ebb', title: 'Tide tables');
        final arriving = Completer<void>();
        when(() => api.update(tideTables)).thenAnswer((_) => arriving.future);
        page.show(tideTables);
        async.flushMicrotasks();
        verify(() => api.update(tideTables)).called(1);

        // Flutter's page is back to what iOS last answered for.
        page.show(ebb);
        async.flushMicrotasks();
        verifyNever(() => api.update(any()));

        arriving.complete();
        async.flushMicrotasks();
        verify(() => api.update(ebb)).called(1);
        verifyNever(() => api.update(any()));
      });
    });

    test('a page iOS cannot show leaves Flutter\'s page uncovered, and is '
        'asked for again on the next change', () {
      fakeAsync((async) {
        when(() => api.show(any())).thenAnswer((_) async => false);
        shownOn(page);
        async.flushMicrotasks();
        check(page.covering.value).isFalse();

        when(() => api.show(any())).thenAnswer((_) async => true);
        page.show(_state(title: 'Tide tables'));
        async.flushMicrotasks();
        check(page.covering.value).isTrue();
      });
    });

    test('a page gone by itself (its window went) is asked for again while '
        'it is still wanted', () {
      fakeAsync((async) {
        shownOn(page);
        async.flushMicrotasks();
        verify(() => api.show(any())).called(1);

        page.gone();
        async.flushMicrotasks();
        verify(() => api.show(any())).called(1);
      });
    });

    test('leaving while the page is still on its way asks again once it '
        'has gone, if it is wanted by then', () {
      fakeAsync((async) {
        final shown = Completer<bool>();
        when(() => api.show(any())).thenAnswer((_) => shown.future);
        shownOn(page);
        async.flushMicrotasks();
        verify(() => api.show(any())).called(1);
        // Not wanted any more before iOS has answered: nothing is asked
        // until it does, and then the page it put up is taken down.
        page.pageVisible(false);
        async.flushMicrotasks();
        verifyNever(() => api.dismiss(any()));
        shown.complete(true);
        async.flushMicrotasks();
        verify(() => api.dismiss(false)).called(1);

        page.pageVisible(true);
        async.flushMicrotasks();
        verifyNever(() => api.show(any()));
        page.gone();
        async.flushMicrotasks();
        verify(() => api.show(any())).called(1);
      });
    });
  });

  group('the router', () {
    testWidgets('a chat opened while the page is up updates it; a page pushed '
        'over the chat takes it away and its pop brings it back; another '
        'destination takes it away', (tester) async {
      final router = _router();
      addTearDown(router.dispose);
      await tester.pumpWidget(
        WidgetsApp.router(routerConfig: router, color: const Color(0xFF000000)),
      );
      page.followRouter(router);
      shownOn(page, _state(chatId: 'chat-ebb'));
      await tester.pump();
      verify(() => api.show(any())).called(1);

      // A notification opens another chat.
      router.go('/chat');
      page.show(_state(chatId: 'chat-flood'));
      await tester.pump();
      verifyNever(() => api.dismiss(any()));
      verify(() => api.update(_state(chatId: 'chat-flood'))).called(1);

      // The router checks its redirects again.
      router.refresh();
      await tester.pump();
      verifyNever(() => api.dismiss(any()));

      unawaited(router.push('/settings'));
      await tester.pumpAndSettle();
      verify(() => api.dismiss(false)).called(1);
      page.gone();

      router.pop();
      await tester.pump();
      verify(() => api.show(any())).called(1);

      router.go('/notes');
      await tester.pump();
      verify(() => api.dismiss(false)).called(1);
    });

    // A sheet or a dialog Flutter shows over its chat page by itself (one a
    // native sheet's row hands off) does not move the router: the page
    // would hide it.
    testWidgets('a sheet or dialog Flutter shows over the chat takes the '
        'page away, and it comes back once the last has slid out', (
      tester,
    ) async {
      final navigator = GlobalKey<NavigatorState>();
      final router = _router(
        navigatorKey: navigator,
        observers: [page.watchNavigator('root')],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        WidgetsApp.router(routerConfig: router, color: const Color(0xFF000000)),
      );
      page.followRouter(router);
      shownOn(page);
      await tester.pump();
      verify(() => api.show(any())).called(1);

      void showDialog() => unawaited(
        showGeneralDialog<void>(
          context: navigator.currentContext!,
          transitionDuration: const Duration(milliseconds: 200),
          pageBuilder: (_, _, _) => const SizedBox(),
        ),
      );
      showDialog();
      await tester.pump();
      verify(() => api.dismiss(false)).called(1);
      page.gone();
      await tester.pumpAndSettle();

      // Not over a dialog still sliding out. Its exit starts on the next
      // frame.
      navigator.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      verifyNever(() => api.show(any()));
      // Another one up meanwhile keeps the page away.
      showDialog();
      await tester.pumpAndSettle();
      verifyNever(() => api.show(any()));

      // Back once the last has slid out.
      navigator.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      verifyNever(() => api.show(any()));
      await tester.pumpAndSettle();
      verify(() => api.show(any())).called(1);
    });

    testWidgets('a step aside lasts through a pop and a refresh, and ends at '
        'the next chat opened', (tester) async {
      final router = _router();
      addTearDown(router.dispose);
      await tester.pumpWidget(
        WidgetsApp.router(routerConfig: router, color: const Color(0xFF000000)),
      );
      page.followRouter(router);
      shownOn(page);
      await tester.pump();
      verify(() => api.show(any())).called(1);

      check(
        await page.handOff(
          PlatformNativeChatPageHandOff(kind: _Kind.stepAside),
        ),
      ).isTrue();
      await tester.pump();
      verify(() => api.dismiss(true)).called(1);
      page.gone();
      check(page.covering.value).isFalse();

      unawaited(router.push('/settings'));
      await tester.pumpAndSettle();
      router.pop();
      router.refresh();
      await tester.pumpAndSettle();
      verifyNever(() => api.show(any()));

      router.go('/chat');
      await tester.pump();
      verify(() => api.show(any())).called(1);
    });
  });

  group('the shared draft', () {
    test('what Flutter\'s composer holds is told to the page, and what is '
        'typed on the page goes into the composer, with its edit counted', () {
      fakeAsync((async) {
        page.composerDraft('chat-ebb', 'Tide');
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        verify(
          () => api.show(
            _state(chatId: 'chat-ebb', draft: 'Tide', draftChatId: 'chat-ebb'),
          ),
        ).called(1);

        bool? taken;
        page
            .handOff(
              PlatformNativeChatPageHandOff(
                kind: _Kind.draft,
                chatId: 'chat-ebb',
                text: 'Tide tables',
                revision: 1,
              ),
            )
            .then((value) => taken = value);
        // The composer hears its own new text: nothing new to tell.
        page.composerDraft('chat-ebb', 'Tide tables');
        async.flushMicrotasks();
        check(taken).equals(true);
        check(did).deepEquals(['draft Tide tables']);
        verify(
          () => api.update(
            _state(
              chatId: 'chat-ebb',
              draft: 'Tide tables',
              draftChatId: 'chat-ebb',
              draftRevision: 1,
            ),
          ),
        ).called(1);

        // Another chat opened: the composer holds that chat's draft.
        page
          ..show(_state(chatId: 'chat-flood'))
          ..composerDraft('chat-flood', 'Flood notes');
        async.flushMicrotasks();
        verify(
          () => api.update(
            _state(
              chatId: 'chat-flood',
              draft: 'Flood notes',
              draftChatId: 'chat-flood',
              draftRevision: 1,
            ),
          ),
        ).called(1);
      });
    });

    test('what the composer knows of the draft is unknown until it tells the '
        'chat shown, a cold new chat included, and again after a switch to a '
        'chat it has not told', () {
      fakeAsync((async) {
        const read = PlatformNativeChatDraftRead.read;
        const unknown = PlatformNativeChatDraftRead.unknown;
        // A new chat's id is null, as the draft's chat is before any tell.
        shownOn(page, _state());
        async.flushMicrotasks();
        verify(() => api.show(_state(draftRead: unknown))).called(1);

        page.composerDraft(null, '');
        async.flushMicrotasks();
        verify(() => api.update(_state(draftRead: read))).called(1);

        page.show(_state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        verify(() => api.update(_state(chatId: 'chat-ebb', draftRead: unknown)))
            .called(1);

        // Its read failed: the field is the person's own.
        page.composerDraft('chat-ebb', '', read: false);
        async.flushMicrotasks();
        verify(
          () => api.update(
            _state(
              chatId: 'chat-ebb',
              draftChatId: 'chat-ebb',
              draftRead: PlatformNativeChatDraftRead.unread,
            ),
          ),
        ).called(1);

        // Back to the new chat, whose draft the composer reads again.
        page.show(_state());
        async.flushMicrotasks();
        verify(
          () => api.update(_state(draftChatId: 'chat-ebb', draftRead: unknown)),
        ).called(1);
      });
    });

    test('an edit made for a chat the composer no longer holds is not '
        'taken, and still counts, so the page shows the composer\'s draft', () {
      fakeAsync((async) {
        composerChat = 'chat-flood';
        page.composerDraft('chat-flood', 'Flood notes');
        shownOn(page, _state(chatId: 'chat-flood'));
        async.flushMicrotasks();

        bool? taken;
        page
            .handOff(
              PlatformNativeChatPageHandOff(
                kind: _Kind.draft,
                chatId: 'chat-ebb',
                text: 'Late words',
                revision: 4,
              ),
            )
            .then((value) => taken = value);
        async.flushMicrotasks();

        check(taken).equals(false);
        check(did).isEmpty();
        verify(
          () => api.update(
            _state(
              chatId: 'chat-flood',
              draft: 'Flood notes',
              draftChatId: 'chat-flood',
              draftRevision: 4,
            ),
          ),
        ).called(1);
      });
    });

    test('a page shown again counts its edits from the start', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.draft,
            chatId: 'chat-ebb',
            text: 'Ebb',
            revision: 7,
          ),
        );
        async.flushMicrotasks();
        page.choose(false);
        async.flushMicrotasks();
        page.gone();

        page.choose(true);
        async.flushMicrotasks();
        verify(
          () => api.show(
            _state(
              chatId: 'chat-ebb',
              draft: 'Ebb',
              draftChatId: 'chat-ebb',
              // An edit taken says nothing of the saved draft's read; the
              // composer tells that once its bind has landed.
              draftRead: PlatformNativeChatDraftRead.unknown,
            ),
          ),
        ).called(1);
      });
    });

    test('the page\'s plus steps aside, then presses the composer\'s own '
        'once the page has gone', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        page.handOff(PlatformNativeChatPageHandOff(kind: _Kind.attach));
        async.flushMicrotasks();
        verify(() => api.dismiss(true)).called(1);
        check(did).isEmpty();
        page.gone();
        check(did).deepEquals(['attach']);
      });
    });

    test('dictation starts, stops and is cancelled with the page up', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        for (final kind in [
          _Kind.dictate,
          _Kind.stopDictation,
          _Kind.cancelDictation,
        ]) {
          page.handOff(PlatformNativeChatPageHandOff(kind: kind)).ignore();
        }
        async.flushMicrotasks();
        check(did)
            .deepEquals(['dictate', 'stop dictating', 'cancel dictating']);
        verifyNever(() => api.dismiss(any()));
      });
    });

    test('a call starts with the page up: the page steps aside only once '
        'the call shows on Flutter\'s page', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        page
            .handOff(PlatformNativeChatPageHandOff(kind: _Kind.voiceCall))
            .ignore();
        async.flushMicrotasks();
        check(did).deepEquals(['call']);
        verifyNever(() => api.dismiss(any()));
      });
    });

    test('the composer\'s dictation and its notices reach the page with the '
        'chat, and a notice already said is not said again', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        verify(() => api.show(_state(chatId: 'chat-ebb'))).called(1);

        page.composerDictation(PlatformNativeChatDictation.listening);
        async.flushMicrotasks();
        verify(
          () => api.update(
            _state(
              chatId: 'chat-ebb',
              dictation: PlatformNativeChatDictation.listening,
            ),
          ),
        ).called(1);

        page.composerNotice('Voice input is not available');
        async.flushMicrotasks();
        verify(
          () => api.update(
            _state(
              chatId: 'chat-ebb',
              dictation: PlatformNativeChatDictation.listening,
              composerNotice: 'Voice input is not available',
              composerNoticeRevision: 1,
            ),
          ),
        ).called(1);

        // The chat page builds again with the same facts: nothing new.
        page.show(_state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        verifyNever(() => api.update(any()));
      });
    });

    test('a notice\'s action (Retry for a draft not read) reaches the page, '
        'and pressed runs once, only for the notice on screen', () {
      fakeAsync((async) {
        var retried = 0;
        page.handOffs = handOffs();
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        page.composerNotice(
          'The draft could not be read',
          action: 'Retry',
          onAction: () => retried++,
        );
        async.flushMicrotasks();
        verify(
          () => api.update(
            _state(
              chatId: 'chat-ebb',
              composerNotice: 'The draft could not be read',
              composerNoticeRevision: 1,
              composerNoticeAction: 'Retry',
            ),
          ),
        ).called(1);

        Future<bool> press(int revision) => page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.composerNoticeAction,
            revision: revision,
          ),
        );
        late bool first, again;
        press(1).then((value) => first = value);
        async.flushMicrotasks();
        press(1).then((value) => again = value);
        async.flushMicrotasks();
        check(first).isTrue();
        check(again).isFalse();
        check(retried).equals(1);

        // A later notice comes while the earlier alert is still up or
        // waiting: the earlier one's Retry still runs, once.
        var saved = 0;
        page.composerNotice(
          'The draft could not be saved',
          action: 'Retry',
          onAction: () => saved++,
        );
        page.composerNotice('Voice input is not available');
        late bool earlier, later, again2;
        press(2).then((value) => earlier = value);
        async.flushMicrotasks();
        press(3).then((value) => later = value);
        async.flushMicrotasks();
        press(2).then((value) => again2 = value);
        async.flushMicrotasks();
        check(earlier).isTrue();
        check(saved).equals(1);
        check(later).isFalse();
        check(again2).isFalse();

        // Only the last few unanswered Retry buttons are kept.
        final pressed = <int>[];
        for (var i = 0; i < NativeChatPage.keptNoticeActions + 1; i++) {
          page.composerNotice(
            'Not saved',
            action: 'Retry',
            onAction: () {
              pressed.add(i);
            },
          );
        }
        late bool oldest, newest;
        press(4).then((value) => oldest = value);
        async.flushMicrotasks();
        press(4 + NativeChatPage.keptNoticeActions)
            .then((value) => newest = value);
        async.flushMicrotasks();
        check(oldest).isFalse();
        check(newest).isTrue();
        check(pressed).deepEquals([NativeChatPage.keptNoticeActions]);

        // The page gone, none is kept.
        page.composerNotice('Not read', action: 'Retry', onAction: () {});
        page.gone();
        late bool afterGone;
        press(5 + NativeChatPage.keptNoticeActions)
            .then((value) => afterGone = value);
        async.flushMicrotasks();
        check(afterGone).isFalse();
      });
    });

    test('the dictation\'s level goes to the page only while it is up, and '
        'not each repeat', () {
      fakeAsync((async) {
        when(() => api.dictationLevel(any())).thenAnswer((_) async {});
        page.dictationLevel(4);
        async.flushMicrotasks();
        verifyNever(() => api.dictationLevel(any()));

        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        page
          ..dictationLevel(4)
          ..dictationLevel(4);
        async.elapse(const Duration(milliseconds: 100));
        page.dictationLevel(6);
        async.elapse(const Duration(milliseconds: 100));
        verify(() => api.dictationLevel(4)).called(1);
        verify(() => api.dictationLevel(6)).called(1);
      });
    });

    test('a dictation to be sent goes to the page only while it is up', () {
      fakeAsync((async) {
        when(() => api.sendDictation(any())).thenAnswer((_) async {});
        page.sendDictation(() => 'Low tide?');
        async.flushMicrotasks();
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        verifyNever(() => api.sendDictation(any()));

        page.sendDictation(() => 'Low tide?');
        async.flushMicrotasks();
        verify(() => api.sendDictation('Low tide?')).called(1);
      });
    });

    test('whether a dictation is sent is asked once the page has heard that it '
        'is over, and only then', () {
      fakeAsync((async) {
        when(() => api.sendDictation(any())).thenAnswer((_) async {});
        shownOn(page, _state(chatId: 'chat-ebb'));
        page.composerDictation(PlatformNativeChatDictation.listening);
        async.flushMicrotasks();
        String? words = 'Low tide?';
        var asked = 0;
        void ends() {
          page.sendDictation(() {
            asked++;
            return words;
          });
          async.flushMicrotasks();
        }

        ends();
        check(asked).equals(0);
        final heard = Completer<void>();
        when(() => api.update(any())).thenAnswer((_) => heard.future);
        page.composerDictation(PlatformNativeChatDictation.idle);
        async.flushMicrotasks();
        check(asked).equals(0);
        // Another model was picked meanwhile.
        words = null;
        heard.complete();
        async.flushMicrotasks();
        check(asked).equals(1);
        verifyNever(() => api.sendDictation(any()));

        words = 'Low tide?';
        ends();
        check(asked).equals(2);
        verify(() => api.sendDictation('Low tide?')).called(1);

        // One the page went away before is not sent by the next.
        page.composerDictation(PlatformNativeChatDictation.listening);
        async.flushMicrotasks();
        ends();
        page
          ..pageVisible(false)
          ..composerDictation(PlatformNativeChatDictation.idle);
        async.flushMicrotasks();
        page.gone();
        page.pageVisible(true);
        async.flushMicrotasks();
        check(asked).equals(2);
      });
    });

    test('a panel action runs in place', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        page
            .handOff(
              PlatformNativeChatPageHandOff(
                kind: _Kind.attachAction,
                text: 'webSearch',
              ),
            )
            .ignore();
        async.flushMicrotasks();
        check(did).deepEquals(['panel webSearch']);
        verifyNever(() => api.dismiss(any()));
      });
    });

    test('picked files, a removal and a web page reach the composer; a pick '
        'with a name missing is refused', () async {
      page.handOffs = handOffs();
      check(
        await page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.attachFiles,
            paths: ['/tmp/a', '/tmp/b'],
            names: ['shore.png', 'dune.png'],
            images: true,
            revision: 7,
          ),
        ),
      ).isTrue();
      check(
        await page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.attachFiles,
            paths: ['/tmp/a'],
            names: [],
            revision: 7,
          ),
        ),
      ).isFalse();
      check(
        await page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.removeAttachment,
            text: 'file:/tmp/a',
          ),
        ),
      ).isTrue();
      check(await page.attachWebPage('https://example.com/tides', 7)).isNull();
      check(await page.attachWebPage('example', 7))
          .isNotNull()
          .has((refusal) => refusal.words, 'words')
          .equals('Bad');
      check(did).deepEquals([
        'attach shore.png,dune.png as photos for 7',
        'remove file:/tmp/a',
      ]);
    });

    test('pasted images reach the composer with the attach generation they '
        'were pasted in; a paste with a name or its generation missing is '
        'refused', () async {
      page.handOffs = handOffs();
      check(
        await page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.pasteImages,
            paths: ['/tmp/a', '/tmp/b'],
            names: ['pasted_1.png', 'pasted_2.png'],
            images: true,
            revision: 4,
          ),
        ),
      ).isTrue();
      check(
        await page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.pasteImages,
            paths: ['/tmp/a'],
            names: [],
            revision: 4,
          ),
        ),
      ).isFalse();
      check(
        await page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.pasteImages,
            paths: ['/tmp/a'],
            names: ['pasted_1.png'],
          ),
        ),
      ).isFalse();
      check(did).deepEquals(['paste pasted_1.png,pasted_2.png for 4']);
    });

    test('the composer\'s panel and tray reach the page, the same again '
        'sends nothing, and a picker is asked for only while it is up', () {
      fakeAsync((async) {
        when(() => api.presentPicker(any(), any(), any()))
            .thenAnswer((_) async {});
        page.presentPicker(PlatformNativeChatPicker.photos, null, 1);
        verifyNever(() => api.presentPicker(any(), any(), any()));

        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        final actions = [_action('photo')];
        final tray = [_trayItem('file:/tmp/shore.png')];
        page.composerAttach(actions, tray);
        async.flushMicrotasks();
        verify(
          () => api.update(
            _state(chatId: 'chat-ebb', attachActions: actions, tray: tray),
          ),
        ).called(1);
        page.composerAttach(
          [_action('photo')],
          [_trayItem('file:/tmp/shore.png')],
        );
        async.flushMicrotasks();
        verifyNever(() => api.update(any()));

        page.presentPicker(PlatformNativeChatPicker.files, ['txt'], 2);
        verify(
          () => api.presentPicker(PlatformNativeChatPicker.files, ['txt'], 2),
        ).called(1);
      });
    });

    test('Tool settings and MCP Content are asked of the page only while it '
        'is up, Tool settings only with something to set', () {
      fakeAsync((async) {
        when(() => api.presentToolSettings(any())).thenAnswer((_) async {});
        when(() => api.presentMcpContent()).thenAnswer((_) async {});
        final targets = [
          PlatformNativeChatValveTarget(
            function: false,
            id: 'tide-tables',
            label: 'Tide Tables',
          ),
        ];
        page
          ..presentToolSettings(targets)
          ..presentMcpContent();
        verifyNever(() => api.presentToolSettings(any()));
        verifyNever(() => api.presentMcpContent());

        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        page
          ..presentToolSettings(const [])
          ..presentToolSettings(targets)
          ..presentMcpContent();
        verify(() => api.presentToolSettings(targets)).called(1);
        verify(() => api.presentMcpContent()).called(1);
      });
    });

    test('the panel is unknown until the composer lists it, and its last '
        'list stays when the page shows again for another chat', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        verify(() => api.show(_state(chatId: 'chat-ebb'))).called(1);

        final actions = [_action('photo')];
        page.composerAttach(actions, const []);
        async.flushMicrotasks();
        page
          ..gone()
          ..show(_state(chatId: 'chat-flow'));
        async.flushMicrotasks();
        verify(
          () => api.show(_state(chatId: 'chat-flow', attachActions: actions)),
        ).called(1);

        // The composer cannot tell yet (a chat loading): the list stays.
        clearInteractions(api);
        page.composerAttach(null, const []);
        async.flushMicrotasks();
        verifyNever(() => api.update(any()));
      });
    });

    test('a step aside carries where the person was reading to Flutter\'s '
        'page, the latest message included', () {
      fakeAsync((async) {
        shownOn(page, _state(chatId: 'chat-ebb'));
        async.flushMicrotasks();

        page.handOff(
          PlatformNativeChatPageHandOff(
            kind: _Kind.stepAside,
            anchorMessageId: 'msg-reef',
            anchorOffset: -40,
          ),
        );
        async.flushMicrotasks();
        check(did).deepEquals(['read at msg-reef -40.0']);
        verify(() => api.dismiss(true)).called(1);

        page.gone();
        did.clear();
        page
          ..handOff(
            PlatformNativeChatPageHandOff(
              kind: _Kind.stepAside,
              anchorMessageId: 'msg-reef',
              anchorFraction: 0.25,
            ),
          )
          ..show(_state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        check(
          because: 'inside one long answer: how far through it, not points',
          did,
        ).deepEquals(['read 0.25 through msg-reef']);

        page.gone();
        did.clear();
        page
          ..handOff(
            PlatformNativeChatPageHandOff(
              kind: _Kind.stepAside,
              anchorAtEnd: true,
            ),
          )
          ..show(_state(chatId: 'chat-ebb'));
        async.flushMicrotasks();
        check(
          because: 'at the end both pages open at the latest message',
          did,
        ).deepEquals(['read at latest']);
      });
    });
  });

  group('hand-offs', () {
    test('a drag the drawer cannot follow is refused, and so is anything '
        'with no chat page to answer', () async {
      page.handOffs = handOffs(drags: false);
      check(
        because: 'the drawer could not show',
        await page.handOff(
          PlatformNativeChatPageHandOff(kind: _Kind.sidebarDrag),
        ),
      ).isFalse();

      page.handOffs = null;
      check(
        await page.handOff(PlatformNativeChatPageHandOff(kind: _Kind.sidebar)),
      ).isFalse();
    });

    test('read aloud and its stop act with the page up, and what the app '
        'reads and the person\'s layout reach the page', () {
      fakeAsync((async) {
        final reading = _state(
          chatId: 'chat-ebb',
          readAloudMessageId: 'a2',
          readAloud: PlatformNativeChatReadAloud.speaking,
          inlineActions: const ['delete', 'copy'],
        );
        shownOn(page, reading);
        async.flushMicrotasks();
        verify(() => api.show(reading)).called(1);

        bool? answered;
        page
            .handOff(
              PlatformNativeChatPageHandOff(
                kind: _Kind.readAloud,
                messageIds: ['a1', 'a2'],
              ),
            )
            .then((value) => answered = value);
        async.flushMicrotasks();
        check(answered).equals(true);
        page
            .handOff(
              PlatformNativeChatPageHandOff(
                kind: _Kind.readAloud,
                messageIds: ['a3'],
                version: 0,
              ),
            )
            .ignore();
        page
            .handOff(PlatformNativeChatPageHandOff(kind: _Kind.readAloud))
            .then((value) => answered = value);
        page
            .handOff(PlatformNativeChatPageHandOff(kind: _Kind.stopReadAloud))
            .ignore();
        async.flushMicrotasks();
        check(answered, because: 'nothing named to read').equals(false);
        check(did).deepEquals([
          'read a1,a2 version null',
          'read a3 version 0',
          'stop reading',
        ]);
        verifyNever(() => api.dismiss(any()));
      });
    });

    test('Computer and a copy run at once, the page staying up until what '
        'Flutter draws covers it', () {
      fakeAsync((async) {
        shownOn(page);
        async.flushMicrotasks();

        final answers = <bool>[];
        for (final request in [
          PlatformNativeChatPageHandOff(kind: _Kind.openComputer),
          PlatformNativeChatPageHandOff(kind: _Kind.openChat, chatId: 'c2'),
          // Nothing to act on: refused, nothing run.
          PlatformNativeChatPageHandOff(kind: _Kind.openChat),
        ]) {
          page.handOff(request).then(answers.add);
          async.flushMicrotasks();
        }
        check(answers).deepEquals([true, true, false]);
        check(did).deepEquals(['computer', 'open c2']);
        verifyNever(() => api.dismiss(any()));
      });
    });

    test('a copy past the loaded list opens once found, unless another chat '
        'was picked meanwhile', () {
      fakeAsync((async) {
        shownOn(page);
        async.flushMicrotasks();
        var shown = 'chat c1';
        final lookups = <Completer<Conversation?>>[];
        page.handOffs = handOffs(
          resolveChat: (_) {
            lookups.add(Completer());
            return lookups.last.future;
          },
          whereShown: () => shown,
        );
        final copy = PlatformNativeChatPageHandOff(
          kind: _Kind.openChat,
          chatId: 'c2',
        );

        page.handOff(copy).ignore();
        async.flushMicrotasks();
        lookups.last.complete(_chat('c2'));
        async.flushMicrotasks();
        check(did).deepEquals(['open c2']);

        page.handOff(copy).ignore();
        async.flushMicrotasks();
        shown = 'chat c5';
        lookups.last.complete(_chat('c2'));
        async.flushMicrotasks();
        check(
          did,
          because: 'the pick made meanwhile stays',
        ).deepEquals(['open c2']);
      });
    });

    test('Flutter\'s page holding what only it can show (a prompt, files) '
        'steps the page aside, and nothing while it is not up', () {
      fakeAsync((async) {
        shownOn(page);
        async.flushMicrotasks();

        page.flutterPageNeeded();
        page.flutterPageNeeded();
        async.flushMicrotasks();
        verify(() => api.dismiss(true)).called(1);
        page.gone();
        async.flushMicrotasks();

        page.flutterPageNeeded();
        async.flushMicrotasks();
        verifyNever(() => api.dismiss(any()));
        verify(() => api.show(any())).called(1);
      });
    });

    test('a prompt Flutter\'s page draws while the page is still on its way '
        'steps it aside once it is up', () {
      fakeAsync((async) {
        final shown = Completer<bool>();
        when(() => api.show(any())).thenAnswer((_) => shown.future);
        shownOn(page);
        async.flushMicrotasks();
        verify(() => api.show(any())).called(1);

        // Flutter's page rebuilds as it is covered, and finds a prompt.
        page.flutterPageNeeded();
        async.flushMicrotasks();
        verifyNever(() => api.dismiss(any()));

        shown.complete(true);
        async.flushMicrotasks();
        verify(() => api.dismiss(true)).called(1);
      });
    });

    test('turning the switch off takes the page away at once and forgets a '
        'step aside', () {
      fakeAsync((async) {
        shownOn(page);
        async.flushMicrotasks();
        page.handOff(PlatformNativeChatPageHandOff(kind: _Kind.stepAside));
        async.flushMicrotasks();
        page.gone();

        page.choose(false);
        async.flushMicrotasks();
        page.choose(true);
        async.flushMicrotasks();
        verify(() => api.show(any())).called(2);
      });
    });
  });
}

GoRouter _router({
  GlobalKey<NavigatorState>? navigatorKey,
  List<NavigatorObserver>? observers,
}) => GoRouter(
  navigatorKey: navigatorKey,
  observers: observers,
  initialLocation: '/chat',
  routes: [
    for (final path in ['/chat', '/notes', '/settings'])
      GoRoute(path: path, builder: (_, _) => const SizedBox()),
  ],
);

PlatformNativeChatPageState _state({
  String? chatId,
  String? title,
  String draft = '',
  String? draftChatId,
  PlatformNativeChatDraftRead? draftRead,
  int draftRevision = 0,
  String? readAloudMessageId,
  PlatformNativeChatReadAloud readAloud = PlatformNativeChatReadAloud.idle,
  List<String>? inlineActions,
  PlatformNativeChatDictation dictation = PlatformNativeChatDictation.idle,
  String? composerNotice,
  int composerNoticeRevision = 0,
  String? composerNoticeAction,
  List<PlatformKeyboardAttachmentActionConfig>? attachActions,
  List<PlatformNativeChatTrayItem> tray = const [],
  int? pasteOwner,
}) => PlatformNativeChatPageState(
  chatId: chatId,
  title: title,
  model: 'Gull 4',
  showsModel: true,
  readOnly: false,
  temporary: false,
  hermes: false,
  answering: false,
  responding: false,
  temporaryAction: PlatformNativeChatTemporaryAction.none,
  temporaryActionEnabled: true,
  computer: false,
  showsNewChat: true,
  rightToLeft: false,
  pageColor: 0xFFFFFFFF,
  pageTextColor: 0xFF000000,
  draft: draft,
  draftChatId: draftChatId,
  // Told by the composer once it names a chat; unknown before.
  draftRead:
      draftRead ??
      (draftChatId == null
          ? PlatformNativeChatDraftRead.unknown
          : PlatformNativeChatDraftRead.read),
  draftRevision: draftRevision,
  sendOnEnter: false,
  regenerates: true,
  deletes: true,
  inlineActions: inlineActions,
  readAloudMessageId: readAloudMessageId,
  readAloud: readAloud,
  readAloudUsable: true,
  dictation: dictation,
  composerNotice: composerNotice,
  composerNoticeRevision: composerNoticeRevision,
  composerNoticeAction: composerNoticeAction,
  attachActions: attachActions,
  tray: tray,
  pasteOwner: pasteOwner,
);

PlatformKeyboardAttachmentActionConfig _action(String id) =>
    PlatformKeyboardAttachmentActionConfig(
      id: id,
      label: id,
      sfSymbol: 'photo',
      section: 'attachments',
      kind: PlatformKeyboardAttachmentActionKind.command,
      enabled: true,
      selected: false,
      dismissesKeyboard: true,
    );

PlatformNativeChatTrayItem _trayItem(String key) => PlatformNativeChatTrayItem(
  key: key,
  name: 'shore.png',
  image: true,
  context: false,
  status: PlatformNativeChatTrayStatus.uploading,
  progress: 40,
);
