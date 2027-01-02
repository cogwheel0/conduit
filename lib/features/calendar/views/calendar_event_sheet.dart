import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/features/calendar/calendar_draft.dart';
import 'package:conduit_core/features/calendar/calendar_event_actions.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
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

  /// Counts the reads of the event: an older one's answer that comes late says
  /// nothing any more.
  int _reads = 0;

  /// The event as the agenda has it: with a change that was refused since, as it
  /// was before.
  late CalendarEventModel _listed = widget.event;
  final _replies = CalendarReplies();
  bool _fetchingForEdit = false;
  bool _changing = false;
  String? _error;

  CalendarAgenda get _notifier => ref.read(calendarAgendaProvider.notifier);
  CalendarEventModel get _event => _fresh ?? _listed;

  @override
  bool get holdsOpen => _state.busy;

  CalendarEventState get _state => CalendarEventState(
    event: _listed,
    fresh: _fresh,
    detail: _detail,
    data: _notifier.agendaOf(widget.owner),
    answered: _replies.answered,
    fetchingForEdit: _fetchingForEdit,
  );

  @override
  void initState() {
    super.initState();
    _changing = _notifier.isChanging(widget.event.id);
    if (_state.shouldFetch) {
      _detail = CalendarEventDetail.loading;
      _loadDetail();
    }
  }

  /// Read while a change of it was on its way, the event is read again after: it
  /// can have been refused.
  void _followChange() {
    final changing = _notifier.isChanging(widget.event.id);
    if (_changing && !changing && _notifier.isUnmade(widget.event.id)) {
      // A form or a question over it closes first.
      if (ModalRoute.of(context)?.isCurrent ?? false) {
        Navigator.of(context).pop();
      } else {
        setState(() => _detail = CalendarEventDetail.gone);
      }
    } else if (_changing && !changing) {
      _listed = _notifier.afterChange(_listed, owner: widget.owner);
      // What was read before can be what was refused.
      _fresh = null;
      if (_state.shouldFetch) unawaited(_loadDetail());
    }
    _changing = changing;
  }

  /// Refreshes from the event's own record. A refusal keeps only what the agenda
  /// already authorized and turns editing off; the agenda is refreshed so what
  /// the account can see is up to date.
  Future<void> _loadDetail() async {
    final read = ++_reads;
    try {
      final fetched = await _notifier.fetchEvent(
        _event.id,
        owner: widget.owner,
      );
      if (!mounted || read != _reads) return;
      setState(() {
        _fresh = fetched;
        _detail = CalendarEventDetail.fresh;
      });
    } on DioException catch (error) {
      if (!mounted || read != _reads) return;
      final status = error.response?.statusCode;
      // What was read before can be what was refused.
      setState(() {
        _fresh = null;
        _detail = CalendarEventDetail.failure(status);
      });
      if (_detail.refreshAgenda) _notifier.refresh(owner: widget.owner);
    } catch (_) {
      // The account changed or the calendar became unavailable: nothing here
      // may be shown as fresh, and the actions refuse on their own.
      if (!mounted || read != _reads) return;
      setState(() {
        _fresh = null;
        _detail = CalendarEventDetail.failed;
      });
    }
  }

  Future<void> _respond(CalendarRsvp status) async {
    final state = _state;
    if (!state.canReply) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _error = null);
    final (calendar, owner) = (_notifier, widget.owner);
    final reply = calendar.respond(state.shown, status, owner: owner);
    final answer = calendar.answersTo(state.shown.id);
    bool isMeant() =>
        calendar.isCurrentOwner(owner) &&
        calendar.answersTo(state.shown.id) == answer;
    // A sheet that closes is still there, and no longer read.
    final route = ModalRoute.of(context);
    final refused = await _replies.follow(reply);
    if (!mounted || route?.isActive == false) {
      if (refused == null || !isMeant()) return;
      _tellOverTheApp(
        calendarRefusedText(
          l10n,
          l10n.calendarRsvpRefused,
          state.shown,
          refused,
        ),
        isMeant,
      );
      return;
    }
    setState(() {
      if (refused != null) {
        _error = calendarErrorText(
          l10n,
          refused,
          fallback: l10n.calendarRsvpFailed,
        );
      }
    });
  }

  Future<void> _edit() async {
    if (_state.busy || !_state.canEdit) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _fetchingForEdit = true;
      _error = null;
    });
    final read = ++_reads;
    CalendarEventModel stored;
    try {
      // The stored event, never an occurrence: an occurrence's start is not the
      // series' start, and a series is edited as a whole.
      stored = await _notifier.fetchEvent(_event.id, owner: widget.owner);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _fetchingForEdit = false;
        if (read != _reads) return;
        _error = calendarErrorText(
          l10n,
          error,
          fallback: l10n.calendarEventLoadFailed,
        );
      });
      if (read != _reads) return _edit();
      return;
    }
    if (!mounted) return;
    setState(() {
      _fetchingForEdit = false;
      if (read != _reads) return;
      _fresh = stored;
      _detail = CalendarEventDetail.fresh;
    });
    // Read again since, the form is to have what is there now.
    if (read != _reads) return _edit();
    if (!_state.canEdit) return;
    final saved = await showCalendarEventEditor(
      context,
      owner: widget.owner,
      event: stored,
    );
    if (mounted && (saved == true || _notifier.isUnmade(_event.id))) {
      Navigator.of(context).pop();
    }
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
    if (mounted && _notifier.isUnmade(_event.id)) {
      // Nothing is left to delete, nor then to bring back.
      if (confirmed) _notifier.letGo(_event.id);
      return Navigator.of(context).pop();
    }
    if (!confirmed || !mounted || _state.busy || !_state.canEdit) return;
    final (calendar, owner) = (_notifier, widget.owner);
    // Gone from the agenda at once, and this sheet with it.
    final deleted = calendar.deleteEvent(_event, owner: owner);
    Navigator.of(context).pop();
    try {
      await deleted;
    } catch (error) {
      if (!calendar.isCurrentOwner(owner)) return;
      _tellOverTheApp(
        calendarErrorText(
          l10n,
          error,
          fallback: l10n.calendarEventDeleteFailed,
        ),
        () => calendar.isCurrentOwner(owner),
      );
    }
  }

  /// Says why something was refused once this sheet has gone.
  static void _tellOverTheApp(String message, bool Function() whileMeant) {
    final context = NavigationService.context;
    if (context == null || !context.mounted) return;
    UiUtils.showMessage(
      context,
      message,
      isError: true,
      duration: const Duration(seconds: 4),
      foreignWords: true,
      whileMeant: whileMeant,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final zone = ref.watch(calendarZoneProvider);
    final agenda = ref.watch(calendarAgendaProvider);
    ref.listen(calendarAgendaProvider, (_, _) => _followChange());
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
        : state.unsure
        ? agenda.isLoading || loading
              ? null
              : Text(
                  l10n.calendarLoadFailed,
                  key: const Key('calendar-event-unsure'),
                  style: theme.bodySmall?.copyWith(color: theme.textSecondary),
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
      body: (controller) => ListView(
        controller: controller,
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
            Semantics(
              header: true,
              child: Text(
                l10n.calendarRsvpPrompt,
                style: theme.label?.copyWith(color: theme.textSecondary),
              ),
            ),
            const SizedBox(height: Spacing.sm),
            // Held still, with the choice still shown, while the event is being
            // deleted or read for its editor.
            IgnorePointer(
              ignoring: !state.canReply,
              child: SizedBox(
                width: double.infinity,
                child: AdaptiveSegmentedSelector<CalendarRsvp>(
                  key: const Key('calendar-rsvp'),
                  value: answer ?? CalendarRsvp.pending,
                  showIcons: false,
                  semanticLabel: l10n.calendarRsvpPrompt,
                  unchosenLabel: rsvpLabel(l10n, null),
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
