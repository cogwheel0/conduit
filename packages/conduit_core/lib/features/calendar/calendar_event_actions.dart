import 'models/calendar_models.dart';
import 'providers/calendar_providers.dart';

enum CalendarEventDetail {
  skipped,
  loading,
  fresh,
  denied,
  gone,
  failed;

  static CalendarEventDetail failure(int? status) => switch (status) {
    403 => denied,
    404 => gone,
    _ => failed,
  };

  bool get refreshAgenda => this == denied || this == gone;
}

const calendarRsvpChoices = [
  CalendarRsvp.accepted,
  CalendarRsvp.tentative,
  CalendarRsvp.declined,
];

/// Only the submitted answer is optimistic. A refused request leaves the
/// last confirmation in place, or falls back to the event's own answer.
final class CalendarReply {
  const CalendarReply({this.confirmed, this.submitted});
  final CalendarRsvp? confirmed;
  final CalendarRsvp? submitted;

  CalendarReply finish(CalendarRsvp? stored) =>
      CalendarReply(confirmed: stored ?? confirmed);
}

/// [data] must be the agenda for the account that opened this occurrence.
/// A missing or stale agenda may still be displayed but cannot grant actions.
final class CalendarEventState {
  const CalendarEventState({
    required this.event,
    required this.data,
    this.fresh,
    this.detail = CalendarEventDetail.skipped,
    this.reply = const CalendarReply(),
    this.deleting = false,
    this.fetchingForEdit = false,
  });

  final CalendarEventModel event;
  final CalendarAgendaData? data;
  final CalendarEventModel? fresh;
  final CalendarEventDetail detail;
  final CalendarReply reply;
  final bool deleting;
  final bool fetchingForEdit;

  CalendarEventModel get shown => fresh ?? event;

  /// A stored series carries its first start, not the chosen occurrence's.
  CalendarEventModel get when => shown.isRecurring ? event : shown;
  CalendarModel? get calendar =>
      data?.calendars.where((c) => c.id == shown.calendarId).firstOrNull;
  bool get shouldFetch =>
      event.isStored && calendar != null && !calendar!.isVirtual;
  bool get responding => reply.submitted != null;
  bool get busy => responding || deleting || fetchingForEdit;

  bool get _current =>
      data?.stale == false &&
      shown.isStored &&
      shown.id == event.id &&
      !shown.isCancelled &&
      detail != CalendarEventDetail.gone &&
      detail != CalendarEventDetail.loading;

  bool get canEdit =>
      _current &&
      detail != CalendarEventDetail.denied &&
      (data?.access?.canEdit(shown, data!.calendars) ?? false);

  /// An invitation can be answered even without permission to read its calendar.
  bool get invited => _current && (data?.access?.canRsvp(shown) ?? false);
  CalendarRsvp? get answer =>
      reply.submitted ?? reply.confirmed ?? data?.access?.ownAnswer(shown);

  CalendarReply? beginReply(CalendarRsvp status) {
    if (busy || !invited || !calendarRsvpChoices.contains(status)) return null;
    return CalendarReply(confirmed: reply.confirmed, submitted: status);
  }
}
