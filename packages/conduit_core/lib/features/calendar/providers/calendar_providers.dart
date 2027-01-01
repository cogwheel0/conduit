import 'dart:async';

import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:collection/collection.dart';
import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart'
    show automationsPermitted;
import 'package:conduit_core/features/calendar/calendar_access.dart';
import 'package:conduit_core/features/calendar/calendar_event_actions.dart'
    show calendarRsvpChoices;
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';

part 'calendar_providers.g.dart';

/// Thrown when the signed-in account may not use the calendar: the server has
/// it off, or the account lacks the `features.calendar` permission. Nothing was
/// sent.
final class CalendarUnavailableException implements Exception {
  const CalendarUnavailableException();

  @override
  String toString() =>
      'CalendarUnavailableException: the calendar is not available for this '
      'account';
}

/// Thrown when the account an agenda, event or editor was opened for is no
/// longer the signed-in one. Nothing was sent, so a form can keep its input.
final class CalendarOwnerChangedException extends StateError {
  CalendarOwnerChangedException()
    : super('The account changed since this calendar was opened');
}

/// Thrown for a change of an event made here that the server never made. That is told
/// with the event, which has the change ([CalendarAgenda.unmade]).
final class CalendarEventNotMadeException implements Exception {
  const CalendarEventNotMadeException();

  @override
  String toString() => 'CalendarEventNotMadeException';
}

/// Why an operation was refused before any request was made.
enum CalendarDenial {
  /// The event's calendar is not one the account can write to.
  notWritable,

  /// A move's destination calendar is not one the account can write to. The
  /// server requires write access at both ends.
  destinationNotWritable,

  /// The account is not one of the event's invited people, so there is no
  /// answer of its own to give.
  notInvited,

  /// The entry is the server's projection of a scheduled task, not a stored
  /// event.
  scheduledTaskEntry,

  /// Only the account's own stored calendars can be its default.
  notOwnCalendar,

  /// The calendars have not been loaded, so nothing can be checked against
  /// them.
  notLoaded,
}

final class CalendarPermissionException implements Exception {
  const CalendarPermissionException(this.denial);

  final CalendarDenial denial;

  @override
  String toString() => 'CalendarPermissionException(${denial.name})';
}

/// The account an agenda, event or editor was opened for.
///
/// The notifier outlives account switches and the [ApiService] can stay the
/// same across them, so holding either says nothing about whose calendars a
/// later Save, Delete or RSVP would touch. Capture the owner synchronously when
/// the surface opens, before any await, and pass it to every operation. An
/// operation is refused before any request once the API, auth session or server
/// no longer match, and its request is bound to the captured [ApiAuthSnapshot]
/// so a credential change that lands later cannot redirect it.
@immutable
final class CalendarOwner {
  const CalendarOwner._(this._api, this._auth, this._ownership, this.userId);

  final ApiService _api;
  final ApiAuthSnapshot _auth;
  final OpenWebUiCacheOwnershipSnapshot _ownership;

  /// The signed-in account's id when the surface opened.
  final String userId;

  /// The Open WebUI account (its server config's id) the surface opened in.
  String get accountId => _api.serverConfig.id;
}

/// The agenda for one stretch of days, with the calendars it came from.
@immutable
final class CalendarAgendaData {
  const CalendarAgendaData({
    required this.range,
    this.calendars = const <CalendarModel>[],
    this.access,
    this.filter = const <String>{},
    this.items = const <CalendarAgendaItem>[],
    this.scheduledTasksVisible = false,
    this.stale = false,
  });

  final CalendarRange range;

  /// Every calendar the server lists for the account, the virtual
  /// scheduled-tasks calendar included when it is allowed.
  final List<CalendarModel> calendars;

  /// What the account may do with them. Null before the first load.
  final CalendarAccess? access;

  /// The calendars the agenda is limited to; empty means all of them.
  final Set<String> filter;

  /// Events and scheduled-task entries in the range, by start.
  final List<CalendarAgendaItem> items;

  /// Whether the scheduled-task entries are offered: the account may also use
  /// scheduled tasks, so each entry has a task to open.
  final bool scheduledTasksVisible;

  /// True when a change went through but reading the agenda back failed, so
  /// [items] may not show it yet.
  final bool stale;

  /// Whether [event] is among those the agenda was read for, as Open WebUI reads
  /// them.
  bool covers(CalendarEventModel event) {
    final start = event.startAtNs;
    final end = event.endAtNs;
    return start < range.endNs &&
        (start >= range.startNs || end != null && end > range.startNs) &&
        shows(event);
  }

  /// Whether the agenda was read for [event]'s calendar. An invitation that was
  /// not declined is in every one.
  bool shows(CalendarEventModel event) {
    final answer = access?.answers[event.id] ?? access?.ownAnswer(event);
    return answer != null && answer != CalendarRsvp.declined ||
        (filter.isEmpty || filter.contains(event.calendarId)) &&
            calendars.any((calendar) => calendar.id == event.calendarId);
  }

  /// The stored calendars an event may be created in or moved to.
  List<CalendarModel> get writableCalendars =>
      access?.writable(calendars) ?? const <CalendarModel>[];

  CalendarAgendaData copyWith({
    bool? stale,
    CalendarAccess? access,
    List<CalendarModel>? calendars,
    List<CalendarAgendaItem>? items,
  }) =>
      CalendarAgendaData(
        range: range,
        calendars: calendars ?? this.calendars,
        access: access ?? this.access,
        filter: filter,
        items: items ?? this.items,
        scheduledTasksVisible: scheduledTasksVisible,
        stale: stale ?? this.stale,
      );
}

