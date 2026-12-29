import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/features/calendar/calendar_draft.dart';
import 'package:conduit_core/features/calendar/calendar_event_actions.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/closes_for_chat.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../../../shared/widgets/utility_components.dart';
import '../../../shared/widgets/own_first_text.dart';
import '../../profile/widgets/adaptive_segmented_selector.dart';
import 'calendar_color_dot.dart';
import 'calendar_event_editor.dart';
import 'calendar_format.dart';
import 'calendar_sheet_frame.dart';

/// An invitation outside readable calendars has only the agenda copy.
Future<void> showCalendarEventSheet(
  BuildContext context, {
  required CalendarEventModel event,
  required CalendarOwner owner,
}) {
  return ThemedSheets.showCustom<void>(
    context: context,
    routeSettings: const ClosesForChat(),
    builder: (_) => CalendarEventSheet(event: event, owner: owner),
  );
}

class CalendarEventSheet extends ConsumerStatefulWidget {
  const CalendarEventSheet({
    super.key,
    required this.event,
    required this.owner,
  });

  final CalendarEventModel event;
  final CalendarOwner owner;

  @override
  ConsumerState<CalendarEventSheet> createState() => _CalendarEventSheetState();
}

class _CalendarEventSheetState extends ConsumerState<CalendarEventSheet>
    with HoldsOpen {
  CalendarEventDetail _detail = CalendarEventDetail.skipped;
  CalendarEventModel? _fresh;
  CalendarReply _reply = const CalendarReply();
  bool _fetchingForEdit = false;
  bool _deleting = false;
  String? _error;

  CalendarAgenda get _notifier => ref.read(calendarAgendaProvider.notifier);
  CalendarEventModel get _event => _fresh ?? widget.event;

  @override
  bool get holdsOpen => _state.busy;

  CalendarEventState get _state => CalendarEventState(
    event: widget.event,
    fresh: _fresh,
    detail: _detail,
    data: _notifier.agendaOf(widget.owner),
    reply: _reply,
    fetchingForEdit: _fetchingForEdit,
    deleting: _deleting,
  );

  @override
  void initState() {
    super.initState();
    if (_state.shouldFetch) {
      _detail = CalendarEventDetail.loading;
      _loadDetail();
    }
  }

  /// Refreshes from the event's own record. A refusal keeps only what the agenda
  /// already authorized and turns editing off; the agenda is refreshed so what
  /// the account can see is up to date.
  Future<void> _loadDetail() async {
    try {
      final fetched = await _notifier.fetchEvent(
        _event.id,
        owner: widget.owner,
      );
      if (!mounted) return;
      setState(() {
        _fresh = fetched;
        _detail = CalendarEventDetail.fresh;
      });
    } on DioException catch (error) {
      if (!mounted) return;
      final status = error.response?.statusCode;
      setState(() => _detail = CalendarEventDetail.failure(status));
      if (_detail.refreshAgenda) _notifier.refresh(owner: widget.owner);
    } catch (_) {
      // The account changed or the calendar became unavailable: nothing here
      // may be shown as fresh, and the actions refuse on their own.
      if (mounted) setState(() => _detail = CalendarEventDetail.failed);
    }
  }

  Future<void> _respond(CalendarRsvp status) async {
    final state = _state;
    final reply = state.beginReply(status);
    if (reply == null) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _reply = reply;
      _error = null;
    });
    try {
      final stored = await _notifier.respond(
        state.shown,
        status,
        owner: widget.owner,
      );
      if (mounted) setState(() => _reply = reply.finish(stored));
    } catch (error) {
      if (mounted) {
        setState(() {
          _reply = reply.finish(null);
          _error = calendarErrorText(
            l10n,
            error,
            fallback: l10n.calendarRsvpFailed,
          );
        });
      }
    }
  }

  Future<void> _edit() async {
    if (_state.busy || !_state.canEdit) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _fetchingForEdit = true;
      _error = null;
    });
    CalendarEventModel stored;
    try {
      // The stored event, never an occurrence: an occurrence's start is not the
      // series' start, and a series is edited as a whole.
      stored = await _notifier.fetchEvent(_event.id, owner: widget.owner);
    } catch (error) {
      if (mounted) {
        setState(() {
          _fetchingForEdit = false;
          _error = calendarErrorText(
            l10n,
            error,
            fallback: l10n.calendarEventLoadFailed,
          );
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _fetchingForEdit = false;
      _fresh = stored;
      _detail = CalendarEventDetail.fresh;
    });
    if (!_state.canEdit) return;
    final saved = await showCalendarEventEditor(
      context,
      owner: widget.owner,
      event: stored,
    );
    if (saved == true && mounted) Navigator.of(context).pop();
  }

  Future<void> _delete() async {
    if (_state.busy || !_state.canEdit) return;
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: _event.isRecurring
          ? l10n.calendarEventDeleteSeries
          : l10n.calendarEventDelete,
      message: _event.isRecurring
          ? l10n.calendarEventDeleteSeriesConfirm(_title(l10n))
          : l10n.calendarEventDeleteConfirm(_title(l10n)),
      confirmText: _event.isRecurring
          ? l10n.calendarEventDeleteSeries
          : l10n.calendarEventDelete,
      isDestructive: true,
    );
    if (!confirmed || !mounted || _state.busy || !_state.canEdit) return;
    setState(() {
      _deleting = true;
      _error = null;
    });
    try {
      await _notifier.deleteEvent(_event, owner: widget.owner);
      if (mounted && _notifier.isCurrentOwner(widget.owner)) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = calendarErrorText(
            l10n,
            error,
            fallback: l10n.calendarEventDeleteFailed,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _deleting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final zone = ref.watch(calendarZoneProvider);
    ref.watch(calendarAgendaProvider);
    final state = _state;
    final calendar = state.calendar;
    final shown = state.shown;
    final loading = _detail == CalendarEventDetail.loading;
    final canEdit = state.canEdit;
    final invited = state.invited;
    final answer = state.answer;
    final repeat = CalendarRepeat.fromRule(_event.rrule);
    final valueStyle = theme.bodyMedium?.copyWith(color: theme.textSecondary);

    Widget value(String text, {Widget? leading}) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (leading != null) ...[leading, const SizedBox(width: Spacing.xs)],
        Flexible(
          child: Text(text, overflow: TextOverflow.ellipsis, style: valueStyle),
        ),
      ],
    );

    final details = <Widget>[
      if (calendar != null)
        UtilityRow(
          key: const Key('calendar-event-calendar'),
          title: l10n.calendarFieldCalendar,
          semanticLabel: '${l10n.calendarFieldCalendar}. ${calendar.name}',
          status: value(
            calendar.name,
            leading: CalendarColorDot(
              color: parseCalendarColor(calendar.color),
            ),
          ),
        ),
      if (_event.isRecurring)
        UtilityRow(
          key: const Key('calendar-event-repeat'),
          title: l10n.calendarFieldRepeat,
          semanticLabel:
              '${l10n.calendarFieldRepeat}. ${repeatLabel(l10n, repeat)}',
          status: value(repeatLabel(l10n, repeat)),
        ),
      if (_event.organizerName case final organizer?)
        UtilityRow(
          key: const Key('calendar-event-organizer'),
          title: l10n.calendarFieldOrganizer,
          semanticLabel: '${l10n.calendarFieldOrganizer}. $organizer',
          status: value(organizer),
        ),
      if (shown.attendees.isNotEmpty)
        UtilityRow(
          key: const Key('calendar-event-invited'),
          title: l10n.calendarFieldAttendees,
          semanticLabel:
              '${l10n.calendarFieldAttendees}. ${shown.attendees.length}',
          status: value('${shown.attendees.length}'),
        ),
    ];

    final notice = _detail == CalendarEventDetail.gone
        ? Text(
            l10n.calendarEventGone,
            key: const Key('calendar-event-gone'),
            style: theme.bodySmall?.copyWith(color: theme.error),
          )
        : !canEdit && !loading
        ? Text(
            invited
                ? l10n.calendarEventReadOnly
                : l10n.calendarEventReadOnlyNotInvited,
            key: const Key('calendar-event-read-only'),
            style: theme.bodySmall?.copyWith(color: theme.textSecondary),
          )
        : null;

    final footer = <Widget>[
      if (_error case final message?)
        OwnFirstText(
          message,
          key: const Key('calendar-event-error'),
          style: theme.bodySmall?.copyWith(color: theme.error),
          // The footer stays pinned, so a long message must not crowd out
          // the actions; the whole text is still read out.
          maxLines: 3,
        ),
      if (loading)
        const Center(
          key: Key('calendar-event-loading'),
          child: ConduitLoadingIndicator(isCompact: true),
        )
      else if (canEdit) ...[
        ConduitButton(
          key: const Key('calendar-event-edit'),
          text: _event.isRecurring
              ? l10n.calendarEventEditSeries
              : l10n.calendarEventEdit,
          isFullWidth: true,
          isLoading: _fetchingForEdit,
          onPressed: state.busy ? null : _edit,
        ),
        ConduitButton(
          key: const Key('calendar-event-delete'),
          text: _event.isRecurring
              ? l10n.calendarEventDeleteSeries
              : l10n.calendarEventDelete,
          isDestructive: true,
          isSecondary: true,
          isFullWidth: true,
          isLoading: _deleting,
          onPressed: state.busy ? null : _delete,
        ),
      ],
    ];

    return CalendarSheetFrame(
      title: l10n.calendarEventDetailTitle,
      footer: footer.isEmpty
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < footer.length; i++) ...[
                  if (i > 0) const SizedBox(height: Spacing.sm),
                  footer[i],
                ],
              ],
            ),
      child: ListView(
        shrinkWrap: true,
        children: [
          Text(
            _title(l10n),
            key: const Key('calendar-event-title'),
            style: theme.headingMedium,
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            formatCalendarWhen(
              context,
              l10n,
              startNs: state.when.startAtNs,
              endNs: state.when.endAtNs,
              allDay: state.when.allDay,
              zone: zone,
            ),
            key: const Key('calendar-event-when'),
            style: theme.bodyMedium?.copyWith(color: theme.textSecondary),
          ),
          if (_event.location case final location?) ...[
            const SizedBox(height: Spacing.xs),
            Text(
              location,
              key: const Key('calendar-event-location'),
              style: theme.bodyMedium?.copyWith(color: theme.textSecondary),
            ),
          ],
          if (details.isNotEmpty) ...[
            const SizedBox(height: Spacing.md),
            InsetGroupedList(
              footer: _event.isRecurring ? l10n.calendarEventSeriesNote : null,
              children: details,
            ),
          ],
          if (_event.description case final description?) ...[
            const SizedBox(height: Spacing.md),
            InsetGroupedSection(
              title: l10n.calendarFieldDescription,
              child: Text(
                description,
                key: const Key('calendar-event-description'),
                style: theme.bodyMedium?.copyWith(color: theme.textPrimary),
              ),
            ),
          ],
          if (invited) ...[
            const SizedBox(height: Spacing.lg),
            Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      l10n.calendarRsvpPrompt,
                      style: theme.label?.copyWith(color: theme.textSecondary),
                    ),
                  ),
                ),
                if (state.responding)
                  const ConduitLoadingIndicator(
                    key: Key('calendar-rsvp-sending'),
                    size: IconSize.sm,
                    isCompact: true,
                  ),
              ],
            ),
            const SizedBox(height: Spacing.sm),
            // Held still while an answer is sending, with the choice still
            // shown, so a tap neither clicks nor queues another.
            IgnorePointer(
              ignoring: state.busy,
              child: SizedBox(
                width: double.infinity,
                child: AdaptiveSegmentedSelector<CalendarRsvp>(
                  key: const Key('calendar-rsvp'),
                  value: answer ?? CalendarRsvp.pending,
                  showIcons: false,
                  onChanged: _respond,
                  options: [
                    for (final status in calendarRsvpChoices)
                      (
                        value: status,
                        label: rsvpLabel(l10n, status),
                        cupertinoIcon: CupertinoIcons.circle,
                        materialIcon: Icons.circle_outlined,
                        enabled: true,
                      ),
                  ],
                ),
              ),
            ),
          ],
          if (notice != null) ...[const SizedBox(height: Spacing.md), notice],
        ],
      ),
    );
  }

  String _title(AppLocalizations l10n) =>
      _event.title.isEmpty ? l10n.calendarUntitledEvent : _event.title;
}
