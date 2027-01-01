import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart'
    show automationsAvailableProvider;
import 'package:conduit_core/features/calendar/calendar_agenda_layout.dart';
import 'package:conduit_core/features/calendar/calendar_draft.dart';
import 'package:conduit_core/features/calendar/calendar_event_actions.dart';
import 'package:conduit_core/features/automations/models/automation.dart'
    show AutomationDestinationKind;
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/utils/native_sheet_utils.dart'
    show buildNativeLoadingDetail;
import '../../../shared/services/navigation_service.dart';
import '../../calendar/calendar_text.dart';
import '../../calendar/views/calendar_event_editor.dart'
    show showCalendarEventEditor, tellCalendarEventNotSaved;
import '../../calendar/views/calendar_format.dart'
    show calendarErrorText, calendarRefusedText;
import '../../navigation/providers/conversation_selection_provider.dart';
import '../../navigation/providers/sidebar_providers.dart';
import '../../workspace/widgets/workspace_access_grants.dart';
import '../settings_controller.dart';
import '../settings_page_module.dart';
import '../settings_pages.dart';
import 'calendar_page_ids.dart';
import 'calendar_settings_page_builders.dart';

/// An event's page as it stands.
final class _EventView {
  _EventView(this.event);

  /// As the agenda has it: with a change that was refused since, as it was before.
  CalendarEventModel event;
  CalendarEventModel? fresh;

  /// Counts the reads of it: an older one's answer that comes late says nothing any
  /// more.
  int reads = 0;
  CalendarEventDetail detail = CalendarEventDetail.skipped;
  final replies = CalendarReplies();

  /// A change of the event is on its way.
  bool changing = false;

  CalendarEventState snapshot(CalendarAgendaData? data) => CalendarEventState(
    event: event,
    fresh: fresh,
    detail: detail,
    data: data,
    answered: replies.answered,
  );
  String? error;
}

/// An event editor as it stands.
final class _Editor {
  _Editor(this.key, this.since);

  final String key;

  /// The row changes already queued as this visit began: any of them was
  /// made on an earlier editor under the same key.
  final int since;
  CalendarEventDraft? draft;

  /// The draft as the editor opened, which a new event is compared with to
  /// tell whether anything was changed.
  CalendarEventDraft? opened;
  String? loadFailure;
  final names = <String, String>{};
  bool titleTouched = false;
  bool saveAttempted = false;

  /// Whether the editor page was last drawn as edited.
  bool shownEdited = false;
}

/// The page adding people to an editor's event, as it stands.
final class _People {
  _People(this.key);

  final String key;
  String query = '';
  List<WorkspacePrincipalPreview>? results;
  bool failed = false;

  /// Counts searches, so only the newest one's answer is shown.
  int searches = 0;
}

/// The Calendar of Settings: the month page with the chosen day's agenda,
/// an event's page and editor, the people added to an event, and the
/// calendars, which ones show, the default, and a new one.
///
/// The native iOS sheet draws these pages; where Flutter draws Settings,
/// Settings's Calendar row opens the Flutter calendar instead.
///
/// The month page's visit holds the account it opened for, and every action
/// is sent for it alone: an answer that arrives after the account changed,
/// or after the page was left, changes nothing on screen and opens nothing.
class CalendarSettingsPages extends SettingsPageModule {
  CalendarSettingsPages(this._ref);

  final Ref _ref;
  AppLocalizations? _l10n;

  /// The account the month page's visit is for; null between visits.
  CalendarOwner? _owner;
  CalendarWallTime? _month;
  CalendarWallTime? _selectedDay;
  String? _failure;

  /// Counts loads, so only the newest one's failure is said.
  int _loads = 0;
  ProviderSubscription<AsyncValue<CalendarAgendaData>>? _following;
  bool _redrawQueued = false;

  final _events = <String, _EventView>{};
  final _editors = <String, _Editor>{};
  final _people = <String, _People>{};
  bool _calendarsShown = false;
  String? _calendarsError;
  CalendarNewState? _newCalendar;

  /// The controls queued when the New Calendar form opened.
  int _newCalendarSince = 0;

  SettingsSurface get _surface => _ref.read(settingsSurfaceProvider);
  CalendarAgenda get _notifier => _ref.read(calendarAgendaProvider.notifier);
  CalendarZone get _zone => _ref.read(calendarZoneProvider);

  /// The agenda, when it was read for the visit's account: the last
  /// account's, kept while the next one's loads, is never this visit's.
  CalendarAgendaData? get _data {
    final owner = _owner;
    if (owner == null) return null;
    // Followed or not, the agenda is built before its owner is asked.
    _ref.read(calendarAgendaProvider);
    return _notifier.agendaOf(owner);
  }

  CalendarWallTime _today() {
    final now = _ref.read(calendarClockProvider)().toUtc();
    return wallTimeAt(now.microsecondsSinceEpoch * 1000, _zone).dateOnly;
  }

  /// Whether the visit [owner] was captured for is still on, for the
  /// account still signed in.
  bool _current(CalendarOwner? owner) =>
      owner != null &&
      identical(_owner, owner) &&
      _notifier.isCurrentOwner(owner);