/// Whether [user] may use the calendar on [serverId].
///
/// Open WebUI offers it only when the server's `calendar.enable` is on and the
/// account is an admin or holds `features.calendar`. A missing permission means
/// denied. [config] counts only when it was fetched from [serverId].
bool calendarPermitted({
  required BackendConfig? config,
  required String serverId,
  required User? user,
  required Map<String, dynamic> permissions,
}) {
  if (config == null ||
      config.serverId != serverId ||
      config.enableCalendar != true) {
    return false;
  }
  if (user?.role == 'admin') return true;
  final features = permissions['features'];
  return features is Map && features['calendar'] == true;
}

/// Whether the signed-in account can use the calendar right now, for surfaces
/// deciding whether to show it. False while the inputs load. Flutter Settings
/// and the native iOS sheet both read this, so they cannot disagree about when
/// the entry exists.
///
/// This only reads [userPermissionsProvider] and [backendConfigProvider]. The
/// operations recheck the same rule themselves.
final calendarAvailableProvider = Provider<bool>(
  (ref) => ref.watch(calendarAccessProvider) ?? false,
);

/// [calendarAvailableProvider], but null while the answer is not known: the
/// server's config or the account's permissions are still loading, or could
/// not be read. For callers that remove something when the calendar is off,
/// such as scheduled reminders.
final calendarAccessProvider = Provider<bool?>((ref) {
  final api = ref.watch(apiServiceProvider);
  ref.watch(openWebUiAuthSessionEpochProvider);
  final user = ref.watch(currentUserProvider2);
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  final permissions =
      ref.watch(accountPermissionsProvider) ??
      (user?.role == 'admin' ? const <String, dynamic>{} : null);
  if (api == null) return null;
  if (config == null || config.serverId != api.serverConfig.id) return null;
  if (config.enableCalendar != true) return false;
  if (permissions == null) return null;
  return calendarPermitted(
    config: config,
    serverId: api.serverConfig.id,
    user: user,
    permissions: permissions,
  );
});

/// The zone the calendar shows and edits in: the device's, which the user chose
/// over the account's.
final calendarZoneProvider = Provider<CalendarZone>(
  (ref) => const DeviceCalendarZone(),
);

/// The current time, replaceable so a test can fix "today".
final calendarClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

/// How many days one agenda page spans.
const int calendarAgendaDays = 14;

// A refused or failed load is shown as it is. Riverpod's default would send
// the same authenticated request again, up to ten times, behind the user's
// back; the user's own refresh is the retry.
Duration? _doNotRetryCalendarLoad(int retryCount, Object error) => null;

/// The signed-in account's Open WebUI calendars and the agenda over them, kept
/// on the server.
///
/// Use is online only: the server owns events and expands recurring ones, so
/// nothing here stores, queues or expands anything on the device. Every
/// operation, loads included, is admitted for a [CalendarOwner] and rechecks
/// that account's capability before it sends.
@Riverpod(keepAlive: true, retry: _doNotRetryCalendarLoad)
class CalendarAgenda extends _$CalendarAgenda {
  int _loadGeneration = 0;

  /// The newest load whose answer is shown.
  int _shownGeneration = 0;
  late CalendarRange _range;
  Set<String> _filter = const <String>{};

  /// The newest answer to each invitation, by event id, until an agenda that
  /// was read after the server took it.
  final _answers = <String, _Answer>{};

  final _answersTo = <String, int>{};

  /// The other changes shown at once, in the order asked for, each until an
  /// agenda that was read after the server took it.
  final _changes = <_Change>[];

  /// The events made here, by the id of the app's own that each keeps: the server
  /// gives its id only with its answer, and an open page, a row or a change on its
  /// way would lose the event then.
  final _made = <String, _Change>{};

  /// Those ids, by the server's.
  final _ownIds = <String, String>{};

  /// By id, an event whose last change was refused, as it was before that. One of a
  /// series has its times from the server alone.
  final _beforeRefused = <String, CalendarEventModel>{};

  /// The last new default asked for: an account's are sent one at a time.
  ({CalendarOwner owner, Future<void> over})? _defaultAsked;

  /// A change was shown, or taken back, while the agenda was built anew.
  /// Riverpod drops what a build still brings once the state is set, so the
  /// agenda has to be read again.
  bool _buildDropped = false;

  /// The account each agenda this notifier made was read for, kept on the
  /// data itself. Riverpod keeps the last published value while a rebuild
  /// for another account loads, and a build superseded by a newer one never
  /// publishes what it read: only the value shown says whose it is.
  final _readFor = Expando<CalendarOwner>('calendar agenda account');

  /// The changes an event was read with that its server did not have yet
  /// ([fetchEvent]).
  final _changesIn = Expando<List<_Change>>('calendar event changes');

  /// The agenda as it was read, by the one shown with changes over it.
  final _asRead = Expando<CalendarAgendaData>('calendar agenda as read');

  @override
  Future<CalendarAgendaData> build() async {
    ref.watch(activeServerProvider.select((s) => s.asData?.value?.id));
    // A same-server account switch keeps the same ApiService, so the auth
    // session is what retires one account's calendar for the next.
    ref.watch(openWebUiAuthSessionEpochProvider);
    ref.watch(calendarAvailableProvider);
    final apiAlive = ref.watch(apiServiceProvider.select((a) => a != null));
    _range = _defaultRange();
    _filter = const <String>{};
    _answers.removeWhere((_, answer) => !_isCurrent(answer.owner));
    _changes.removeWhere((change) => !_isCurrent(change.owner));
    _made.removeWhere((_, change) => !_isCurrent(change.owner));
    _ownIds.removeWhere((_, id) => !_made.containsKey(id));
    _beforeRefused.clear();
    if (_defaultAsked case final last? when !_isCurrent(last.owner)) {
      _defaultAsked = null;
    }
    _buildDropped = false;
    // A read under way is older than this one.
    final generation = ++_loadGeneration;
    final owner = apiAlive ? captureOwner() : null;
    if (owner == null) return CalendarAgendaData(range: _range);

    final taken = _taken();
    final data = await _load(owner);
    if (!_isCurrent(owner)) return CalendarAgendaData(range: _range);
    // One asked for since is shown already, and has the changes let go of then.
    if (_shownGeneration > generation) {
      if (agendaOf(owner) case final shown?) {
        return _withChanges(_asRead[shown] ?? shown);
      }
    }
    _shownGeneration = generation;
    _letGo(taken);
    return _withChanges(data);
  }

