import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/native_sheet_bridge.dart';
import '../theme/theme_extensions.dart';
import 'adaptive_selection_sheet.dart';
import 'conduit_components.dart';
import 'platform_ui/platform_ui.dart' show popupAnchorOf;
import 'themed_sheets.dart' show SheetTitle;

/// Asks for a calendar day, in the picker the platform expects: the native
/// sheet on iOS (a Cupertino wheel when it cannot be shown), and the Material
/// calendar dialog elsewhere.
///
/// Only the year, month and day of [initial], [first] and [last] are read, and
/// [initial] is kept between the other two. Returns the chosen day as a local
/// date at midnight, or null when the picker was dismissed. [title] names what
/// is being picked on the iOS sheets.
Future<DateTime?> showAdaptiveDatePicker(
  BuildContext context, {
  required DateTime initial,
  required DateTime first,
  required DateTime last,
  String? title,
}) async {
  final firstDay = _dateOnly(first);
  final lastDay = _dateOnly(last);
  assert(!lastDay.isBefore(firstDay), 'last must not be before first');
  final initialDay = _clampDay(_dateOnly(initial), firstDay, lastDay);
  final materialL10n = MaterialLocalizations.of(context);

  if (!context.usesCupertinoChrome) {
    final picked = await showDatePicker(
      context: context,
      anchorPoint: popupAnchorOf(context),
      initialDate: initialDay,
      firstDate: firstDay,
      lastDate: lastDay,
      helpText: title,
    );
    return picked == null ? null : _dateOnly(picked);
  }

  if (Platform.isIOS) {
    try {
      // Noon keeps the day the same whichever zone the native side reads the
      // instant in.
      final picked = await NativeSheetBridge.instance.presentDatePicker(
        title: title ?? '',
        initialDate: initialDay.add(const Duration(hours: 12)),
        firstDate: firstDay,
        lastDate: lastDay.add(const Duration(hours: 23, minutes: 59)),
        doneLabel: materialL10n.okButtonLabel,
        cancelLabel: materialL10n.cancelButtonLabel,
        rethrowErrors: true,
      );
      return picked == null ? null : _dateOnly(picked.toLocal());
    } catch (_) {
      // The native sheet could not be shown; the Cupertino one stands in.
    }
    if (!context.mounted) return null;
  }

  var selected = initialDay;
  final picked = await _showCupertinoPickerSheet<DateTime>(
    context,
    title: title,
    onDone: () => selected,
    picker: CupertinoDatePicker(
      mode: CupertinoDatePickerMode.date,
      initialDateTime: initialDay,
      minimumDate: firstDay,
      maximumDate: lastDay,
      onDateTimeChanged: (value) => selected = _dateOnly(value),
    ),
  );
  return picked;
}

/// Asks for a wall clock time, in the picker the platform expects: a Cupertino
/// wheel on iOS and the Material clock dialog elsewhere. Both follow the
/// device's 24-hour setting ([MediaQuery.alwaysUse24HourFormatOf]).
///
/// Returns null when the picker was dismissed. [title] names what is being
/// picked.
Future<TimeOfDay?> showAdaptiveTimePicker(
  BuildContext context, {
  required TimeOfDay initial,
  String? title,
}) async {
  if (!context.usesCupertinoChrome) {
    return showTimePicker(
      context: context,
      anchorPoint: popupAnchorOf(context),
      initialTime: initial,
      helpText: title,
    );
  }

  final use24Hour = MediaQuery.alwaysUse24HourFormatOf(context);
  final now = DateTime.now();
  var selected = initial;
  return _showCupertinoPickerSheet<TimeOfDay>(
    context,
    title: title,
    onDone: () => selected,
    picker: CupertinoDatePicker(
      mode: CupertinoDatePickerMode.time,
      use24hFormat: use24Hour,
      initialDateTime: DateTime(
        now.year,
        now.month,
        now.day,
        initial.hour,
        initial.minute,
      ),
      onDateTimeChanged: (value) =>
          selected = TimeOfDay(hour: value.hour, minute: value.minute),
    ),
  );
}

DateTime _dateOnly(DateTime value) =>
    DateTime(value.year, value.month, value.day);

DateTime _clampDay(DateTime day, DateTime first, DateTime last) {
  if (day.isBefore(first)) return first;
  if (day.isAfter(last)) return last;
  return day;
}

/// The wheel picker sheet: Cancel and OK either side of the title, the wheel
/// below. OK returns what [onDone] reads at that moment.
Future<T?> _showCupertinoPickerSheet<T>(
  BuildContext context, {
  required String? title,
  required T Function() onDone,
  required Widget picker,
}) {
  return showAdaptiveSelectionSheet<T>(
    context: context,
    closesForChat: false,
    builder: (sheetContext) {
      final theme = sheetContext.conduitTheme;
      final materialL10n = MaterialLocalizations.of(sheetContext);
      final heading = SheetTitle(
        title ?? '',
        textAlign: TextAlign.center,
        style: theme.bodyMedium?.copyWith(
          color: theme.textPrimary,
          fontWeight: FontWeight.w600,
        ),
      );
      final cancel = ConduitTextButton(
        text: materialL10n.cancelButtonLabel,
        onPressed: () => Navigator.of(sheetContext).pop(),
      );
      final done = ConduitTextButton(
        key: const Key('adaptive-picker-done'),
        text: materialL10n.okButtonLabel,
        isPrimary: true,
        onPressed: () => Navigator.of(sheetContext).pop(onDone()),
      );
      final large = MediaQuery.textScalerOf(sheetContext).scale(1) > 1.3;
      return SafeArea(
        top: false,
        child: Container(
          key: const Key('adaptive-picker-sheet'),
          decoration: BoxDecoration(
            color: theme.surfaceContainer,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(AppBorderRadius.bottomSheet),
            ),
          ),
          padding: const EdgeInsets.only(bottom: Spacing.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.sm,
                  Spacing.sm,
                  Spacing.sm,
                  Spacing.xs,
                ),
                child: large
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (title != null) heading,
                          OverflowBar(
                            alignment: MainAxisAlignment.spaceBetween,
                            children: [cancel, done],
                          ),
                        ],
                      )
                    : Row(
                        children: [
                          cancel,
                          Expanded(child: heading),
                          done,
                        ],
                      ),
              ),
              // The wheel's standard height on iOS.
              SizedBox(height: 216, child: picker),
            ],
          ),
        ),
      );
    },
  );
}

/// [initial]'s time of day, picked again with [showAdaptiveTimePicker]: the
/// day of [initial] at the hour and minute chosen, or null when the picker
/// was dismissed.
Future<DateTime?> showAdaptiveTimeOfDayPicker(
  BuildContext context, {
  required DateTime initial,
  String? title,
}) async {
  final picked = await showAdaptiveTimePicker(
    context,
    initial: TimeOfDay(hour: initial.hour, minute: initial.minute),
    title: title,
  );
  if (picked == null) return null;
  return DateTime(
    initial.year,
    initial.month,
    initial.day,
    picked.hour,
    picked.minute,
  );
}