  @override
  bool ownsPage(String detailId) =>
      detailId == calendarMonthPageId ||
      detailId == calendarCalendarsPageId ||
      detailId == calendarNewCalendarPageId ||
      detailId.startsWith(calendarEventPagePrefix) ||
      detailId.startsWith(calendarEditorPagePrefix) ||
      detailId.startsWith(calendarPeoplePagePrefix);

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) async {
    _l10n = l10n;
    if (detailId == calendarMonthPageId) {
      await _openMonth(l10n);
      return;
    }
    // A page of a visit that ended (another account, Settings closed) has
    // nothing to show.
    if (_owner == null) return;
    if (detailId.startsWith(calendarEventPagePrefix)) {
      final key = Uri.decodeComponent(
        detailId.substring(calendarEventPagePrefix.length),
      );
      await _openEvent(l10n, key);
    } else if (detailId.startsWith(calendarEditorPagePrefix)) {
      await _openEditor(
        l10n,
        detailId.substring(calendarEditorPagePrefix.length),
      );
    } else if (detailId.startsWith(calendarPeoplePagePrefix)) {
      final key = detailId.substring(calendarPeoplePagePrefix.length);
      final people = _people[key] ??= _People(key);
      await _drawPeople(l10n, people);
      if (people.results == null && !people.failed) {
        unawaited(_search(l10n, people, people.query));
      }
    } else if (detailId == calendarCalendarsPageId) {
      _calendarsShown = true;
      _calendarsError = null;
      await _drawCalendars(l10n);
    } else if (detailId == calendarNewCalendarPageId) {
      if (_newCalendar == null) {
        _newCalendar = const CalendarNewState();
        // Changes queued on an earlier visit's form are not this one's.
        _newCalendarSince = _ref
            .read(settingsControllerProvider)
            .controlsQueued;
      }
      await _drawNewCalendar(l10n);
    }
  }

  @override
  void pageLeft(String detailId) {
    if (detailId == calendarMonthPageId) {
      _end();
    } else if (detailId.startsWith(calendarEventPagePrefix)) {
      _events.remove(
        Uri.decodeComponent(detailId.substring(calendarEventPagePrefix.length)),
      );
    } else if (detailId.startsWith(calendarEditorPagePrefix)) {
      // A draft left without Done is dropped.
      final key = detailId.substring(calendarEditorPagePrefix.length);
      _editors.remove(key);
      _people.remove(key);
    } else if (detailId.startsWith(calendarPeoplePagePrefix)) {
      _people.remove(detailId.substring(calendarPeoplePagePrefix.length));
    } else if (detailId == calendarCalendarsPageId) {
      _calendarsShown = false;
      _calendarsError = null;
    } else if (detailId == calendarNewCalendarPageId) {
      _newCalendar = null;
    }
  }

  @override
  void settingsClosed() => _end();

  /// Ends the month page's visit: nothing it started shows or acts again.
  void _end() {
    _restart = null;
    _following?.close();
    _following = null;
    _owner = null;
    _month = null;
    _selectedDay = null;
    _failure = null;
    _loads++;
    _events.clear();
    _editors.clear();
    _people.clear();
    _calendarsShown = false;
    _calendarsError = null;
    _newCalendar = null;
    // The next visit reads a month that came back for another range again.
    _rereadFor = null;
  }

  // -- The month page ------------------------------------------------------

  Future<void> _openMonth(AppLocalizations l10n) async {
    _restart = null;
    if (!_ref.read(calendarAvailableProvider)) {
      await _drawMonth(l10n);
      return;
    }
    // Another account signed in while the page was open: that visit ends,
    // and the page starts over for this one.
    if (_owner != null && !_current(_owner)) _end();
    if (_owner == null) {
      // A new visit: today, for the account signed in now.
      _owner = _notifier.captureOwner();
      final today = _today();
      _selectedDay = today;
      _month = calendarMonthOf(today);
      _failure = null;
    }
    _follow();
    await _drawMonth(l10n);
    // Opened, or back from a page it opened: what the server holds now.
    unawaited(_load(l10n));
  }

  /// Redraws the pages that show the agenda while it changes: a save, a
  /// delete, another account.
  void _follow() {
    if (_following != null) return;
    _following = _ref.listen<AsyncValue<CalendarAgendaData>>(
      calendarAgendaProvider,
      (_, next) {
        _rereadIfOtherMonth(next);
        _events.values.toList().forEach(_followChange);
        _queueRedraw();
      },
    );
  }

  /// The agenda's first read can land after the month's own and replace it
  /// with its default range: the month is read again, once.
  void _rereadIfOtherMonth(AsyncValue<CalendarAgendaData> next) {
    final data = next.value;
    final month = _month;
    final l10n = _l10n;
    if (data == null ||
        month == null ||
        l10n == null ||
        _owner == null ||
        next.isLoading ||
        data.range.firstDay.sameDate(month) ||
        (_rereadFor?.sameDate(month) ?? false)) {
      return;
    }
    _rereadFor = month;
    unawaited(_load(l10n));
  }

  CalendarWallTime? _rereadFor;

  void _queueRedraw() {
    if (_redrawQueued) return;
    _redrawQueued = true;
    scheduleMicrotask(() async {
      _redrawQueued = false;
      final l10n = _l10n;
      if (l10n == null || _owner == null) return;
      if (!_current(_owner)) {
        await _accountChanged(l10n);
        return;
      }
      await _drawMonth(l10n);
      if (_calendarsShown) await _drawCalendars(l10n);
      for (final view in _events.values.toList()) {
        await _drawEvent(l10n, view);
      }
    });
  }

  /// Another account signed in with the pages open: the pages the visit
  /// opened over the month keep none of its events, drafts, people or
  /// calendars, and say so; the month starts over for the account signed
  /// in now.
  Future<void> _accountChanged(AppLocalizations l10n) async {
    final pages = [
      for (final key in _events.keys) calendarEventPageId(key),
      for (final key in _editors.keys) calendarEditorPageId(key),
      for (final key in _people.keys) calendarPeoplePageId(key),
      if (_calendarsShown) calendarCalendarsPageId,
      if (_newCalendar != null) calendarNewCalendarPageId,
    ];
    _end();
    // Settings closed, the month left or opened again meanwhile: that has the
    // last word, and no visit starts here.
    final restart = _restart = Object();
    for (final id in pages) {
      if (!identical(_restart, restart)) return;
      await _surface.applyDetail(
        NativeSheetDetailConfig(
          id: id,
          title: l10n.calendarTitle,
          announcement: l10n.calendarAccountChanged,
          items: [
            NativeSheetItemConfig(
              id: '$id-account-changed',
              title: l10n.calendarAccountChanged,
              sfSymbol: 'exclamationmark.triangle',
              kind: NativeSheetItemKind.info,
            ),
          ],
        ),
      );
    }
    if (!identical(_restart, restart)) return;
    await _openMonth(l10n);
  }

  /// The account change whose pages are being replaced, until the month
  /// starts over or the visit ends.
  Object? _restart;

  /// The agenda read, when it is the shown month's.
  CalendarAgendaData? get _monthData {
    final data = _data;
    final month = _month;
    if (data == null || month == null) return data;
    return data.range.firstDay.sameDate(month) ? data : null;
  }

  /// Reads the month the grid shows for the visit's account.
  Future<void> _load(AppLocalizations l10n) async {
    final owner = _owner;
    final month = _month;
    if (owner == null || month == null) return;
    final load = ++_loads;
    String? failure;
    try {
      await _notifier.refresh(
        owner: owner,
        range: CalendarRange.days(
          month,
          calendarDaysInMonth(month),
          zone: _zone,
        ),
      );
      final state = _ref.read(calendarAgendaProvider);
      if (state.hasError && !state.hasValue) {
        failure = calendarErrorText(
          l10n,
          state.error!,
          fallback: l10n.calendarLoadFailed,
        );
      }
    } catch (error) {
      failure = calendarErrorText(
        l10n,
        error,
        fallback: l10n.calendarLoadFailed,
      );
    }
    if (load != _loads || !identical(_owner, owner)) return;
    _failure = failure;
    await _drawMonth(l10n);
  }

  /// Draws the month; [also] is a page that it leads to besides its rows'.
  Future<void> _drawMonth(
    AppLocalizations l10n, {
    NativeSheetDetailConfig? also,
  }) async {
    final today = _today();
    final built = buildCalendarMonthPage(
      l10n,
      calendarClockFor(l10n),
      _zone,
      CalendarMonthState(
        available: _ref.read(calendarAvailableProvider),
        month: _month ?? calendarMonthOf(today),
        selectedDay: _selectedDay ?? today,
        today: today,
        // Another account's agenda is never shown on this visit's page, nor
        // another month's: until the month is read, the page loads.
        data: _current(_owner) ? _monthData : null,
        failure: _failure,
        scheduledTasksOpen: _ref.read(automationsAvailableProvider),
      ),
    );
    await _surface.applyDetail(
      built.page,
      detailSheets: [..._unknown(built.leadsTo), ?also],
    );
  }

  /// [pages] not drawn yet: an editor or form open on top keeps its rows.
  List<NativeSheetDetailConfig> _unknown(List<NativeSheetDetailConfig> pages) {
    final known = _ref.read(settingsPagesProvider);
    return [
      for (final page in pages)
        if (!known.contains(page.id)) page,
    ];
  }

  /// Shows [day], paging the grid to its month when it is in another.
  Future<void> _choose(AppLocalizations l10n, CalendarWallTime day) async {
    if (_owner == null) return;
    final month = calendarMonthOf(day);
    final paged = _month == null || !month.sameDate(_month!);
    _selectedDay = day;
    _month = month;
    if (paged) _failure = null;
    await _drawMonth(l10n);
    // Read on its own, its answer checked when it comes: a slow server does
    // not hold the next tap behind it in Settings's queue.
    if (paged) unawaited(_load(l10n));
  }

  /// The grid paged to [month]: today when it is this month, otherwise the
  /// month's first day, is chosen.
  Future<void> _page(AppLocalizations l10n, CalendarWallTime month) async {
    if (_month != null && month.sameDate(_month!)) return;
    final today = _today();
    await _choose(l10n, calendarMonthOf(today).sameDate(month) ? today : month);
  }

  /// Opens what a scheduled task's run made, over the app: Settings closes
  /// first.
  Future<void> _openScheduled(AppLocalizations l10n, String key) async {
    final owner = _owner;
    final entry = _data?.items
        .whereType<ScheduledTaskCalendarEntry>()
        .where((item) => item.key == key)
        .firstOrNull;
    if (entry == null || !_current(owner)) return;
    final destination = entry.destination(
      tasksAvailable: _ref.read(automationsAvailableProvider),
    );
    if (destination == null ||
        destination.kind == AutomationDestinationKind.task) {
      return;
    }
    final bridge = NativeSheetBridge.instance;
    // Settings that did not close stays where it is, with nothing behind it.
    if (bridge.settingsSheetOpen && !await bridge.dismiss()) return;
    if (!_notifier.isCurrentOwner(owner!) ||
        !_ref.read(automationsAvailableProvider)) {
      return;
    }
    if (destination.kind == AutomationDestinationKind.channel) {
      NavigationService.router.goNamed(
        RouteNames.channel,
        pathParameters: {'id': destination.id},
      );
      _ref.read(sidebarOverlayDismissRequestProvider.notifier).request();
      return;
    }
    final originRoute = NavigationService.currentRoute;
    final originRevision = NavigationService.currentRouteRevision;
    final when = DateTime.fromMicrosecondsSinceEpoch(entry.startAtNs ~/ 1000);
    final result = await _ref
        .read(conversationSelectionProvider.notifier)
        .select(
          Conversation(
            id: destination.id,
            title: entry.title,
            createdAt: when,
            updatedAt: when,
          ),
        );
    if (!_notifier.isCurrentOwner(owner) ||
        NavigationService.currentRoute != originRoute ||
        NavigationService.currentRouteRevision != originRevision) {
      return;
    }
    switch (result.disposition) {
      case ConversationSelectionDisposition.committed:
        NavigationService.router.go(Routes.chat);
        _ref.read(sidebarOverlayDismissRequestProvider.notifier).request();
      case ConversationSelectionDisposition.canceled:
        break;
      case ConversationSelectionDisposition.failed:
        unawaited(
          _surface.say(l10n, l10n.scheduledTaskOpenResultFailed, isError: true),
        );
    }
  }

  // -- An event's page -----------------------------------------------------

  CalendarEventModel? _listed(String key) => _data?.items
      .whereType<CalendarEventModel>()
      .where((item) => item.key == key)
      .firstOrNull;

  Future<void> _openEvent(AppLocalizations l10n, String key) async {
    var view = _events[key];
    if (view == null) {
      final event = _listed(key);
      if (event == null || !event.isStored) {
        // Gone from the agenda since its row was drawn.
        await _surface.applyDetail(
          NativeSheetDetailConfig(
            id: calendarEventPageId(key),
            title: l10n.calendarEventDetailTitle,
            items: [
              NativeSheetItemConfig(
                id: '${calendarEventPageId(key)}-gone',
                title: l10n.calendarEventGone,
                sfSymbol: 'exclamationmark.triangle',
                kind: NativeSheetItemKind.info,
              ),
            ],
          ),
        );
        return;
      }
      view = _events[key] = _EventView(event)
        ..changing = _notifier.isChanging(event.id);
      if (view.snapshot(_data).shouldFetch) {
        view.detail = CalendarEventDetail.loading;
        unawaited(_loadEvent(l10n, view));
      }
    }
    await _drawEvent(l10n, view);
  }

  /// Read while a change of it was on its way, the event is read again after: it
  /// can have been refused.
  void _followChange(_EventView view) {
    final changing = _notifier.isChanging(view.event.id);
    final over = view.changing && !changing;
    view.changing = changing;
    if (!over) return;
    if (_notifier.isUnmade(view.event.id)) {
      if (_editors.containsKey(calendarEditorKey(view.event.id))) {
        // What is typed in its form can still be made an event.
        view.detail = CalendarEventDetail.gone;
        return;
      }
      _events.remove(view.event.key);
      unawaited(_surface.closeDetail(calendarEventPageId(view.event.key)));
      return;
    }
    final owner = _owner;
    // What was read before can be what was refused.
    view
      ..event = owner == null
          ? view.event
          : _notifier.afterChange(view.event, owner: owner)
      ..fresh = null;
    final l10n = _l10n;
    if (l10n == null || !view.snapshot(_data).shouldFetch) return;
    unawaited(_loadEvent(l10n, view));
  }

  Future<void> _drawEvent(AppLocalizations l10n, _EventView view) async {
    final built = buildCalendarEventPage(
      l10n,
      calendarClockFor(l10n),
      _zone,
      view.snapshot(_current(_owner) ? _data : null),
      error: view.error,
    );
    await _surface.applyDetail(
      built.page,
      detailSheets: _unknown(built.leadsTo),
    );
  }

  /// Reads the event's own record. A refusal keeps only what the agenda
  /// already showed and turns editing off; the agenda is read again so what
  /// the account can see is up to date.
  Future<void> _loadEvent(AppLocalizations l10n, _EventView view) async {
    final owner = _owner;
    if (owner == null) return;
    final read = ++view.reads;
    bool counts() =>
        _current(owner) &&
        identical(_events[view.event.key], view) &&
        read == view.reads;
    try {
      final fetched = await _notifier.fetchEvent(view.event.id, owner: owner);
      if (!counts()) return;
      view
        ..fresh = fetched
        ..detail = CalendarEventDetail.fresh;
    } on DioException catch (error) {
      if (!counts()) return;
      final status = error.response?.statusCode;
      // What was read before can be what was refused.
      view
        ..fresh = null
        ..detail = CalendarEventDetail.failure(status);
      if (view.detail.refreshAgenda) unawaited(_load(l10n));
    } catch (_) {
      if (!counts()) return;
      // The account changed or the calendar became unavailable: nothing
      // here may be shown as fresh, and the actions refuse on their own.
      view
        ..fresh = null
        ..detail = CalendarEventDetail.failed;
    }
    await _drawEvent(l10n, view);
  }

  /// Sends [status] as the account's answer. The core shows it at once, and goes
  /// back to the earlier one when the server refuses it.
  Future<void> _respond(
    AppLocalizations l10n,
    _EventView view,
    CalendarRsvp status,
  ) async {
    final owner = _owner;
    if (owner == null) return;
    final state = view.snapshot(_data);
    if (!state.canReply) return;
    view.error = null;
    // Noted as it is known, not once the page is drawn: a newer press takes it
    // away again.
    final answered = _notifier.respond(state.shown, status, owner: owner);
    final (calendar, answer) = (_notifier, _notifier.answersTo(state.shown.id));
    final reply = view.replies.follow(answered).then((refused) async {
      if (refused == null) return;
      if (_current(owner) && identical(_events[view.event.key], view)) {
        view.error = calendarErrorText(
          l10n,
          refused,
          fallback: l10n.calendarRsvpFailed,
        );
        return;
      }
      await _sayRefused(
        l10n,
        owner,
        l10n.calendarRsvpRefused,
        state.shown,
        refused,
        isLatest: () => calendar.answersTo(state.shown.id) == answer,
      );
    });
    await _drawEvent(l10n, view);
    await reply;
    if (!_current(owner) || !identical(_events[view.event.key], view)) return;
    await _drawEvent(l10n, view);
  }

  Future<void> _delete(AppLocalizations l10n, _EventView view) async {
    final owner = _owner;
    final state = view.snapshot(_data);
    if (owner == null || state.busy || !state.canEdit) return;
    // Gone from the month at once, and its page with it.
    final deleted = _notifier.deleteEvent(state.shown, owner: owner);
    unawaited(
      deleted.then(
        (_) {},
        onError: (Object error) =>
            _sayRefused(l10n, owner, l10n.deleteRefused, state.shown, error),
      ),
    );
    _events.remove(view.event.key);
    await _surface.closeDetail(calendarEventPageId(view.event.key));
  }

  /// Says what was refused, with the name of [event], of which nothing is shown any
  /// more: over Settings, or over the app once that closed. Another account signed
  /// in since is told nothing, nor is what isn't the latest by then.
  Future<void> _sayRefused(
    AppLocalizations l10n,
    CalendarOwner owner,
    String Function(String name) sentence,
    CalendarEventModel event,
    Object error, {
    bool Function()? isLatest,
  }) async {
    final calendar = _notifier;
    bool isMeant() =>
        calendar.isCurrentOwner(owner) && (isLatest?.call() ?? true);
    if (!isMeant()) return;
    await _surface.say(
      l10n,
      calendarRefusedText(l10n, sentence, event, error),
      isError: true,
      foreignWords: true,
      whileMeant: isMeant,
    );
  }

  // -- The event editor ----------------------------------------------------

  /// Whether the row change being handled was queued before [editor]'s
  /// visit began: made on an editor since discarded under the same key,
  /// and not this one's to apply.
  bool _queuedBefore(_Editor editor) {
    final handled = _ref.read(settingsControllerProvider).controlHandled;
    return handled != null && handled <= editor.since;
  }

  Future<void> _openEditor(AppLocalizations l10n, String key) async {
    final open = _editors[key];
    if (open != null) {
      // Back from adding people.
      await _drawEditor(l10n, open);
      return;
    }
    final editor = _editors[key] = _Editor(
      key,
      _ref.read(settingsControllerProvider).controlsQueued,
    );
    if (key == calendarNewEventKey) {
      final draft = CalendarEventDraft.create(
        calendarId: _defaultCalendarId() ?? '',
        start: _defaultStart(),
      );
      editor
        ..draft = draft
        ..opened = draft;
      await _drawEditor(l10n, editor);
      return;
    }
    await _drawEditor(l10n, editor);
    await _loadStored(l10n, editor);
  }

  /// The account's own default calendar when it can take events, otherwise
  /// the first calendar that can.
  String? _defaultCalendarId() => calendarDefaultCalendarId(_data);

  CalendarWallTime _defaultStart() {
    final now = _ref.read(calendarClockProvider)().toUtc();
    return calendarDefaultStart(
      day: _selectedDay,
      now: wallTimeAt(now.microsecondsSinceEpoch * 1000, _zone),
    );
  }

  /// Reads the stored event an editor edits: never an occurrence, whose
  /// start is not the series' start, as a series is edited whole.
  Future<void> _loadStored(AppLocalizations l10n, _Editor editor) async {
    final owner = _owner;
    if (owner == null) return;
    editor.loadFailure = null;
    try {
      final stored = await _notifier.fetchEvent(
        Uri.decodeComponent(editor.key),
        owner: owner,
      );
      // Filled in again since ([_editAgain]), it keeps what was typed.
      if (!_current(owner) ||
          !identical(_editors[editor.key], editor) ||
          editor.draft != null) {
        return;
      }
      final draft = CalendarEventDraft.edit(stored, zone: _zone);
      editor
        ..draft = draft
        ..opened = draft;
    } catch (error) {
      if (!_current(owner) || !identical(_editors[editor.key], editor)) return;
      editor.loadFailure = calendarErrorText(
        l10n,
        error,
        fallback: l10n.calendarEventLoadFailed,
      );
    }
    await _drawEditor(l10n, editor);
  }

  /// Whether leaving would lose something the user changed. An edit counts
  /// what would be sent; a new event counts any field moved from where it
  /// started.
  bool _dirty(_Editor editor) {
    final draft = editor.draft;
    final opened = editor.opened;
    if (draft == null || opened == null) return false;
    return draft.editedFrom(opened, zone: _zone);
  }

  Future<void> _drawEditor(AppLocalizations l10n, _Editor editor) async {
    final dirty = _dirty(editor);
    editor.shownEdited = dirty;
    final built = buildCalendarEditorPage(
      l10n,
      CalendarEditorState(
        key: editor.key,
        draft: editor.draft,
        loadFailure: editor.loadFailure,
        data: _current(_owner) ? _data : null,
        names: editor.names,
        titleTouched: editor.titleTouched,
        saveAttempted: editor.saveAttempted,
        dirty: dirty,
      ),
    );
    await _surface.applyDetail(
      built.page,
      detailSheets: _unknown(built.leadsTo),
    );
  }

  Future<void> _changeEditor(
    AppLocalizations l10n,
    String field,
    String key,
    Object? value,
  ) async {
    final editor = _editors[key];
    if (editor == null || _queuedBefore(editor)) return;
    if (field == 'retry') {
      if (editor.draft == null) {
        await _drawEditor(l10n, editor);
        await _loadStored(l10n, editor);
      }
      return;
    }
    final draft = editor.draft;
    if (draft == null) return;
    CalendarEventDraft? next;
    switch (field) {
      case 'title' when value is String:
        next = draft.copyWith(title: value);
        editor.titleTouched = true;
      case 'location' when value is String:
        next = draft.copyWith(location: value);
      case 'description' when value is String:
        next = draft.copyWith(description: value);
      case 'all-day' when value is bool:
        next = draft.copyWith(allDay: value);
      case 'start-date' || 'start-time' || 'end-date' || 'end-time':
        final picked = value is String ? DateTime.tryParse(value) : null;
        if (picked == null) return;
        final isEnd = field.startsWith('end');
        final base = isEnd ? (draft.end ?? draft.start) : draft.start;
        final wall = field.endsWith('date')
            ? CalendarWallTime(
                picked.year,
                picked.month,
                picked.day,
                base.hour,
                base.minute,
              )
            : CalendarWallTime(
                base.year,
                base.month,
                base.day,
                picked.hour,
                picked.minute,
              );
        next = isEnd ? draft.copyWith(end: wall) : draft.withStart(wall);
      case 'add-end':
        next = draft.copyWith(end: draft.start);
      case 'remove-end':
        next = draft.copyWith(clearEnd: true);
      case 'repeat' when value is String:
        final repeat = CalendarRepeat.values
            .where((r) => r.name == value)
            .firstOrNull;
        if (repeat == null) return;
        next = draft.copyWith(repeat: repeat);
      case 'calendar' when value is String:
        next = draft.copyWith(calendarId: value);
      case 'save':
        await _save(l10n, editor);
        return;
    }
    if (next == null) return;
    editor.draft = next;
    await _drawEditor(l10n, editor);
  }

  Future<void> _removePerson(
    AppLocalizations l10n,
    String key,
    String userId,
  ) async {
    final editor = _editors[key];
    final draft = editor?.draft;
    if (editor == null || draft == null || _queuedBefore(editor)) return;
    editor.draft = draft.removeAttendee(userId);
    await _drawEditor(l10n, editor);
  }

  Future<void> _save(AppLocalizations l10n, _Editor editor) async {
    final owner = _owner;
    final draft = editor.draft;
    if (owner == null || draft == null) return;
    if (draft.issues.isNotEmpty) {
      editor.saveAttempted = true;
      await _drawEditor(l10n, editor);
      return;
    }
    final stored = draft.original;
    // Shown in the month at once; the server is asked behind it. One that was not
    // made can't be changed, only made after all.
    unawaited(
      stored == null || _notifier.isUnmade(stored.id)
          ? _makeBehind(l10n, owner, draft)
          : _saveBehind(l10n, owner, draft),
    );
    _editors.remove(editor.key);
    _people.remove(editor.key);
    // The event's page goes too: what it showed is the old event.
    final view = _events.values
        .where((v) => v.event.id == stored?.id)
        .firstOrNull;
    if (view != null) _events.remove(view.event.key);
    await _surface.closeDetail(
      view == null
          ? calendarEditorPageId(editor.key)
          : calendarEventPageId(view.event.key),
    );
  }

  /// Has the event [draft] is of made, once its form has closed. A refusal is told as
  /// [_saveBehind]'s.
  Future<void> _makeBehind(
    AppLocalizations l10n,
    CalendarOwner owner,
    CalendarEventDraft draft,
  ) async {
    final calendar = _notifier;
    final (:event, :made) = calendar.makeEvent(
      draft.toCreateForm(zone: _zone),
      owner: owner,
      inPlaceOf: draft.original?.id,
    );
    try {
      await made;
    } catch (error) {
      // With what was changed in it since; deleted since, nobody misses it.
      final unmade = calendar.unmade(event.id);
      if (unmade == null) return;
      await _offerAgain(
        l10n,
        owner,
        CalendarEventDraft.again(
          unmade,
          zone: _zone,
          names: {for (final a in draft.attendees) a.userId: a.name},
        ),
        error,
        id: event.id,
        stillMeant: () => calendar.unmade(event.id) != null,
      );
    }
  }

  /// Sends the change [draft] is of its event, once its form has closed. A refusal
  /// is told over whatever is shown then, with the way back to the form as it was
  /// filled in.
  Future<void> _saveBehind(
    AppLocalizations l10n,
    CalendarOwner owner,
    CalendarEventDraft draft,
  ) async {
    try {
      await _notifier.updateEvent(
        draft.original!,
        draft.toUpdate(zone: _zone),
        owner: owner,
      );
    } on CalendarEventNotMadeException {
      // Told with the event.
    } catch (error) {
      await _offerAgain(l10n, owner, draft, error, id: draft.original!.id);
    }
  }

  /// Says that event [id] was not saved as [draft] has it, with the way back to the
  /// form, while that is [stillMeant].
  Future<void> _offerAgain(
    AppLocalizations l10n,
    CalendarOwner owner,
    CalendarEventDraft draft,
    Object error, {
    required String id,
    bool Function()? stillMeant,
  }) async {
    if (!_notifier.isCurrentOwner(owner)) return;
    if (_owner == null && !NativeSheetBridge.instance.settingsSheetOpen) {
      tellCalendarEventNotSaved(
        _ref.container,
        owner,
        draft,
        error,
        stillMeant: stillMeant,
      );
      return;
    }
    final answer = await _surface.ask(
      title: calendarErrorText(l10n, error, fallback: l10n.calendarSaveFailed),
      actions: [
        NativeSheetAlertAction(
          'ok',
          l10n.ok,
          style: NativeSheetAlertStyle.cancel,
        ),
        NativeSheetAlertAction('edit', switch (draft.original) {
          null => l10n.calendarNewEventTitle,
          final event when event.isRecurring => l10n.calendarEditSeriesTitle,
          _ => l10n.calendarEditEventTitle,
        }),
      ],
    );
    if (answer != 'edit' || !(stillMeant?.call() ?? true)) return;
    await _editAgain(l10n, owner, draft, id);
  }

  /// Opens the form of event [id] as [draft] has it: here while the calendar is
  /// open, else the app's own, once Settings has made way. A new event's is apart from
  /// that of another one begun since.
  Future<void> _editAgain(
    AppLocalizations l10n,
    CalendarOwner owner,
    CalendarEventDraft draft,
    String id,
  ) async {
    if (!_notifier.isCurrentOwner(owner)) return;
    final stored = draft.original;
    if (_current(_owner)) {
      final key = calendarEditorKey(id);
      // Opened again meanwhile, that form takes what was typed in this one.
      final open = _editors[key];
      final editor =
          open ??
          _Editor(key, _ref.read(settingsControllerProvider).controlsQueued);
      _editors[key] = editor
        ..draft = draft
        ..opened = stored == null
            ? CalendarEventDraft.create(calendarId: '', start: draft.start)
            : CalendarEventDraft.edit(stored, zone: _zone);
      if (open == null) {
        // The native sheet opens only pages that one of its own led to. No row leads
        // to the form of an event that was not made, and a changed one's page may not
        // have been opened since Settings was.
        await _drawMonth(
          l10n,
          also: buildNativeLoadingDetail(
            l10n: l10n,
            id: calendarEditorPageId(key),
            title: l10n.calendarNewEventTitle,
          ),
        );
      }
      await _drawEditor(l10n, editor);
      if (open != null) return;
      if (await _surface.openDetail(calendarEditorPageId(key))) return;
      DebugLogger.warning('event-form-not-opened', scope: 'settings/calendar');
      _editors.remove(key);
    }
    if (!await NativeSheetBridge.instance.dismissSettings()) return;
    final context = NavigationService.context;
    if (context == null ||
        !context.mounted ||
        !_notifier.isCurrentOwner(owner)) {
      return;
    }
    await showCalendarEventEditor(
      context,
      owner: owner,
      event: stored,
      draft: draft,
    );
  }

  // -- Adding people -------------------------------------------------------

  Future<void> _drawPeople(AppLocalizations l10n, _People people) async {
    final invited = {
      for (final person
          in _editors[people.key]?.draft?.attendees ??
              const <CalendarDraftAttendee>[])
        person.userId,
    };
    await _surface.applyDetail(
      buildCalendarPeoplePage(
        l10n,
        CalendarPeopleState(
          key: people.key,
          query: people.query,
          results: people.results,
          failed: people.failed,
          invited: invited,
        ),
      ),
    );
  }

  /// Searches people for [query]; only the newest search's answer shows.
  Future<void> _search(
    AppLocalizations l10n,
    _People people,
    String query,
  ) async {
    final owner = _owner;
    final directory = _ref.read(workspacePrincipalDirectoryProvider);
    final search = ++people.searches;
    people.query = query;
    if (directory == null || owner == null) {
      people.failed = true;
      await _drawPeople(l10n, people);
      return;
    }
    try {
      final found = await directory.searchUsers(query.trim());
      if (!_current(owner) ||
          !identical(_people[people.key], people) ||
          search != people.searches) {
        return;
      }
      people
        ..results = [
          for (final person in found)
            if (person.type == WorkspacePrincipalType.user) person,
        ]
        ..failed = false;
    } catch (error, stackTrace) {
      if (!_current(owner) ||
          !identical(_people[people.key], people) ||
          search != people.searches) {
        return;
      }
      DebugLogger.error(
        'calendar-people-search-failed',
        scope: 'settings/calendar',
        error: error,
        stackTrace: stackTrace,
      );
      people.failed = true;
    }
    await _drawPeople(l10n, people);
  }

  /// Adds the person found as [userId] to the editor's event and goes back
  /// to the editor, which is drawn edited.
  Future<void> _addPerson(
    AppLocalizations l10n,
    String key,
    String userId,
  ) async {
    final editor = _editors[key];
    final draft = editor?.draft;
    final person = _people[key]?.results
        ?.where((p) => p.id == userId)
        .firstOrNull;
    if (editor == null || draft == null || person == null) return;
    if (!_current(_owner) || _queuedBefore(editor)) return;
    final next = draft.invite(userId, name: person.name);
    if (!identical(draft, next)) {
      editor.names[userId] = person.name;
      editor.draft = next;
    }
    _people.remove(key);
    await _surface.closeDetail(calendarPeoplePageId(key));
    await _drawEditor(l10n, editor);
  }

  // -- Calendars -----------------------------------------------------------

  Future<void> _drawCalendars(AppLocalizations l10n) async {
    final built = buildCalendarCalendarsPage(
      l10n,
      CalendarCalendarsState(
        data: _current(_owner) ? _data : null,
        error: _calendarsError,
        failure: _failure,
      ),
    );
    await _surface.applyDetail(
      built.page,
      detailSheets: _unknown(built.leadsTo),
    );
  }

  /// Shows or hides calendar [id]'s events. At least one calendar stays
  /// shown, and showing every one clears the filter, so calendars added
  /// later show too.
  Future<void> _toggle(AppLocalizations l10n, String id) async {
    final owner = _owner;
    final data = _data;
    if (owner == null || data == null || !calendarsFilterable(data)) return;
    final filter = toggledCalendarFilter(data, id);
    if (filter == null) return;
    await _notifier.refresh(owner: owner, filter: filter);
    // Read again for another filter and failed: the pages say so, with
    // Retry, rather than load forever.
    final state = _ref.read(calendarAgendaProvider);
    if (_current(owner) && state.hasError && !state.hasValue) {
      _failure = calendarErrorText(
        l10n,
        state.error!,
        fallback: l10n.calendarLoadFailed,
      );
      _queueRedraw();
    }
  }

  /// Shows at once. Its answer isn't waited for: Settings hands over the next
  /// press once this one is done.
  Future<void> _makeDefault(AppLocalizations l10n, String id) async {
    final owner = _owner;
    final calendar = _data?.calendars.where((c) => c.id == id).firstOrNull;
    if (owner == null || calendar == null) return;
    _calendarsError = null;
    final made = _notifier.makeDefault(calendar, owner: owner);
    unawaited(_tellNotDefault(l10n, owner, made));
    await _drawCalendars(l10n);
  }

  Future<void> _tellNotDefault(
    AppLocalizations l10n,
    CalendarOwner owner,
    Future<Object?> made,
  ) async {
    try {
      await made;
    } catch (error) {
      if (!_current(owner)) return;
      _calendarsError = calendarErrorText(
        l10n,
        error,
        fallback: l10n.calendarMakeDefaultFailed,
      );
    }
    if (_current(owner) && _calendarsShown) await _drawCalendars(l10n);
  }

  Future<void> _drawNewCalendar(AppLocalizations l10n) async {
    final state = _newCalendar;
    if (state == null) return;
    await _surface.applyDetail(buildCalendarNewPage(l10n, state));
  }

  Future<void> _changeNewCalendar(
    AppLocalizations l10n,
    String id,
    Object? value,
  ) async {
    final state = _newCalendar;
    if (state == null || state.creating) return;
    final handled = _ref.read(settingsControllerProvider).controlHandled;
    if (handled != null && handled <= _newCalendarSince) return;
    switch (id) {
      case calendarNewNameRowId when value is String:
        _newCalendar = CalendarNewState(
          name: value,
          color: state.color,
          nameMissing: state.nameMissing,
        );
      case calendarNewColorRowId when value is String:
        _newCalendar = CalendarNewState(
          name: state.name,
          color: value,
          nameMissing: state.nameMissing,
        );
      case calendarNewCreateId:
        await _createCalendar(l10n, state);
        return;
      default:
        return;
    }
    await _drawNewCalendar(l10n);
  }

  Future<void> _createCalendar(
    AppLocalizations l10n,
    CalendarNewState state,
  ) async {
    final owner = _owner;
    if (owner == null) return;
    final name = state.name.trim();
    if (name.isEmpty) {
      _newCalendar = CalendarNewState(
        name: state.name,
        color: state.color,
        nameMissing: true,
      );
      await _drawNewCalendar(l10n);
      return;
    }
    final creating = _newCalendar = CalendarNewState(
      name: state.name,
      color: state.color,
      creating: true,
    );
    await _drawNewCalendar(l10n);
    try {
      await _notifier.createCalendar(
        CalendarForm(name: name, color: state.color),
        owner: owner,
      );
      if (!_current(owner) || !identical(_newCalendar, creating)) return;
      _newCalendar = null;
      await _surface.closeDetail(calendarNewCalendarPageId);
    } catch (error) {
      if (!_current(owner) || !identical(_newCalendar, creating)) return;
      _newCalendar = CalendarNewState(
        name: state.name,
        color: state.color,
        error: calendarErrorText(
          l10n,
          error,
          fallback: l10n.calendarCreateFailed,
        ),
      );
      await _drawNewCalendar(l10n);
    }
  }

  // -- Row changes ---------------------------------------------------------

  @override
  Future<bool> handleChange(
    String id,
    Object? value,
    AppLocalizations l10n,
  ) async {
    if (!id.startsWith(calendarRowPrefix)) return false;
    _l10n = l10n;
    final rest = id.substring(calendarRowPrefix.length);
    if (id == '$calendarGridId:month') {
      final month = calendarDayFromKey(value);
      if (month != null) await _page(l10n, calendarMonthOf(month));
    } else if (id == '$calendarGridId:day') {
      final day = calendarDayFromKey(value);
      if (day != null) await _choose(l10n, day);
    } else if (id == calendarTodayRowId) {
      await _choose(l10n, _today());
    } else if (id == calendarRetryRowId) {
      _failure = null;
      await _drawMonth(l10n);
      await _load(l10n);
    } else if (rest.startsWith('scheduled:')) {
      await _openScheduled(
        l10n,
        Uri.decodeComponent(rest.substring('scheduled:'.length)),
      );
    } else if (rest.startsWith('event.')) {
      final action = rest.substring('event.'.length);
      final split = action.indexOf(':');
      if (split < 0) return true;
      final key = Uri.decodeComponent(action.substring(split + 1));
      final view = _events[key];
      if (view == null || !_current(_owner)) return true;
      switch (action.substring(0, split)) {
        case 'rsvp':
          final status = calendarRsvpChoices
              .where((s) => s.name == value)
              .firstOrNull;
          if (status != null) {
            // Not awaited: Settings hands over the next press once this is done.
            unawaited(_respond(l10n, view, status));
          }
        case 'delete':
          await _delete(l10n, view);
      }
    } else if (rest.startsWith('editor.person-remove:')) {
      final parts = rest.substring('editor.person-remove:'.length).split(':');
      if (parts.length == 2) {
        await _removePerson(l10n, parts[0], Uri.decodeComponent(parts[1]));
      }
    } else if (rest.startsWith('editor.')) {
      final field = rest.substring('editor.'.length);
      final split = field.indexOf(':');
      if (split < 0) return true;
      await _changeEditor(
        l10n,
        field.substring(0, split),
        field.substring(split + 1),
        value,
      );
    } else if (rest.startsWith('people.search:')) {
      final people = _people[rest.substring('people.search:'.length)];
      if (people != null && value is String) {
        // Searched on its own, its answer checked when it comes: Save does
        // not wait behind a slow search.
        unawaited(_search(l10n, people, value));
      }
    } else if (rest.startsWith('people.add:')) {
      final parts = rest.substring('people.add:'.length).split(':');
      if (parts.length == 2) {
        await _addPerson(l10n, parts[0], Uri.decodeComponent(parts[1]));
      }
    } else if (rest.startsWith('calendars.toggle:')) {
      await _toggle(
        l10n,
        Uri.decodeComponent(rest.substring('calendars.toggle:'.length)),
      );
    } else if (rest.startsWith('calendars.default:')) {
      await _makeDefault(
        l10n,
        Uri.decodeComponent(rest.substring('calendars.default:'.length)),
      );
    } else if (rest.startsWith('new.')) {
      await _changeNewCalendar(l10n, id, value);
    }
    return true;
  }
}
