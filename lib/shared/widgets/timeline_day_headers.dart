import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/utils/recency_sections.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';

import '../../l10n/app_localizations.dart';
import '../theme/theme_extensions.dart';

/// A day separator's words: "Today", "Yesterday", else the date in
/// [locale]'s own form, with the year only when it is not [now]'s.
String timelineDayLabel(
  TimelineDay day,
  AppLocalizations l10n, {
  required String locale,
  required DateTime now,
}) {
  switch (day.kind) {
    case TimelineDayKind.today:
      return l10n.today;
    case TimelineDayKind.yesterday:
      return l10n.yesterday;
    case TimelineDayKind.date:
      final verified = Intl.verifiedLocale(
        locale,
        DateFormat.localeExists,
        onFailure: (_) => 'en',
      );
      final format = day.date.year == now.year
          ? DateFormat.MMMMEEEEd(verified)
          : DateFormat.yMMMMEEEEd(verified);
      return format.format(day.date);
  }
}

/// Builds again when the day changes, at midnight or on coming back to the
/// app, for words such as "Today".
mixin NewDayRebuilds<W extends StatefulWidget> on State<W> {
  late final AppLifecycleListener _lifecycle;
  Timer? _dayTimer;
  DateTime? _dayEnd;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _checkDay);
  }

  void _checkDay() {
    if (nextDayStart(clock.now()) != _dayEnd) _dayChanged();
  }

  void _dayChanged() {
    if (!mounted) return;
    // Forgotten so the next build schedules again, even from a timer that
    // fired just short of midnight.
    _dayEnd = null;
    setState(() {});
  }

  /// The time now, for a build that counts on the day it is in.
  @protected
  DateTime watchDay() {
    final now = clock.now();
    final end = nextDayStart(now);
    if (end != _dayEnd) {
      _dayEnd = end;
      _dayTimer?.cancel();
      _dayTimer = Timer(end.difference(now), _dayChanged);
    }
    return now;
  }

  @override
  void dispose() {
    _dayTimer?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }
}

/// The key of the label [TimelineDayHeaders] sticks under its top edge.
const timelineDayStuckLabelKey = ValueKey<String>('timeline-day-stuck');

/// The key of the fade that shows the stuck label only while the list moves.
const timelineDayStuckFadeKey = ValueKey<String>('timeline-day-stuck-fade');

/// A message timeline whose day separators stick under its top edge.
///
/// [builder] builds the timeline's scroll view, whose rows are
/// [TimelineDayRow]s, worded against the time it is given. It runs again when
/// the day changes, at midnight or on coming back to the app. While the timeline scrolls, the day of the row at [stickTop] (from the top
/// of this widget) is drawn there, and the next day's separator pushes it
/// away as it arrives. Only the stuck label repaints per scroll frame, and
/// finding it walks only the rows the list has built.
class TimelineDayHeaders extends StatefulWidget {
  const TimelineDayHeaders({
    super.key,
    required this.stickTop,
    required this.builder,
  });

  final double stickTop;

  final Widget Function(BuildContext context, DateTime now) builder;

  @override
  State<TimelineDayHeaders> createState() => _TimelineDayHeadersState();
}

