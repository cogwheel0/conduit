import 'package:conduit_core/utils/recency_sections.dart';
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/widgets/timeline_day_headers.dart';

/// The quiet line with the time above a message ([transcriptTimeLines]):
/// "Today · 2:02 PM", else the date with it.
class TranscriptTimeLine extends StatefulWidget {
  const TranscriptTimeLine(this.time, {super.key});

  final DateTime time;

  @override
  State<TranscriptTimeLine> createState() => _TranscriptTimeLineState();
}

class _TranscriptTimeLineState extends State<TranscriptTimeLine>
    with NewDayRebuilds {
  @override
  Widget build(BuildContext context) {
    final now = watchDay();
    final day = timelineDays([widget.time], now: now).single!.day;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final words = timelineDayLabel(
      day,
      AppLocalizations.of(context)!,
      locale: locale,
      now: now,
    );
    final verified = Intl.verifiedLocale(
      locale,
      DateFormat.localeExists,
      onFailure: (_) => 'en',
    );
    final time = LocaleDisplayFormatters.clock(
      verified,
      use24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
    ).format(widget.time.toLocal());
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.sm, bottom: Spacing.md),
      child: Text(
        '$words · $time',
        textAlign: TextAlign.center,
        style: AppTypography.labelSmallStyle.copyWith(
          color: context.conduitTheme.textSecondary,
        ),
      ),
    );
  }
}
