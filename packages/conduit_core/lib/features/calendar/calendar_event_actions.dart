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

/// The answers given on one page of an event. They can end in another order than
/// they were pressed in: the newest that was taken counts, and only the newest
/// is told as refused.
final class CalendarReplies {
  int _pressed = 0;
  int _taken = 0;

  /// What the server last took from here.
  CalendarRsvp? answered;

  /// Notes how [reply] ends. Why it was refused, where that is to be told.
  Future<Object?> follow(Future<CalendarRsvp> reply) async {
    final press = ++_pressed;
    try {
      final stored = await reply;
      if (press > _taken) {
        _taken = press;
        answered = stored;
      }
      return null;
    } catch (error) {
      return press == _pressed ? error : null;
    }
  }
}

/// [data] must be the agenda for the account that opened this occurrence.
/// What it knows decides, also once it is out of date: the server has the last word on
/// an action. Without one nothing is known ([unsure]), and nothing is offered.
final class CalendarEventState {
  const CalendarEventState({
    required this.event,
    required this.data,
    this.fresh,
    this.detail = CalendarEventDetail.skipped,
    this.answered,
    this.fetchingForEdit = false,
  });

  final CalendarEventModel event;
  final CalendarAgendaData? data;
  final CalendarEventModel? fresh;
  final CalendarEventDetail detail;

  /// What the server last took from here as the answer: [event] and [fresh]
  /// were read before it, and a declined event leaves the agenda.
  final CalendarRsvp? answered;
  final bool fetchingForEdit;

  CalendarEventModel get shown => fresh ?? event;

  /// A stored series carries its first start, not the chosen occurrence's.
  CalendarEventModel get when => shown.isRecurring ? event : shown;
  CalendarModel? get calendar =>
      data?.calendars.where((c) => c.id == shown.calendarId).firstOrNull;
  bool get shouldFetch =>
      event.isStored && calendar != null && !calendar!.isVirtual;
  bool get responding => data?.access?.answering.contains(shown.id) ?? false;
  bool get busy => responding || fetchingForEdit;

  /// Whether nobody knows what the account may do with the event, which is not that
  /// it may do nothing.
  bool get unsure => data?.access == null;

  bool get _current =>
      !unsure &&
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
      data?.access?.answers[shown.id] ??
      answered ??
      data?.access?.ownAnswer(shown);

  /// Whether the invitation can be answered now, also while an earlier answer
  /// is on its way: the newest one counts.
  bool get canReply => invited && !fetchingForEdit;
}