class _TimelineDayHeadersState extends State<TimelineDayHeaders>
    with NewDayRebuilds {
  final Set<_RenderDayRow> _rows = {};
  final ValueNotifier<TimelineDay?> _shown = ValueNotifier(null);
  final ValueNotifier<bool> _scrolling = ValueNotifier(false);
  _RenderStuckLabel? _label;
  bool _syncScheduled = false;
  void _markMoved() => _label?.markNeedsPaint();

  /// A page that stands past its end once a row went rolls back from within its
  /// layout, where nothing can be built: the label hears of that after the frame.
  bool _isScrolling = false;
  void _scrolls(bool scrolls) {
    _isScrolling = scrolls;
    final binding = SchedulerBinding.instance;
    if (binding.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      _scrolling.value = scrolls;
      return;
    }
    binding.addPostFrameCallback((_) {
      if (mounted) _scrolling.value = _isScrolling;
    });
  }

  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      if (mounted) _shown.value = _label?._resolvedDay;
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _shown.dispose();
    _scrolling.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = watchDay();
    return _DayHeadersScope(
      state: this,
      child: Stack(
        children: [
          NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              // A table or code block in a row scrolls sideways on its own.
              if (notification.depth != 0) return false;
              if (notification is ScrollStartNotification) {
                _scrolls(true);
              } else if (notification is ScrollEndNotification) {
                _scrolls(false);
              }
              _markMoved();
              return false;
            },
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (_) {
                _markMoved();
                return false;
              },
              child: widget.builder(context, now),
            ),
          ),
          Positioned(
            top: widget.stickTop,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: _StuckLabelSlot(
                  state: this,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _scrolling,
                    // Shown at once when the list moves; it lingers, then
                    // fades, once the list rests.
                    builder: (context, scrolling, child) => AnimatedOpacity(
                      key: timelineDayStuckFadeKey,
                      opacity: scrolling ? 1 : 0,
                      duration: scrolling
                          ? const Duration(milliseconds: 120)
                          : const Duration(milliseconds: 1400),
                      curve: scrolling
                          ? Curves.easeOut
                          : const Interval(0.8, 1, curve: Curves.easeOut),
                      child: child,
                    ),
                    child: ValueListenableBuilder<TimelineDay?>(
                      valueListenable: _shown,
                      builder: (context, day, _) => day == null
                          ? const SizedBox.shrink()
                          : TimelineDayLabel(
                              key: timelineDayStuckLabelKey,
                              day: day,
                              now: now,
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DayHeadersScope extends InheritedWidget {
  const _DayHeadersScope({required this.state, required super.child});

  final _TimelineDayHeadersState state;

  @override
  bool updateShouldNotify(_DayHeadersScope oldWidget) =>
      state != oldWidget.state;
}

/// One row of a [TimelineDayHeaders] timeline, with its day's separator
/// above it when it starts the day. A row without a [place] has no day and
/// is passed over when finding the day to stick.
class TimelineDayRow extends StatelessWidget {
  const TimelineDayRow({
    super.key,
    required this.place,
    required this.now,
    required this.child,
  });

  final TimelineDayPlace? place;

  /// The time the separator's words are worded against.
  final DateTime now;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final place = this.place;
    // The same widgets whether or not a separator shows, with [child] last,
    // so a separator coming or going keeps the state of the row under it.
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (place != null && place.startsDay)
          TimelineDayLabel(day: place.day, now: now),
        child,
      ],
    );
    final scope = context
        .getInheritedWidgetOfExactType<_DayHeadersScope>()
        ?.state;
    if (scope == null) return content;
    return _DayRowAnchor(
      state: scope,
      day: place?.day,
      startsDay: place?.startsDay ?? false,
      child: content,
    );
  }
}

/// A small centred day label, read as a header.
class TimelineDayLabel extends StatelessWidget {
  const TimelineDayLabel({super.key, required this.day, required this.now});

  final TimelineDay day;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final label = timelineDayLabel(
      day,
      AppLocalizations.of(context)!,
      locale: Localizations.localeOf(context).toLanguageTag(),
      now: now,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      child: Center(
        child: Semantics(
          header: true,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: theme.surfaceContainer,
              borderRadius: BorderRadius.circular(AppBorderRadius.round),
              border: Border.all(color: theme.cardBorder, width: 0.5),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.sm + Spacing.xs,
                vertical: Spacing.xs,
              ),
              child: Text(
                label,
                textAlign: TextAlign.center,
                style: AppTypography.labelSmallStyle.copyWith(
                  color: theme.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DayRowAnchor extends SingleChildRenderObjectWidget {
  const _DayRowAnchor({
    required this.state,
    required this.day,
    required this.startsDay,
    required super.child,
  });

  final _TimelineDayHeadersState state;
  final TimelineDay? day;
  final bool startsDay;

  @override
  _RenderDayRow createRenderObject(BuildContext context) =>
      _RenderDayRow(state: state, day: day, startsDay: startsDay);

  @override
  void updateRenderObject(BuildContext context, _RenderDayRow renderObject) {
    renderObject
      ..state = state
      ..day = day
      ..startsDay = startsDay;
  }
}

class _RenderDayRow extends RenderProxyBox {
  _RenderDayRow({
    required _TimelineDayHeadersState state,
    required TimelineDay? day,
    required this.startsDay,
  }) : _state = state,
       _day = day;

  _TimelineDayHeadersState _state;
  bool startsDay;

  TimelineDay? get day => _day;
  TimelineDay? _day;
  set day(TimelineDay? value) {
    if (value == _day) return;
    _day = value;
    _state._markMoved();
  }

  set state(_TimelineDayHeadersState value) {
    if (identical(value, _state)) return;
    if (attached) {
      _state._rows.remove(this);
      value._rows.add(this);
    }
    _state = value;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _state._rows.add(this);
    _state._markMoved();
  }

  @override
  void detach() {
    _state._rows.remove(this);
    _state._markMoved();
    super.detach();
  }

  @override
  void performLayout() {
    super.performLayout();
    _state._markMoved();
  }
}

class _StuckLabelSlot extends SingleChildRenderObjectWidget {
  const _StuckLabelSlot({required this.state, required super.child});

  final _TimelineDayHeadersState state;

  @override
  _RenderStuckLabel createRenderObject(BuildContext context) =>
      _RenderStuckLabel(state);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderStuckLabel renderObject,
  ) {
    renderObject.state = state;
  }
}

/// Finds the day to stick when it paints, after the list has laid out, so
/// the label moves in the same frame as the rows.
class _RenderStuckLabel extends RenderProxyBox {
  _RenderStuckLabel(this._state);

  _TimelineDayHeadersState _state;
  TimelineDay? _resolvedDay;

  set state(_TimelineDayHeadersState value) {
    if (identical(value, _state)) return;
    if (identical(_state._label, this)) _state._label = null;
    _state = value;
    if (attached) value._label = this;
  }

  @override
  bool get isRepaintBoundary => true;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _state._label = this;
  }

  @override
  void detach() {
    if (identical(_state._label, this)) _state._label = null;
    super.detach();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final line = localToGlobal(Offset.zero).dy;
    _RenderDayRow? current;
    var currentTop = double.negativeInfinity;
    var nextTop = double.infinity;
    for (final row in _state._rows) {
      if (row.day == null || !row.hasSize) continue;
      final transform = row.getTransformTo(null);
      // A row the list keeps alive off screen has a zero transform.
      if (transform.determinant() == 0) continue;
      final top = MatrixUtils.transformPoint(transform, Offset.zero).dy;
      if (top <= line) {
        if (top > currentTop) {
          current = row;
          currentTop = top;
        }
      } else if (row.startsDay && top < nextTop) {
        nextTop = top;
      }
    }
    final day = current?.day;
    if (day != _resolvedDay) {
      _resolvedDay = day;
      _state._scheduleSync();
    }
    final child = this.child;
    if (child == null || day == null || day != _state._shown.value) return;
    final height = child.size.height;
    final push = (nextTop - (line + height)).clamp(-height, 0.0);
    if (push <= -height) return;
    context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & Size(size.width, height),
      (context, offset) => context.paintChild(child, offset.translate(0, push)),
    );
  }
}