  /// The account that is signed in now, for a surface to hold until it acts.
  /// Null when no signed-in account can own a calendar at the moment.
  CalendarOwner? captureOwner() {
    final api = ref.read(apiServiceProvider);
    final user = ref.read(currentUserProvider2);
    if (api == null || user == null) return null;
    final ownership = captureOpenWebUiCacheOwnership(ref, api: api);
    if (ownership == null) return null;
    return CalendarOwner._(api, api.captureAuthSnapshot(), ownership, user.id);
  }

  /// Whether [owner] is still the signed-in account.
  bool isCurrentOwner(CalendarOwner owner) => _isCurrent(owner);

  /// The agenda shown now when it was read for [owner], still signed in;
  /// otherwise null. The last account's, kept while the next one's first
  /// read is under way, is never [owner]'s.
  CalendarAgendaData? agendaOf(CalendarOwner owner) {
    final data = state.value;
    final readFor = data == null ? null : _readFor[data];
    if (readFor == null || !_isCurrent(readFor) || !_isCurrent(owner)) {
      return null;
    }
    return data;
  }

  /// Reloads the agenda for [owner], optionally over another [range] or limited
  /// to other calendars. A result that arrives after the account has changed is
  /// dropped.
  Future<void> refresh({
    required CalendarOwner owner,
    CalendarRange? range,
    Set<String>? filter,
  }) async {
    if (!_isCurrent(owner)) return;
    final changed =
        (range != null && range != _range) ||
        (filter != null && !_sameSet(filter, _filter));
    _range = range ?? _range;
    _filter = filter ?? _filter;
    if (!state.hasValue) state = const AsyncLoading<CalendarAgendaData>();
    await _reload(owner, restart: changed);
  }

  /// One stored event, read from the server. It needs read access to the
  /// event's calendar, so an invitation the account can only see through the
  /// agenda is a 403 here that the caller must not treat as the event being
  /// gone. An answer that arrives after the account changed is dropped.
  Future<CalendarEventModel> fetchEvent(
    String eventId, {
    required CalendarOwner owner,
  }) async {
    final operation = await _admit(owner);
    final before = [..._changes];
    final made = _made[eventId];
    final event = made != null && !made.over.isCompleted
        ? made.making!
        : _named(
            await operation.api.getCalendarEvent(
              await _serverId(eventId),
              authSnapshot: operation.owner._auth,
            ),
          );
    // Read while a change was on its way, it can be from before that.
    final changes = [
      for (final change in {...before, ..._changes})
        if (change.eventId == eventId && !change.refused) change,
    ];
    final shown = changes.fold(
      _stillOwned(owner, event),
      (CalendarEventModel event, change) =>
          event.changedBy(change.update, series: change.series),
    );
    if (changes.isNotEmpty) _changesIn[shown] = changes;
    return shown;
  }

  /// Whether a change of event [eventId] is on its way: read until then, it is
  /// shown as it will be, and is to be read again after.
  bool isChanging(String eventId) =>
      _changes.any((change) => change.eventId == eventId);

  /// [event], an open page's, once its changes are over ([isChanging]): as the agenda
  /// has it, or where that was read for other days since, as it was before the last
  /// change, if that was refused.
  CalendarEventModel afterChange(
    CalendarEventModel event, {
    required CalendarOwner owner,
  }) {
    final data = agendaOf(owner);
    if (data == null) return event;
    return data.items
            .whereType<CalendarEventModel>()
            .where((item) => item.key == event.key)
            .firstOrNull ??
        _beforeRefused[event.id] ??
        event;
  }

  /// The occurrence of event [eventId] that starts at [startAtNs] (the one a
  /// reminder was for), read for [owner] whatever range and calendars the
  /// agenda shows; null when the server has no such occurrence now, because
  /// the event moved or was deleted.
  Future<CalendarEventModel?> findOccurrence(
    String eventId, {
    required int startAtNs,
    required CalendarOwner owner,
  }) async {
    final operation = await _admit(owner);
    final zone = ref.read(calendarZoneProvider);
    final items = await operation.api.getCalendarEvents(
      startIso: isoWithOffset(startAtNs, zone),
      endIso: isoWithOffset(startAtNs + 60 * 1000000000, zone),
      authSnapshot: owner._auth,
    );
    final found = items.whereType<CalendarEventModel>().map(_named).where(
      (item) =>
          item.id == (_ownIds[eventId] ?? eventId) &&
          item.startAtNs == startAtNs,
    );
    return _stillOwned(owner, found.isEmpty ? null : found.first);
  }

  /// [makeEvent], for who waits until it is made.
  Future<CalendarEventModel> createEvent(
    CalendarEventForm form, {
    required CalendarOwner owner,
  }) => makeEvent(form, owner: owner).made;

