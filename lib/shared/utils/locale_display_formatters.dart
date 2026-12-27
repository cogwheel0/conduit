import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';

import '../../l10n/app_localizations.dart';

/// Locale-aware formatting for changing values shown throughout the app.
abstract final class LocaleDisplayFormatters {
  static String _locale(BuildContext context) =>
      Localizations.localeOf(context).toLanguageTag();

  static String integer(BuildContext context, num value) =>
      NumberFormat.decimalPattern(_locale(context)).format(value);

  static String compact(BuildContext context, num value) =>
      NumberFormat.compact(locale: _locale(context)).format(value);

  static String percentage(
    BuildContext context,
    num value, {
    int decimalDigits = 0,
  }) {
    final formatter = NumberFormat.percentPattern(_locale(context))
      ..minimumFractionDigits = decimalDigits
      ..maximumFractionDigits = decimalDigits;
    return formatter.format(value);
  }

  static String bytes(BuildContext context, int value) {
    const units = <String>['B', 'KB', 'MB', 'GB', 'TB'];
    var amount = value.toDouble();
    var unit = 0;
    while (amount.abs() >= 1024 && unit < units.length - 1) {
      amount /= 1024;
      unit++;
    }
    final formatter = NumberFormat.decimalPatternDigits(
      locale: _locale(context),
      decimalDigits: unit == 0 || amount.abs() >= 10 ? 0 : 1,
    );
    return '${formatter.format(amount)} ${units[unit]}';
  }

  /// The time of a day in the device's 12 or 24 hour style, for a [locale]
  /// whose date data is loaded.
  static DateFormat clock(String? locale, {required bool use24Hour}) {
    if (use24Hour) return DateFormat.Hm(locale);
    // Most languages' own style has 24 hours, whatever the device is set to.
    final own = DateFormat.jm(locale);
    if (own.pattern!.contains('a')) return own;
    final dayPartFirst = RegExp('^(ja|zh)').hasMatch(own.locale);
    return DateFormat(dayPartFirst ? 'ah:mm' : 'h:mm\u202fa', locale);
  }

  static String shortDate(BuildContext context, DateTime value) =>
      DateFormat.MMMd(_locale(context)).format(value);

  /// [date] as the app's language writes a date, or the default locale's way
  /// when that language's date data is not loaded.
  static String date(
    AppLocalizations l10n,
    DateTime date, {
    bool time = false,
  }) {
    String on(String? locale) {
      final day = DateFormat.yMMMd(locale);
      return (time ? day.add_jm() : day).format(date);
    }

    try {
      return on(l10n.localeName);
    } on Exception {
      return on(null);
    }
  }

  static String compactRelativeTime(BuildContext context, DateTime value) {
    final l10n = AppLocalizations.of(context)!;
    return relativeTime(l10n, value, locale: _locale(context));
  }

  static String relativeTime(
    AppLocalizations l10n,
    DateTime value, {
    String? locale,
    DateTime? now,
    bool fallbackToDate = true,
  }) {
    final difference = (now ?? DateTime.now()).difference(value);
    if (difference.isNegative || difference.inSeconds < 10) {
      return l10n.timeJustNow;
    }
    if (difference.inMinutes < 1) {
      return l10n.timeSecondsAgo(difference.inSeconds);
    }
    if (difference.inHours < 1) {
      return l10n.timeMinutesAgo(difference.inMinutes);
    }
    if (difference.inHours < 24) {
      return l10n.timeHoursAgo(difference.inHours);
    }
    if (!fallbackToDate) return l10n.timeHoursAgo(difference.inHours);
    return DateFormat.MMMd(locale).format(value);
  }
}
