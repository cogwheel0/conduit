import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/native_chat_page_link.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_chat_page.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart'
    show ConduitNativeToolbarMenuItem;
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockPageApi extends Mock implements NativeChatPageHostApi {}

void main() {
  setUpAll(
    () => registerFallbackValue(
      PlatformNativeChatPageState(
        model: '',
        showsModel: false,
        readOnly: false,
        temporary: false,
        hermes: false,
        answering: false,
        moreItems: const [],
        moreRevision: 0,
        rightToLeft: false,
        pageColor: 0,
        pageTextColor: 0,
      ),
    ),
  );

  late _MockPageApi api;
  late NativeChatPage page;
  late List<String> ran;

  setUp(() {
    api = _MockPageApi();
    when(() => api.show(any())).thenAnswer((_) async => true);
    when(() => api.update(any())).thenAnswer((_) async {});
    when(() => api.dismiss(any())).thenAnswer((_) async {});
    page = NativeChatPage(api: api);
    ran = [];
  });

  NativeChatPageLink link() => NativeChatPageLink(
    page: page,
    onCoveredChanged: () {},
    handOffs: (link) => NativeChatPageHandOffs(
      openSidebar: () {},
      dragSidebar: () => false,
      pickModel: () {},
      newChat: () {},
      openSettings: () {},
      runMoreItem: link.runMoreItem,
    ),
  );

  ConduitNativeToolbarMenuItem item(String label, {bool enabled = true}) =>
      ConduitNativeToolbarMenuItem(
        label: label,
        enabled: enabled,
        onSelected: () => ran.add(label),
      );

  const facts = NativeChatFacts(
    chatId: 'chat-ebb',
    title: 'Tide tables',
    model: 'Gull 4',
    showsModel: true,
    readOnly: false,
    temporary: false,
    hermes: false,
    answering: false,
    rightToLeft: false,
    languageTag: 'en',
    pageColor: 0xFFFFFFFF,
    pageTextColor: 0xFF000000,
  );

  PlatformNativeChatPageState told() =>
      verify(() => api.show(captureAny())).captured.single
          as PlatformNativeChatPageState;

  test('the page is told the open chat with the top bar\'s More menu, whose '
      'revision changes with its items or its chat, and only then', () {
    fakeAsync((async) {
      final linked = link()..pageVisible(true);
      linked.moreListed([item('Pin'), item('Rename')], 'chat-ebb');
      linked.update(chosen: true, facts: facts);
      async.flushMicrotasks();
      final first = told();
      check(first.chatId).equals('chat-ebb');
      check(first.title).equals('Tide tables');
      check(first.moreItems.map((item) => item.label))
          .deepEquals(['Pin', 'Rename']);

      linked.moreListed([item('Pin'), item('Rename')], 'chat-ebb');
      linked.update(chosen: true, facts: facts);
      async.flushMicrotasks();
      verifyNever(() => api.update(any()));

      // The same labels for another chat act on that chat.
      linked.moreListed([item('Pin'), item('Rename')], 'chat-flood');
      linked.update(chosen: true, facts: facts);
      async.flushMicrotasks();
      final second =
          verify(() => api.update(captureAny())).captured.single
              as PlatformNativeChatPageState;
      check(second.moreRevision).not((it) => it.equals(first.moreRevision));

      linked.moreListed([item('Unpin'), item('Rename')], 'chat-flood');
      linked.update(chosen: true, facts: facts);
      async.flushMicrotasks();
      final third =
          verify(() => api.update(captureAny())).captured.single
              as PlatformNativeChatPageState;
      check(third.moreRevision).not((it) => it.equals(second.moreRevision));
    });
  });

  test('an item runs as the top bar would, and a disabled one does not', () {
    final linked = link();
    linked.moreListed([item('Pin'), item('Delete', enabled: false)], null);
    // The first menu listed is revision 1.
    linked
      ..runMoreItem(1, 1)
      ..runMoreItem(0, 1)
      ..runMoreItem(5, 1);
    check(ran).deepEquals(['Pin']);
  });

  test(
    'an item picked from a menu the bar has since replaced does not run',
    () {
      final linked = link();
      linked.moreListed([item('Pin'), item('Rename')], 'chat-ebb');
      // Another chat opened while the page slid away: the same labels, its
      // own actions.
      linked.moreListed([item('Pin'), item('Rename')], 'chat-flood');
      linked.runMoreItem(0, 1);
      check(ran).isEmpty();
      linked.runMoreItem(0, 2);
      check(ran).deepEquals(['Pin']);
    },
  );

  test('not chosen, nothing is told; a later page takes over and the earlier '
      'one going leaves it be', () {
    fakeAsync((async) {
      final earlier = link()..pageVisible(true);
      earlier.update(chosen: false, facts: facts);
      async.flushMicrotasks();
      verifyNever(() => api.show(any()));

      final later = link()..pageVisible(true);
      earlier.dispose();
      later.update(chosen: true, facts: facts);
      async.flushMicrotasks();
      verify(() => api.show(any())).called(1);
      check(later.covered).isTrue();
      check(earlier.covered).isFalse();
    });
  });

  testWidgets('a covered page draws only its plain colour: nothing in it is '
      'hit, heard or focused, and its state is kept', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final controller = TextEditingController(text: 'half a question');
    addTearDown(controller.dispose);
    Widget page(bool covered) => MaterialApp(
      home: NativeChatPageCover(
        covered: covered,
        color: const Color(0xFF102030),
        child: Scaffold(
          body: TextField(focusNode: focus, controller: controller),
        ),
      ),
    );

    await tester.pumpWidget(page(false));
    focus.requestFocus();
    await tester.pump();
    check(focus.hasFocus).isTrue();
    final field = tester.state(find.byType(EditableText));

    await tester.pumpWidget(page(true));
    check(focus.hasFocus).isFalse();
    check(find.byType(TextField).hitTestable().evaluate()).isEmpty();
    check(find.bySemanticsLabel('half a question').evaluate()).isEmpty();
    check(
      tester
          .widget<ColoredBox>(
            find
                .descendant(
                  of: find.byType(NativeChatPageCover),
                  matching: find.byType(ColoredBox),
                )
                .first,
          )
          .color,
    ).equals(const Color(0xFF102030));

    await tester.pumpWidget(page(false));
    check(tester.state(find.byType(EditableText))).identicalTo(field);
    check(controller.text).equals('half a question');
  });
}
