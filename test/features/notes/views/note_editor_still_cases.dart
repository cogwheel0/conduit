part of 'note_editor_permissions_test.dart';

/// A notice that comes while a note is open moves no line of it.
void _stillCases({
  required AppDatabase Function() db,
  required Future<void> Function(Map<String, dynamic> note) store,
  required Future<Object?> Function(
    WidgetTester tester,
    _DetailApi api, {
    bool nativeIOS26,
  })
  pump,
}) {
  final md = [for (var i = 0; i < 40; i++) 'Line $i of the walk'].join('\n\n');
  final notice = find.byKey(const ValueKey<String>('note-access-notice'));
  final text = find.byType(FleatherEditor);

  for (final offset in [0.0, 300.0]) {
    testWidgets('why a change was refused lies over the page: the text stays, '
        'scrolled by $offset, and its end comes clear of it', (tester) async {
      final api = _DetailApi(detail: _noteJson(writeAccess: true, md: md));
      await store(_noteJson(writeAccess: true, md: md));
      await pump(tester, api);
      final top = tester.getTopLeft(text);
      await tester.dragFrom(const Offset(400, 400), Offset(0, -offset));
      await tester.pumpAndSettle();
      expect(top.dy - tester.getTopLeft(text).dy, offset == 0 ? 0 : greaterThan(200));
      expect(notice, findsNothing);

      tester
          .widget<FleatherEditor>(text)
          .controller
          .replaceText(0, 0, 'unsaved ');
      await tester.pump();
      final before = tester.getTopLeft(text);
      await db().notesDao.storeNoteAccessProjection(
        'note-1',
        writeAccess: false,
      );
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 50));
      expect(notice, findsOneWidget);
      expect(tester.getTopLeft(text), before);
      expect(
        tester.getRect(notice).bottom,
        lessThan(tester.getSize(find.byType(NoteEditorPage)).height),
      );
      final discard = find.byKey(const ValueKey<String>('note-discard-draft'));
      expect(discard.hitTestable(), findsOneWidget);

      await tester.dragFrom(const Offset(400, 300), const Offset(0, -9000));
      await tester.pumpAndSettle();
      final end = tester.getRect(text);
      expect(end.bottom, lessThanOrEqualTo(tester.getRect(notice).top));

      // Answered, it says only that the note can be read, and the text stays again.
      await tester.tap(discard);
      await tester.pumpAndSettle();
      expect(discard, findsNothing);
      expect(tester.getRect(text), end);
    });
  }

  testWidgets('a note that opens with words its server refused keeps its text '
      'where it first shows, also once they are discarded', (tester) async {
    final detail = _noteJson(writeAccess: false, md: md);
    await store(detail);
    await db().update(db().notes).write(
      const NotesCompanion(dirtyData: Value(true)),
    );
    final tops = <double>{};
    void look() {
      if (text.evaluate().isNotEmpty) tops.add(tester.getTopLeft(text).dy);
    }

    tester.binding.addPersistentFrameCallback((_) => scheduleMicrotask(look));
    await pump(tester, _DetailApi(detail: detail));
    final discard = find.byKey(const ValueKey<String>('note-discard-draft'));
    expect(discard.hitTestable(), findsOneWidget);
    await tester.tap(discard);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(discard, findsNothing);
    expect(notice, findsOneWidget);
    expect(tester.getTopLeft(text).dy, greaterThan(0));
    expect(tops, hasLength(1));
  });

  testWidgets('a try that failed is no more said once its words are taken', (
    tester,
  ) async {
    final detail = _noteJson(writeAccess: false, md: md);
    await store(detail);
    await db().update(db().notes).write(
      const NotesCompanion(dirtyData: Value(true)),
    );
    final api = _DetailApi(detail: detail);
    await pump(tester, api);
    final failed = find.text(
      AppLocalizations.of(
        tester.element(find.byType(NoteEditorPage)),
      )!.errorMessage,
    );
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    api.detailError = StateError('not reached');
    await tester.tap(find.byKey(const ValueKey<String>('note-discard-draft')));
    await settle();
    expect(failed, findsOneWidget);

    api.detailError = null;
    for (final writeAccess in [true, false]) {
      api.detail = _noteJson(writeAccess: writeAccess, md: md);
      await db().notesDao.storeNoteAccessProjection(
        'note-1',
        writeAccess: writeAccess,
      );
      await settle();
      expect(notice, writeAccess ? findsNothing : findsOneWidget);
    }
    expect(
      find.byKey(const ValueKey<String>('note-discard-draft')),
      findsOneWidget,
    );
    expect(failed, findsNothing);
  });

  testWidgets('each page of a note has the notice in a place of its own, and '
      'says nothing of what failed on another', (tester) async {
    final detail = _noteJson(
      writeAccess: false,
      md: md,
      pages: [
        for (final id in ['main', 'p2', 'p3'])
          {
            'id': id,
            'title': id,
            'content': {'md': md, 'html': '', 'json': null},
          },
      ],
    );
    await store(detail);
    final row = (await db().notesDao.getNote('note-1'))!;
    await db().update(db().notes).write(
      NotesCompanion(
        dirtyData: const Value(true),
        data: Value(
          jsonEncode({
            ...decodeJsonMap(row.data),
            kNoteDirtyPagesKey: ['p2', 'p3'],
          }),
        ),
      ),
    );
    final api = _DetailApi(detail: detail);
    await pump(tester, api);
    final discard = find.byKey(const ValueKey<String>('note-discard-draft'));
    final failed = find.text(
      AppLocalizations.of(
        tester.element(find.byType(NoteEditorPage)),
      )!.errorMessage,
    );
    void expectLow(bool low) {
      expect(discard, low ? findsOneWidget : findsNothing);
      expect(
        tester.getTopLeft(notice).dy > tester.getTopLeft(text).dy,
        low,
      );
      expect(failed, findsNothing);
    }

    Future<void> goTo(String page) async {
      await tester.tap(find.byKey(const ValueKey<String>('note-page-chip')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey<String>('note-page-$page')));
      await tester.pumpAndSettle();
    }

    expectLow(false);
    await goTo('p2');
    expectLow(true);
    api.detailError = StateError('not reached');
    await tester.tap(discard);
    await tester.pumpAndSettle();
    expect(failed, findsOneWidget);
    await goTo('p3');
    expectLow(true);
    await goTo('main');
    expectLow(false);
  });

  testWidgets('what failed on a page is not said on the main one once a sync '
      'takes that page away', (tester) async {
    Map<String, dynamic> note(List<String> pages) => _noteJson(
      writeAccess: false,
      md: pages.length == 1 ? '${pages.single}\n\n$md' : md,
      pages: [
        for (final id in pages)
          {
            'id': id,
            'title': id,
            'content': {'md': '$id\n\n$md', 'html': '', 'json': null},
          },
      ],
    );
    // Both hold words that the server refused.
    Future<void> keep(List<String> pages) async {
      await store(note(pages));
      final row = (await db().notesDao.getNote('note-1'))!;
      await db().update(db().notes).write(
        NotesCompanion(
          dirtyData: const Value(true),
          data: Value(
            jsonEncode({...decodeJsonMap(row.data), kNoteDirtyPagesKey: pages}),
          ),
        ),
      );
    }

    await keep(['main', 'p2']);
    final api = _DetailApi(detail: note(['main', 'p2']));
    await pump(tester, api);
    await tester.tap(find.byKey(const ValueKey<String>('note-page-chip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('note-page-p2')));
    await tester.pumpAndSettle();
    final failed = find.text(
      AppLocalizations.of(
        tester.element(find.byType(NoteEditorPage)),
      )!.errorMessage,
    );
    final discard = find.byKey(const ValueKey<String>('note-discard-draft'));
    api.detailError = StateError('not reached');
    await tester.tap(discard);
    await tester.pumpAndSettle();
    expect(failed, findsOneWidget);

    await keep(['main']);
    unawaited(
      tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh(),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<FleatherEditor>(text).controller.document.toPlainText(),
      startsWith('main'),
    );
    expect(discard, findsOneWidget);
    expect(failed, findsNothing);
  });

  testWidgets('in a low page with large text the words of a notice scroll, and '
      'its buttons are in sight', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 300);
    tester.platformDispatcher.textScaleFactorTestValue = 3;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final detail = _noteJson(writeAccess: false, md: md);
    await store(detail);
    await db().update(db().notes).write(
      const NotesCompanion(dirtyData: Value(true)),
    );
    final api = _DetailApi(detail: detail);
    await pump(tester, api);
    for (final button in ['note-save-as-own', 'note-discard-draft']) {
      expect(find.byKey(ValueKey<String>(button)).hitTestable(), findsOneWidget);
    }
    api.detailError = StateError('not reached');
    await tester.tap(find.byKey(const ValueKey<String>('note-discard-draft')));
    await tester.pumpAndSettle();
    final failed = find.text(
      AppLocalizations.of(
        tester.element(find.byType(NoteEditorPage)),
      )!.errorMessage,
    );
    expect(failed.hitTestable(), findsOneWidget);
    final card = tester.getRect(notice);
    expect(card.top, greaterThanOrEqualTo(56));
    final words = tester.state<ScrollableState>(
      find.descendant(of: notice, matching: find.byType(Scrollable)),
    );
    expect(words.position.extentAfter, greaterThan(0));
    await tester.dragFrom(
      card.topCenter + const Offset(0, 20),
      const Offset(0, -900),
    );
    await tester.pumpAndSettle();
    expect(words.position.extentAfter, 0);
    expect(tester.getRect(notice), card);
  });

  for (final (what, native, focus) in [
    ('the buttons', false, null),
    ('the formatting bar', false, text),
    (
      'the edge, with only the title being written on iOS 26',
      true,
      find.text('Shared note'),
    ),
  ]) {
    testWidgets('that a note is gone is said above $what', (tester) async {
      if (native) {
        stubNativePlatformViews();
        PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
        PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
        PlatformUiCapabilities.debugNativeIOS26Override = true;
        addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      }
      const edge = 34.0;
      tester.view.padding = FakeViewPadding(
        bottom: edge * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetPadding);
      final note = _noteJson(writeAccess: true, owner: 'alice', md: md);
      await store(note);
      await pump(tester, _DetailApi(detail: note), nativeIOS26: native);
      if (focus != null) {
        native
            ? await tester.tap(focus.first)
            : await tester.tapAt(const Offset(400, 300));
        await tester.pump(const Duration(milliseconds: 400));
      }
      await db().notesDao.letGoneNoteGo('note-1', accountId: 'alice');
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final docked = switch (focus) {
        null => tester.getRect(find.byType(NoteFloatingActions)).top,
        _ when native =>
          tester.getSize(find.byType(NoteEditorPage)).height - edge,
        _ => tester.getRect(find.byType(FleatherToolbar)).top,
      };
      expect(tester.getRect(notice).bottom, lessThanOrEqualTo(docked));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    }, variant: TargetPlatformVariant.only(
      native ? TargetPlatform.iOS : TargetPlatform.android,
    ));
  }

  testWidgets('that a note can only be read is above it from the opening on', (
    tester,
  ) async {
    await store(_noteJson(writeAccess: false, md: md));
    await pump(tester, _DetailApi(detail: _noteJson(writeAccess: false, md: md)));
    expect(
      tester.getRect(notice).bottom,
      lessThanOrEqualTo(tester.getTopLeft(text).dy),
    );
  });
}