  /// Makes [form]'s event. The destination calendar has to be one the account
  /// can write to.
  ///
  /// The agenda has it at once, by an id of its own that it keeps; what is asked of it
  /// meanwhile goes out after it. Refused, it is gone again with that, and
  /// [unmade] has it. [inPlaceOf]: the id of one that was not made, and is not to be
  /// told of any more.
  ({CalendarEventModel event, Future<CalendarEventModel> made}) makeEvent(
    CalendarEventForm form, {
    required CalendarOwner owner,
    String? inPlaceOf,
  }) {
    _made.remove(inPlaceOf);
    final event = form.asEvent('own_${const Uuid().v4()}', userId: owner.userId);
    final change = _Change(owner, event);
    // One after the other: what comes of the first is known before the next is made.
    final alike = [
      for (final other in _made.values)
        if (other.making!.isLike(event)) other.over.future,
    ];
    final pressedAt = ref.read(calendarClockProvider)();
    final data = agendaOf(owner);
    final before = {
      if (data != null)
        for (final item in (_asRead[data] ?? data).items)
          if (item is CalendarEventModel) item.id,
    };
    bool isNew(CalendarEventModel item) =>
        !before.contains(item.id) &&
        !_made.containsKey(item.id) &&
        !_ownIds.containsKey(item.id) &&
        item.isLike(event);
    bool may(CalendarAgendaData? data) =>
        form.calendarId != scheduledTasksCalendarId &&
        (data?.calendars.any(
              (calendar) =>
                  calendar.id == form.calendarId &&
                  data.access!.canWrite(calendar),
            ) ??
            false);
    _made[event.id] = change;
    final made = _atOnce(
      owner,
      change: change,
      shows: data?.access != null && may(data),
      shown: (data) {
        final events = data.items.whereType<CalendarEventModel>();
        if (events.any((item) => item.id == event.id)) return data;
        // Read after it was made, and before the answer came.
        final read = change.taken ? null : events.where(isNew).firstOrNull;
        return data.copyWith(
          items: [
            for (final item in data.items)
              if (read != null &&
                  item is CalendarEventModel &&
                  item.id == read.id)
                item.named(event.id)
              else
                item,
            if (read == null && data.covers(event)) event,
          ].sortedBy<num>((item) => item.startAtNs),
        );
      },
      send: () async {
        await Future.wait(alike);
        final operation = await _admit(owner);
        if (!may(_requireAgenda(owner))) {
          throw const CalendarPermissionException(CalendarDenial.notWritable);
        }
        CalendarEventModel stored;
        try {
          stored = await operation.api.createCalendarEvent(
            form,
            authSnapshot: operation.owner._auth,
          );
        } on DioException catch (error) {
          // Without the server's word it can be there all the same.
          final found = (error.response?.statusCode ?? 500) < 500
              ? null
              : await _findMade(event, owner, isNew, since: pressedAt);
          if (found == null) rethrow;
          stored = found;
        }
        if (_isCurrent(owner)) _ownIds[stored.id] = event.id;
        return _named(stored);
      },
    );
    return (event: event, made: made);
  }

  /// The event that [isNew], made since [since] by the server's own time, where it
  /// tells one: the first of several. Null too where the server doesn't answer.
  Future<CalendarEventModel?> _findMade(
    CalendarEventModel event,
    CalendarOwner owner,
    bool Function(CalendarEventModel event) isNew, {
    required DateTime since,
  }) async {
    final zone = ref.read(calendarZoneProvider);
    try {
      final read = await owner._api.readCalendarEvents(
        startIso: isoWithOffset(event.startAtNs, zone),
        endIso: isoWithOffset(event.startAtNs + 60 * 1000000000, zone),
        calendarIds: [event.calendarId],
        authSnapshot: owner._auth,
      );
      if (!_isCurrent(owner)) return null;
      final ago = ref.read(calendarClockProvider)().difference(since);
      final pressedAt = read.answeredAt?.subtract(ago).microsecondsSinceEpoch;
      return read.items
          .whereType<CalendarEventModel>()
          .where(isNew)
          .where(
            (item) =>
                pressedAt == null ||
                item.createdAtNs == null ||
                item.createdAtNs! >= pressedAt * 1000,
          )
          .sortedBy<num>((item) => item.createdAtNs ?? 0)
          .firstOrNull;
    } on Object {
      return null;
    }
  }

  /// Whether event [eventId] was to be made here, and was not.
  bool isUnmade(String eventId) => _made[eventId]?.refused ?? false;

  /// Event [eventId], which was not made ([isUnmade]), with what was changed in it
  /// since; null where it was deleted since, or is made in another's place.
  CalendarEventModel? unmade(String eventId) {
    final change = _made[eventId];
    if (change == null || !change.refused || change.deleted) return null;
    return change.later.fold(
      change.making!,
      (event, later) => event!.changedBy(later._own, series: false),
    );
  }

  /// Event [eventId], which was not made, is not wanted any more either.
  void letGo(String eventId) => _made[eventId]?.deleted = true;

  /// The id to ask the server for event [id] with, once it has one.
  Future<String> _serverId(String id) async {
    final change = _made[id];
    if (change == null) return id;
    await change.over.future;
    return _ownIds.entries
            .where((entry) => entry.value == id)
            .firstOrNull
            ?.key ??
        (throw const CalendarEventNotMadeException());
  }

  /// [event], as the server has it, by the id it goes by here.
  CalendarEventModel _named(CalendarEventModel event) {
    final id = _ownIds[event.id];
    return id == null ? event : event.named(id);
  }

