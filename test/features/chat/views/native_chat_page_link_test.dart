import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/native_chat_page_link.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_chat_page.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart'
    show ConduitNativeToolbarMenuItem;
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockPageApi extends Mock implements NativeChatPageHostApi {}

/// Stands for a prompt or an approval waiting in the composer.
final _waiting = NotifierProvider<_Waiting, bool>(_Waiting.new);

class _Waiting extends Notifier<bool> {
  @override
  bool build() => false;

  void arrive() => state = true;
}

class _Composer implements NativeComposerPort {
  @override
  bool holdsMentions = false;

  @override
  bool applyDraft(String? chatId, String text) => true;

  @override
  void openAttachments() {}

  @override
  void startDictation() {}

  @override
  void stopDictation() {}

  @override
  Future<void> cancelDictation() async {}

  @override
  void sendStarted(int send) {}

  @override
  void sendSettled(int send, bool accepted) {}

  @override
  List<PlatformKeyboardAttachmentActionConfig>? attachActions(
    T Function<T>(ProviderListenable<T> provider) read,
  ) => const [];

  @override
  void runAttachAction(String id) {}
}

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
        draft: '',
        draftRead: PlatformNativeChatDraftRead.unknown,
        draftRevision: 0,
        sendOnEnter: false,
        regenerates: false,
        deletes: false,
        readAloud: PlatformNativeChatReadAloud.idle,
        readAloudUsable: false,
        dictation: PlatformNativeChatDictation.idle,
        composerNoticeRevision: 0,
        attachActions: const [],
        tray: const [],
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
      applyDraft: (_, _) => false,
      openAttachments: () {},
      startDictation: () {},
      stopDictation: () {},
      cancelDictation: () {},
      sendStarted: (_) {},
      sendSettled: (_, _) {},
      runAttachAction: (_) {},
      attachActionNeedsStandardPage: (_) => false,
      attachFiles: (_, _, _, _) {},
      removeAttachment: (_) {},
      attachWebPage: (_, _) async => null,
      readAloud: (_, _) => false,
      stopReadAloud: () {},
      keepReadingPosition: (_) {},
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
    sendOnEnter: false,
    regenerates: true,
    deletes: true,
    inlineActions: null,
    readAloudMessageId: null,
    readAloud: PlatformNativeChatReadAloud.idle,
    readAloudUsable: true,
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
    fakeAsync((async) {
      final linked = link()..pageVisible(true);
      linked.moreListed([item('Pin'), item('Delete', enabled: false)], null);
      linked.update(chosen: true, facts: facts);
      async.flushMicrotasks();
      final revision = told().moreRevision;
      linked
        ..runMoreItem(1, revision)
        ..runMoreItem(0, revision)
        ..runMoreItem(5, revision);
      check(ran).deepEquals(['Pin']);
    });
  });

  test(
    'an item picked from a menu the bar has since replaced does not run',
    () {
      fakeAsync((async) {
        final linked = link()..pageVisible(true);
        linked.moreListed([item('Pin'), item('Rename')], 'chat-ebb');
        linked.update(chosen: true, facts: facts);
        async.flushMicrotasks();
        final picked = told().moreRevision;
        // Another chat opened while the page slid away: the same labels, its
        // own actions.
        linked.moreListed([item('Pin'), item('Rename')], 'chat-flood');
        linked.update(chosen: true, facts: facts);
        async.flushMicrotasks();
        linked.runMoreItem(0, picked);
        check(ran).isEmpty();
        final current =
            verify(() => api.update(captureAny())).captured.single
                as PlatformNativeChatPageState;
        linked.runMoreItem(0, current.moreRevision);
        check(ran).deepEquals(['Pin']);
      });
    },
  );

  test('a bar that lists its menu more than once a build (a narrow phone at '
      'a large text size) keeps one revision while the menu it ends with '
      'stays the same, and a pick from it runs', () {
    fakeAsync((async) {
      final linked = link()..pageVisible(true);
      void build() {
        linked
          ..moreListed([item('Pin'), item('Rename')], 'chat-ebb')
          ..moreListed([item('Choose Model'), item('Pin')], 'chat-ebb')
          ..update(chosen: true, facts: facts);
      }

      build();
      async.flushMicrotasks();
      final first = told();
      check(first.moreItems.map((item) => item.label))
          .deepEquals(['Choose Model', 'Pin']);

      build();
      async.flushMicrotasks();
      verifyNever(() => api.update(any()));
      linked.runMoreItem(1, first.moreRevision);
      check(ran).deepEquals(['Pin']);
    });
  });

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

  test('a draft with a picked model or skill in it is the standard '
      'composer\'s: the page steps aside as it arrives', () {
    fakeAsync((async) {
      final linked = link()..pageVisible(true);
      linked.update(chosen: true, facts: facts);
      async.flushMicrotasks();
      final composer = _Composer();
      linked.composer = composer;

      linked.composerDraft('chat-ebb', 'Ask about tides');
      async.flushMicrotasks();
      verifyNever(() => api.dismiss(any()));

      composer.holdsMentions = true;
      linked.composerDraft('chat-ebb', 'Ask @Gull 4 about tides');
      async.flushMicrotasks();
      verify(() => api.dismiss(true)).called(1);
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

    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(page(false));
    focus.requestFocus();
    await tester.pump();
    check(focus.hasFocus).isTrue();
    final field = tester.state(find.byType(EditableText));
    // A field's draft is its value to VoiceOver.
    check(find.semantics.byValue('half a question').evaluate()).isNotEmpty();

    await tester.pumpWidget(page(true));
    check(focus.hasFocus).isFalse();
    check(find.byType(TextField).hitTestable().evaluate()).isEmpty();
    check(find.semantics.byValue('half a question').evaluate()).isEmpty();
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
    check(find.semantics.byValue('half a question').evaluate()).isNotEmpty();
    semantics.dispose();
  });

  testWidgets('a prompt that reaches the page after it is covered steps the '
      'native page aside, although what the cover hides hears nothing', (
    tester,
  ) async {
    final linked = link()..pageVisible(true);
    linked.update(chosen: true, facts: facts);
    await tester.pump();
    check(linked.covered).isTrue();

    var composerBuilds = 0;
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: NativeChatPageCover(
            covered: linked.covered,
            color: const Color(0xFF102030),
            link: linked,
            needsFlutter: (ref) => ref.watch(_waiting),
            child: Consumer(
              builder: (context, ref, _) {
                ref.watch(_waiting);
                composerBuilds++;
                return const SizedBox();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    verifyNever(() => api.dismiss(any()));

    container.read(_waiting.notifier).arrive();
    await tester.pump();
    verify(() => api.dismiss(true)).called(1);
    check(
      because: 'Riverpod pauses watches under a TickerMode that is off',
      composerBuilds,
    ).equals(1);
  });

  test('the tray as the page shows it: names, states and progress in tens, '
      'a local image\'s file for its thumbnail, never contents', () {
    final items = nativeTrayItems(
      [
        FileUploadState(
          file: File('/tmp/conduit-native-picks/u-shore.png'),
          fileName: 'shore.png',
          fileSize: 2048,
          progress: 0.47,
          status: FileUploadStatus.uploading,
          isImage: true,
          base64DataUrl: 'data:image/png;base64,AAAA',
        ),
        FileUploadState(
          file: File('remote://file-9'),
          fileName: 'tides.pdf',
          fileSize: 10,
          progress: 1,
          status: FileUploadStatus.completed,
          fileId: 'file-9',
          isImage: false,
        ),
        FileUploadState(
          file: File('/tmp/conduit-native-picks/u-notes.txt'),
          fileName: 'notes.txt',
          fileSize: 12,
          progress: 1,
          status: FileUploadStatus.completed,
          isImage: false,
        ),
        FileUploadState(
          file: File('remote://image-3'),
          fileName: 'dune.png',
          fileSize: 10,
          progress: 0,
          status: FileUploadStatus.failed,
          error: 'Upload failed',
          isImage: true,
        ),
      ],
      const [
        ChatContextAttachment(
          id: 'ctx-1',
          type: ChatContextAttachmentType.web,
          displayName: 'Tide tables',
          content: 'long page text',
        ),
      ],
      hermesFilesOnly: 'Files only in Hermes chats',
    );
    check(items).deepEquals([
      PlatformNativeChatTrayItem(
        key: 'file:/tmp/conduit-native-picks/u-shore.png',
        name: 'shore.png',
        size: 2048,
        image: true,
        context: false,
        status: PlatformNativeChatTrayStatus.uploading,
        progress: 40,
        thumbnailPath: '/tmp/conduit-native-picks/u-shore.png',
      ),
      PlatformNativeChatTrayItem(
        key: 'file:remote://file-9',
        name: 'tides.pdf',
        size: 10,
        image: false,
        context: false,
        status: PlatformNativeChatTrayStatus.completed,
      ),
      // Uploaded but no id yet: no send can take it.
      PlatformNativeChatTrayItem(
        key: 'file:/tmp/conduit-native-picks/u-notes.txt',
        name: 'notes.txt',
        size: 12,
        image: false,
        context: false,
        status: PlatformNativeChatTrayStatus.pending,
      ),
      PlatformNativeChatTrayItem(
        key: 'file:remote://image-3',
        name: 'dune.png',
        size: 10,
        image: true,
        context: false,
        status: PlatformNativeChatTrayStatus.failed,
        error: 'Upload failed',
      ),
      PlatformNativeChatTrayItem(
        key: 'context:ctx-1',
        name: 'Tide tables',
        image: false,
        context: true,
        status: PlatformNativeChatTrayStatus.completed,
      ),
    ]);
  });
}
