part of 'calendar_settings_pages_test.dart';

/// Settings as an iPhone draws it: a page's redraw ends once it is acknowledged.
final class _HeldSurface extends SettingsSurface {
  _HeldSurface(super.ref);

  /// Holds the acknowledgements of a page's redraws, while set.
  (String page, Completer<void> until)? holds;

  /// What was asked over Settings, each answered with [answer], and the pages
  /// opened from here.
  final asked = <({String title, List<String> answers})>[];
  String? answer;
  final opened = <String>[];

  /// The pages that the native sheet has: one joins them only with a redraw of a page
  /// that leads to it, and none that it lacks can be opened.
  final _known = {calendarMonthPageId};

  /// What was said where Settings is, or over the app once it closed.
  final said = <String>[];

  /// Those with a server's words in them, which can be any length.
  final foreign = <String>[];

  /// Whether the last one still means something.
  bool Function()? isMeant;

  @override
  Future<void> say(
    AppLocalizations l10n,
    String message, {
    bool isError = false,
    bool foreignWords = false,
    bool Function()? whileMeant,
  }) async {
    said.add(message);
    isMeant = whileMeant;
    if (foreignWords) foreign.add(message);
  }

  @override
  Future<String?> ask({
    required String title,
    String? message,
    required List<NativeSheetAlertAction> actions,
  }) async {
    asked.add((title: title, answers: [for (final a in actions) a.label]));
    return answer;
  }

  @override
  Future<bool> openDetail(String detailId) async {
    if (!_known.contains(detailId)) return false;
    opened.add(detailId);
    return true;
  }

  @override
  Future<bool> applyDetailPatch({
    required String detailId,
    required List<NativeSheetItemConfig> items,
    List<NativeSheetSectionConfig> sections = const [],
    String? title,
    String? subtitle,
    bool clearSubtitle = false,
    List<NativeSheetDetailConfig> detailSheets = const [],
    NativeSheetDetailConfig? whole,
  }) async {
    if (_known.contains(detailId)) {
      _known.addAll(detailSheets.map((page) => page.id));
    }
    final held = holds?.$1 == detailId ? holds?.$2 : null;
    final shown = await super.applyDetailPatch(
      detailId: detailId,
      items: items,
      sections: sections,
      title: title,
      subtitle: subtitle,
      clearSubtitle: clearSubtitle,
      detailSheets: detailSheets,
      whole: whole,
    );
    await held?.future;
    return shown;
  }
}

void _newEventCases() {
  group('of a new event', () {
    final newEditor = calendarEditorPageId(calendarNewEventKey);
    String field(String name, [String key = calendarNewEventKey]) =>
        calendarEditorRowId(name, key);
    late _HeldSurface surface;
    late Completer<void> hold;

    /// "Seed swap" saved, and not answered yet.
    Future<_Rig> saved(WidgetTester tester, {String over = Routes.chat}) async {
      final rig = await _open(
        tester,
        location: over,
        surface: (ref) => surface = _HeldSurface(ref),
      );
      await rig.open(newEditor);
      await rig.change(field('title'), 'Seed swap');
      hold = rig.wire.holdWrites = Completer<void>();
      await rig.change(field('save'), true);
      return rig;
    }

    String page(_Rig rig) => rig
        .rows(calendarMonthPageId)
        .singleWhere((row) => row.title == 'Seed swap')
        .id;
    String id(_Rig rig) => rig.container
        .read(calendarAgendaProvider)
        .value!
        .items
        .whereType<CalendarEventModel>()
        .singleWhere((event) => event.title == 'Seed swap')
        .id;
    Future<void> answer(_Rig rig, {bool refused = false}) async {
      rig.wire.rejectWrites = refused ? (status: 422, detail: 'No room') : null;
      hold.complete();
      await rig._settle(Future<void>.value());
      rig.wire
        ..rejectWrites = null
        ..holdWrites = null;
    }

    testWidgets('closes with Save, and the month has it before the server, and '
        'its open page stays', (tester) async {
      final rig = await saved(tester);
      expect(rig.closed, [newEditor]);
      final event = page(rig);
      await rig.open(event);
      await answer(rig);
      expect(page(rig), event);
      expect(rig.closed, [newEditor]);
      expect(rig.titles(event), contains('Seed swap'));
      expect(rig.titles(event), isNot(contains(_l10n.calendarEventGone)));
      expect(rig.wire.writes, hasLength(1));
      expect(surface.asked, isEmpty);
    });

    for (final seen in [true, false]) {
      testWidgets(
        'leads back to it in Settings once refused, apart from one '
        'begun since, its page ${seen ? 'open and then closed' : 'never opened'}',
        (tester) async {
          final rig = await saved(tester);
          final event = page(rig);
          final own = calendarEditorKey(id(rig));
          if (seen) await rig.open(event);
          await rig.open(newEditor);
          await rig.change(field('title'), 'Bulb hunt');
          surface.answer = 'edit';
          await answer(rig, refused: true);

          expect(rig.titles(calendarMonthPageId), isNot(contains('Seed swap')));
          expect(rig.closed, [newEditor, if (seen) event]);
          expect(surface.asked.single.title, contains('No room'));
          expect(surface.asked.single.answers, [
            _l10n.ok,
            _l10n.calendarNewEventTitle,
          ]);
          final again = calendarEditorPageId(own);
          expect(surface.opened, [again]);
          expect(rig.row(newEditor, field('title')).value, 'Bulb hunt');
          await rig.open(again);
          expect(rig.page(again).title, _l10n.calendarNewEventTitle);
          expect(rig.page(again).edited, isTrue);
          expect(rig.row(again, field('title', own)).value, 'Seed swap');

          await rig.change(field('save', own), true);
          expect(
            rig.wire.events.where((event) => event['title'] == 'Seed swap'),
            hasLength(1),
          );
        },
      );
    }

    testWidgets('that is being changed as it is refused is made from there', (
      tester,
    ) async {
      final rig = await saved(tester);
      final event = page(rig);
      final own = calendarEditorKey(id(rig));
      await rig.open(event);
      await rig.open(calendarEditorPageId(own));
      await rig.change(field('title', own), 'Seed fair');
      await answer(rig, refused: true);
      expect(rig.closed, [newEditor]);
      expect(rig.titles(event), contains(_l10n.calendarEventGone));

      await rig.change(field('save', own), true);
      expect(rig.closed, [newEditor, event]);
      expect(rig.wire.writes.last.uri.path, endsWith('/events/create'));
      expect(rig.titles(calendarMonthPageId), contains('Seed fair'));
    });

    testWidgets("is told of over the app once Settings closed, with the app's "
        'own form behind the notice', (tester) async {
      final rig = await saved(tester, over: Routes.calendar);
      rig.module.settingsClosed();
      rig.wire.rejectWrites = (status: 422, detail: 'No room');
      hold.complete();
      await tester.pumpAndSettle();
      expect(surface.asked, isEmpty);
      await tester.tap(find.text(_l10n.calendarNewEventTitle));
      await tester.pumpAndSettle();
      expect(find.text('Seed swap'), findsOneWidget);
    });
  });
}