  /// Applies [update] to [event], which is the event as the editor loaded it.
  ///
  /// The server requires write access to the event's calendar, and to the
  /// destination as well when [update] moves it, so both are checked here from
  /// the calendars the account can see. Only an ordinary event can be edited;
  /// an attendee who can only see the event through an invitation cannot.
  ///
  /// The agenda has it at once, and the event as it was when the server refuses.
  /// It goes out after the earlier ones of the event; where one that [event] was
  /// read with was refused, it is in this one.
  Future<CalendarEventModel> updateEvent(
    CalendarEventModel event,
    CalendarEventUpdate update, {
    required CalendarOwner owner,
  }) {
    final change = _Change.ofEvent(
      owner,
      event,
      update,
      builtOn: _changesIn[event] ?? const [],
    );
    _made[event.id]?.later.add(change);
    final earlier = [
      for (final change in _changes)
        if (change.eventId == event.id) change.over.future,
    ];
    CalendarDenial? denied(CalendarAgendaData? data) {
      final destination = change.update.destinationCalendarId;
      final access = data?.access;
      if (access == null || !access.canEdit(event, data!.calendars)) {
        return CalendarDenial.notWritable;
      }
      if (destination != null &&
          destination != event.calendarId &&
          (destination == scheduledTasksCalendarId ||
              !data.calendars.any(
                (c) => c.id == destination && access.canWrite(c),
              ))) {
        return CalendarDenial.destinationNotWritable;
      }
      return null;
    }

    return _atOnce(
      owner,
      shows: event.isStored && denied(agendaOf(owner)) == null,
      change: change,
      shown: (data) {
        final update = change.update;
        bool mine(CalendarAgendaItem item) =>
            item is CalendarEventModel && item.id == event.id;
        final listed = data.items.whereType<CalendarEventModel>().where(mine);
        final moves =
            !change.series &&
            const {
              'start_at',
              'end_at',
              'calendar_id',
            }.any(update.fields.containsKey);
        if (!moves) {
          return data.copyWith(
            items: [
              for (final item in data.items)
                if (item is! CalendarEventModel || !mine(item))
                  item
                else if (item.changedBy(update, series: change.series)
                    case final changed
                    when changed.calendarId == item.calendarId ||
                        data.shows(changed))
                  changed,
            ],
          );
        }
        // Read for the days or the calendars it goes to, the agenda lacks it.
        final moved = (listed.firstOrNull ?? event).changedBy(
          update,
          series: false,
        );
        return data.copyWith(
          items: [
            ...data.items.whereNot(mine),
            if (data.covers(moved)) moved,
          ].sortedBy<num>((item) => item.startAtNs),
        );
      },
      send: () async {
        await Future.wait(earlier);
        final operation = await _admit(owner);
        final data = _requireAgenda(owner);
        _requireStored(event);
        if (denied(data) case final denial?) {
          throw CalendarPermissionException(denial);
        }
        return _named(
          await operation.api.updateCalendarEvent(
            await _serverId(event.id),
            change.update,
            authSnapshot: operation.owner._auth,
          ),
        );
      },
    );
  }

  /// Deletes [event], a recurring event's whole series included: the server has
  /// no way to delete one occurrence.
  ///
  /// It is gone from the agenda at once, and back when the server refuses.
  Future<void> deleteEvent(
    CalendarEventModel event, {
    required CalendarOwner owner,
  }) {
    bool may(CalendarAgendaData? data) =>
        data?.access?.canEdit(event, data.calendars) ?? false;
    final made = _made[event.id]?..deleted = true;
    return _atOnce(
      owner,
      shows: event.isStored && may(agendaOf(owner)),
      shown: (data) => data.copyWith(
        items: [
          for (final item in data.items)
            if (item is! CalendarEventModel || item.id != event.id) item,
        ],
      ),
      send: () async {
        try {
          final operation = await _admit(owner);
          final data = _requireAgenda(owner);
          _requireStored(event);
          if (!may(data)) {
            throw const CalendarPermissionException(CalendarDenial.notWritable);
          }
          await operation.api.deleteCalendarEvent(
            await _serverId(event.id),
            authSnapshot: operation.owner._auth,
          );
        } on CalendarEventNotMadeException {
          // Gone all the same.
        } catch (_) {
          made?.deleted = false;
          rethrow;
        }
      },
    );
  }

  /// Has the agenda [shown] with a change until one read after [send], if it
  /// [shows]. Refused, it is gone again, and this throws.
  Future<T> _atOnce<T>(
    CalendarOwner owner, {
    required bool shows,
    required CalendarAgendaData Function(CalendarAgendaData data) shown,
    required Future<T> Function() send,
    _Change? change,
  }) async {
    change ??= _Change(owner);
    change.shown = shown;
    if (shows) {
      _changes.add(change);
      _showChanges();
    }
    final T answer;
    try {
      answer = await send();
    } catch (_) {
      change
        ..refused = true
        ..over.complete();
      if (change.before case final before?
          when !change.series && _isCurrent(owner)) {
        // What it was built on and was refused is none of the event either.
        change._builtOn.any((earlier) => earlier.refused)
            ? _beforeRefused.putIfAbsent(before.id, () => before)
            : _beforeRefused[before.id] = before;
      }
      final making = change.making;
      final shown = _changes.remove(change);
      // With it goes what was asked of it.
      if (making != null) _changes.removeWhere((c) => c.eventId == making.id);
      if (shown) _showChanges();
      // Told first: a page that reads meanwhile could be closed before.
      if (_buildDropped) unawaited(_reload(owner));
      rethrow;
    }
    change
      ..taken = true
      ..over.complete();
    if (_isCurrent(owner)) _beforeRefused.remove(change.before?.id);
    await _reload(owner);
    return answer;
  }

  CalendarAgendaData _requireAgenda(CalendarOwner owner) {
    final data = agendaOf(owner);
    if (data?.access == null) {
      throw const CalendarPermissionException(CalendarDenial.notLoaded);
    }
    return data!;
  }

  /// Records the account's own answer to [event]'s invitation. This is open to
  /// any invited person: it needs no calendar access, and it is the only change
  /// an attendee can make.
  ///
  /// It shows in the agenda at once ([CalendarAccess.answers]), and is as it was
  /// before if the server refuses it. Of several to one event, one is asked for
  /// at a time and the newest counts: one that was replaced before it went out,
  /// or refused since, ends as the newest does.
  Future<CalendarRsvp> respond(
    CalendarEventModel event,
    CalendarRsvp status, {
    required CalendarOwner owner,
  }) {
    if (!calendarRsvpChoices.contains(status)) {
      return Future.error(ArgumentError.value(status, 'status'));
    }
    _answersTo[event.id] = answersTo(event.id) + 1;
    // As a page reads it ([agendaOf]), also while the agenda is built anew.
    final access = agendaOf(owner)?.access;
    if (access == null || !event.isStored || !access.canRsvp(event)) {
      return _answerUnseen(event, status, owner);
    }
    final before = _answers[event.id];
    final mine = _Answer(status, owner);
    before?.next = mine;
    _answers[event.id] = mine;
    _showChanges();
    return mine.result = _answer(event, mine, before)..ignore();
  }

  /// How often event [eventId] was answered from here, whatever page it was. One that
  /// was replaced ends as the newest does: what it is refused with is that one's to tell.
  int answersTo(String eventId) => _answersTo[eventId] ?? 0;

  /// An answer that no agenda shows yet, or one to be refused.
  Future<CalendarRsvp> _answerUnseen(
    CalendarEventModel event,
    CalendarRsvp status,
    CalendarOwner owner,
  ) async {
    final stored = await _sendAnswer(event, status, owner);
    await _reload(owner);
    return stored!;
  }

  Future<CalendarRsvp> _answer(
    CalendarEventModel event,
    _Answer mine,
    _Answer? before,
  ) async {
    CalendarRsvp? stored;
    (Object, StackTrace)? refused;
    try {
      await before?.over.future;
      mine.taken = before == null || before.stored == null
          ? before?.taken
          : before;
      if (mine.next == null) {
        stored = await _sendAnswer(
          event,
          mine.wanted,
          mine.owner,
          replaced: () => mine.next != null,
        );
      }
    } catch (error, stackTrace) {
      refused = (error, stackTrace);
    }
    mine
      ..stored = stored
      ..over.complete();
    if (mine.next case final next?) return stored ?? await next.result;

    if (refused != null && identical(_answers[event.id], mine)) {
      final taken = mine.taken;
      if (taken == null) {
        _answers.remove(event.id);
      } else {
        _answers[event.id] = taken..next = null;
      }
    }
    _showChanges();
    if (refused case (final error, final stackTrace)?) {
      // Told first: a page that reads meanwhile could be closed before.
      if (mine.taken != null || _buildDropped) unawaited(_reload(mine.owner));
      Error.throwWithStackTrace(error, stackTrace);
    }
    await _reload(mine.owner);
    return stored!;
  }

  /// The changes that an agenda read from now on has, or what replaced them.
  Set<Object> _taken() => {
    for (final answer in _answers.values)
      if (answer.stored != null) answer,
    for (final change in _changes)
      if (change.taken) change,
  };

  /// An agenda was read that has the [taken] changes itself.
  void _letGo(Set<Object> taken) {
    _answers.removeWhere((_, answer) => taken.contains(answer));
    _changes.removeWhere(taken.contains);
  }

  /// [data], as it was read, with the changes it was read without.
  CalendarAgendaData _withChanges(CalendarAgendaData data) {
    final access = data.access;
    if (access == null ||
        _answers.isEmpty && _changes.isEmpty && _ownIds.isEmpty) {
      return data;
    }
    final named = data.copyWith(
      items: [
        for (final item in data.items)
          if (item is! CalendarEventModel)
            item
          // One made here and deleted is in no list any more, whenever that was read.
          else if (_named(item) case final event
              when !(_made[event.id]?.deleted ?? false))
            event,
      ],
    );
    final changed = _changes.fold(named, (data, change) => change.shown(data));
    final shown = changed.copyWith(
      access: access.withAnswers(
        {
          for (final MapEntry(:key, :value) in _answers.entries)
            key: value.stored ?? value.wanted,
        },
        {
          for (final MapEntry(:key, :value) in _answers.entries)
            if (value.stored == null) key,
        },
      ),
    );
    _readFor[shown] = _readFor[data];
    _asRead[shown] = data;
    return shown;
  }

  void _showChanges() {
    if (!ref.mounted) return;
    if (state.value case final data? when _readFor[data] != null) {
      _buildDropped |= state.isLoading;
      state = AsyncData(_withChanges(_asRead[data] ?? data));
    }
  }

  /// Null where it was [replaced] before it could go out.
  Future<CalendarRsvp?> _sendAnswer(
    CalendarEventModel event,
    CalendarRsvp status,
    CalendarOwner owner, {
    bool Function()? replaced,
  }) async {
    final operation = await _admit(owner);
    if (replaced?.call() ?? false) return null;
    final access = agendaOf(owner)?.access;
    if (access == null) {
      throw const CalendarPermissionException(CalendarDenial.notLoaded);
    }
    _requireStored(event);
    if (!access.canRsvp(event)) {
      throw const CalendarPermissionException(CalendarDenial.notInvited);
    }
    return operation.api.rsvpCalendarEvent(
      await _serverId(event.id),
      status,
      authSnapshot: operation.owner._auth,
    );
  }

  /// Creates a private calendar for the account, so a user who has none to
  /// write to can still create an event.
  Future<CalendarModel> createCalendar(
    CalendarForm form, {
    required CalendarOwner owner,
  }) async {
    final operation = await _admit(owner);
    final created = await operation.api.createCalendar(
      form,
      authSnapshot: operation.owner._auth,
    );
    await _reload(owner);
    return created;
  }

  /// Makes [calendar] the account's default. Only the account's own stored
  /// calendars qualify: the server clears every default the account has before
  /// it looks the calendar up, so a shared or virtual one must never be sent.
  ///
  /// It shows at once, and the one before it again when the server refuses. Of
  /// several the last counts: only its refusal is thrown.
  Future<void> makeDefault(
    CalendarModel calendar, {
    required CalendarOwner owner,
  }) async {
    // One of an account before is nothing to this one's.
    if (!_isCurrent(owner)) throw CalendarOwnerChangedException();
    final last = _defaultAsked;
    final before = last != null && _isCurrent(last.owner) ? last.over : null;
    final asked = Completer<void>();
    final mine = _defaultAsked = (owner: owner, over: asked.future);
    try {
      await _makeDefault(calendar, owner, before: before, asked: asked);
    } catch (_) {
      if (_defaultAsked == mine || !_isCurrent(owner)) rethrow;
    }
  }

  Future<void> _makeDefault(
    CalendarModel calendar,
    CalendarOwner owner, {
    required Future<void>? before,
    required Completer<void> asked,
  }) {
    return _atOnce(
      owner,
      shows: agendaOf(owner)?.access?.canMakeDefault(calendar) ?? false,
      shown: (data) => data.copyWith(
        calendars: [
          for (final one in data.calendars)
            // Another owner's default is theirs.
            data.access!.owns(one)
                ? one.withDefault(one.id == calendar.id)
                : one,
        ],
      ),
      send: () async {
        try {
          await before;
          final operation = await _admit(owner);
          if (!_requireAgenda(owner).access!.canMakeDefault(calendar)) {
            throw const CalendarPermissionException(
              CalendarDenial.notOwnCalendar,
            );
          }
          await operation.api.setDefaultCalendar(
            calendar.id,
            authSnapshot: operation.owner._auth,
          );
        } finally {
          asked.complete();
        }
      },
    );
  }

  /// A page of events matching [query] in the calendars the account can read.
  Future<CalendarEventSearchPage> search(
    String query, {
    int skip = 0,
    int limit = 30,
    required CalendarOwner owner,
  }) async {
    final operation = await _admit(owner);
    final page = await operation.api.searchCalendarEvents(
      query: query,
      skip: skip,
      limit: limit,
      authSnapshot: operation.owner._auth,
    );
    return _stillOwned(
      owner,
      CalendarEventSearchPage(
        items: [for (final event in page.items) _named(event)],
        total: page.total,
      ),
    );
  }

  void _requireStored(CalendarEventModel event) {
    if (!event.isStored) {
      throw const CalendarPermissionException(
        CalendarDenial.scheduledTaskEntry,
      );
    }
  }

  CalendarRange _defaultRange() {
    final zone = ref.read(calendarZoneProvider);
    final now = ref.read(calendarClockProvider)().toUtc();
    final today = wallTimeAt(now.microsecondsSinceEpoch * 1000, zone);
    return CalendarRange.days(today, calendarAgendaDays, zone: zone);
  }

  bool _isCurrent(CalendarOwner owner) =>
      ref.mounted && openWebUiCacheOwnershipIsCurrent(ref, owner._ownership);

  /// [answer] for a read, once [owner] is confirmed to still be signed in.
  /// Writes do not use this: a request already accepted for the account stays
  /// accepted, and the surface decides what to show the new one.
  T _stillOwned<T>(CalendarOwner owner, T answer) {
    if (!_isCurrent(owner)) throw CalendarOwnerChangedException();
    return answer;
  }

  /// Admits one operation for [owner]: the account must still be the signed-in
  /// one, and still be allowed the calendar, both checked after the permission
  /// lookup so a change during it is caught.
  Future<_Admitted> _admit(CalendarOwner owner) async {
    if (!_isCurrent(owner)) throw CalendarOwnerChangedException();

    // Read through the shared providers rather than fetching again. Without an
    // answer the last one counts.
    await _settled(userPermissionsProvider);
    await _settled(backendConfigProvider);
    if (!_isCurrent(owner)) throw CalendarOwnerChangedException();
    if (!_may(owner, calendarPermitted)) {
      await ref.read(userPermissionsRereadsProvider).mayHaveChanged();
      if (!_isCurrent(owner)) throw CalendarOwnerChangedException();
      if (!_may(owner, calendarPermitted)) {
        throw accountPermissionsUnread(
              ref.read,
              switchedOn: (config) => config.enableCalendar,
            ) ??
            const CalendarUnavailableException();
      }
    }
    return _Admitted(
      owner,
      owner._api,
      isAdmin: ref.read(currentUserProvider2)?.role == 'admin',
      scheduledTasksAllowed: _may(owner, automationsPermitted),
    );
  }

  /// [permitted] by what is known now. Not by the provider that watches the
  /// same: this one is built again when that changes.
  bool _may(
    CalendarOwner owner,
    bool Function({
      required BackendConfig? config,
      required String serverId,
      required User? user,
      required Map<String, dynamic> permissions,
    })
    permitted,
  ) => permitted(
    config: settledServerAnswer<BackendConfig?>(
      ref.read(backendConfigProvider),
    ),
    serverId: owner._ownership.serverId,
    user: ref.read(currentUserProvider2),
    permissions: ref.read(accountPermissionsProvider) ?? const {},
  );

  /// The first settled value of [provider], or null when it failed or this
  /// notifier rebuilt first.
  ///
  /// Awaiting `provider.future` instead can wait forever: a build that an
  /// account switch replaced may never complete, and a Save would spin with no
  /// way out. This notifier rebuilds on every session change, and that also
  /// drops listeners made through its ref, so the rebuild itself ends the wait.
  /// The caller's ownership check then decides what it means.
  Future<({T value})?> _settled<T>(
    ProviderListenable<AsyncValue<T>> provider,
  ) async {
    final settled = Completer<({T value})?>();
    final subscription = ref.listen<AsyncValue<T>>(
      provider,
      fireImmediately: true,
      (_, next) {
        if (next.isLoading || settled.isCompleted) return;
        settled.complete(next.hasError ? null : (value: next.requireValue));
      },
    );
    final stopWatchingRebuild = ref.onDispose(() {
      if (!settled.isCompleted) settled.complete(null);
    });
    try {
      return await settled.future;
    } finally {
      subscription.close();
      stopWatchingRebuild();
    }
  }

  /// Reads the calendars and the agenda for the current range and filter.
  Future<CalendarAgendaData> _load(CalendarOwner owner) async {
    final operation = await _admit(owner);
    final auth = owner._auth;
    final range = _range;
    final listed = await operation.api.getCalendars(authSnapshot: auth);
    // The server hides the virtual calendar from an account without scheduled
    // tasks; drop it here too if the two answers ever disagree.
    final calendars = [
      for (final calendar in listed)
        if (!calendar.isVirtual || operation.scheduledTasksAllowed) calendar,
    ];
    var groups = const <String>{};
    if (!operation.isAdmin) {
      try {
        groups = await operation.api.getCalendarMemberGroupIds(
          authSnapshot: auth,
        );
      } catch (_) {
        // Without the groups, a grant given to one of them cannot be seen, so
        // that calendar reads as read-only. The server still decides.
      }
    }
    final known = {for (final calendar in calendars) calendar.id};
    final filter = {
      for (final id in _filter)
        if (known.contains(id)) id,
    };
    final fetched = await operation.api.getCalendarEvents(
      startIso: range.startIso,
      endIso: range.endIso,
      calendarIds: filter,
      authSnapshot: auth,
    );
    // An occurrence of a recurring event shares its event id with the others;
    // the pair of ids is what tells them apart.
    final byKey = <String, CalendarAgendaItem>{};
    for (final item in fetched) {
      if (item is ScheduledTaskCalendarEntry &&
          !operation.scheduledTasksAllowed) {
        continue;
      }
      byKey[item.key] = item;
    }
    final items = byKey.values.toList()
      ..sort((a, b) {
        final byStart = a.startAtNs.compareTo(b.startAtNs);
        return byStart != 0 ? byStart : a.key.compareTo(b.key);
      });
    final data = CalendarAgendaData(
      range: range,
      calendars: List<CalendarModel>.unmodifiable(calendars),
      access: CalendarAccess(
        userId: owner.userId,
        isAdmin: operation.isAdmin,
        groupIds: groups,
      ),
      filter: Set<String>.unmodifiable(filter),
      items: List<CalendarAgendaItem>.unmodifiable(items),
      scheduledTasksVisible: operation.scheduledTasksAllowed,
    );
    _readFor[data] = owner;
    return data;
  }

  /// Replaces the agenda with the server's, unless a newer load started or the
  /// account changed. A failure keeps the agenda that was showing, marked
  /// stale, unless the range or filter moved, in which case it is the error.
  Future<void> _reload(CalendarOwner owner, {bool restart = false}) async {
    final generation = ++_loadGeneration;
    final shown = state.asData?.value;
    final taken = _taken();
    try {
      final data = await _load(owner);
      if (generation != _loadGeneration || !_isCurrent(owner)) return;
      _letGo(taken);
      _shownGeneration = generation;
      _buildDropped = false;
      state = AsyncData(_withChanges(data));
    } catch (error, stackTrace) {
      if (generation != _loadGeneration || !_isCurrent(owner)) return;
      if (shown == null || restart) {
        state = AsyncError<CalendarAgendaData>(error, stackTrace);
      } else {
        final stale = (_asRead[shown] ?? shown).copyWith(stale: true);
        // Still the account the shown agenda was read for.
        _readFor[stale] = _readFor[shown];
        state = AsyncData(_withChanges(stale));
      }
    }
  }

  bool _sameSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);
}

/// A change shown from the press on.
final class _Change {
  _Change(this.owner, [this.making])
    : before = null,
      series = false,
      _own = const CalendarEventUpdate({}),
      _builtOn = const [];

  _Change.ofEvent(
    this.owner,
    CalendarEventModel event,
    this._own, {
    required List<_Change> builtOn,
  }) : making = null,
       before = event,
       series = event.isRecurring || builtOn.any((change) => change.series),
       _builtOn = builtOn;

  final CalendarOwner owner;
  late final CalendarAgendaData Function(CalendarAgendaData data) shown;

  /// The event it makes, as it was asked for, with what was asked of that since.
  final CalendarEventModel? making;
  final later = <_Change>[];
  bool deleted = false;

  /// The event it is of, where it is a change of one.
  final CalendarEventModel? before;
  String? get eventId => (making ?? before)?.id;

  /// Whether the server may still have that as a series, or is to make it one.
  final bool series;
  final CalendarEventUpdate _own;
  final List<_Change> _builtOn;

  /// What is asked for: with those of the changes it was built on that were
  /// refused, unless a later one that was not has the same field.
  CalendarEventUpdate get update {
    final fields = <String, dynamic>{};
    for (final change in _builtOn) {
      final its = change.update.fields;
      change.refused ? fields.addAll(its) : its.keys.forEach(fields.remove);
    }
    return CalendarEventUpdate({...fields, ..._own.fields});
  }

  bool refused = false;

  /// Completes once the server has taken or refused it.
  final over = Completer<void>();

  /// Whether the server has it.
  bool taken = false;
}

/// An answer to an invitation, from the press on.
final class _Answer {
  _Answer(this.wanted, this.owner);

  final CalendarRsvp wanted;
  final CalendarOwner owner;

  /// The one pressed after it.
  _Answer? next;

  /// The one before it that the server took last.
  _Answer? taken;

  /// What the server has of it.
  CalendarRsvp? stored;

  /// Completes once the server has said something of it, or needn't.
  final over = Completer<void>();
  late final Future<CalendarRsvp> result;
}

/// One admitted operation: the owner, its API, and the capability facts read
/// when it was admitted.
final class _Admitted {
  const _Admitted(
    this.owner,
    this.api, {
    required this.isAdmin,
    required this.scheduledTasksAllowed,
  });

  final CalendarOwner owner;
  final ApiService api;
  final bool isAdmin;
  final bool scheduledTasksAllowed;
}
