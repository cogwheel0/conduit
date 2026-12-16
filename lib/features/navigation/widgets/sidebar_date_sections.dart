import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/navigation/models/sidebar_sections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/utils/recency_sections.dart';
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../utils/recency_section_label.dart';
import 'sidebar_section_header.dart';

/// The sidebar's Recent chats under the core's date sections
/// ([sidebarDateSections]) as of [now]: each section's header, then its
/// chats as [rows] draws them. The headers do not collapse.
List<Widget> sidebarDateSectionSlivers(
  BuildContext context,
  List<Conversation> recent, {
  required DateTime now,
  required bool Function() nextIsFirst,
  required Widget Function(List<Conversation> chats) rows,
}) {
  final l10n = AppLocalizations.of(context)!;
  final locale = Localizations.localeOf(context).toString();
  return [
    for (final group in sidebarDateSections(recent, now: now)) ...[
      SliverToBoxAdapter(
        child: SidebarSectionHeader(
          key: ValueKey<String>('chats-section-${_sectionKey(group.section)}'),
          title: recencySectionLabel(
            group.section,
            l10n,
            locale: locale,
            now: now,
          ),
          isFirst: nextIsFirst(),
        ),
      ),
      rows(group.items),
    ],
  ];
}

String _sectionKey(RecencySection section) => section.isMonth
    ? '${section.year}-${section.month.toString().padLeft(2, '0')}'
    : section.kind.name;

/// Builds a list dated by calendar day again when the day changes: at
/// midnight, and on coming back to the app on a later day, when a timer may
/// not have fired.
mixin RebuildsOnDayChange<T extends StatefulWidget> on State<T> {
  AppLifecycleListener? _dayLifecycle;
  Timer? _dayTimer;
  DateTime? _dayEnd;

  /// The time a build dates its rows against.
  DateTime dayAwareNow() {
    _dayLifecycle ??= AppLifecycleListener(onResume: _checkDay);
    final now = clock.now();
    final end = nextDayStart(now);
    if (end != _dayEnd) {
      _dayEnd = end;
      _dayTimer?.cancel();
      _dayTimer = Timer(end.difference(now), _dayChanged);
    }
    return now;
  }

  void _checkDay() {
    if (nextDayStart(clock.now()) != _dayEnd) _dayChanged();
  }

  void _dayChanged() {
    if (!mounted) return;
    // Forgotten so the next build arms the timer again, even after one that
    // fired just short of midnight.
    _dayEnd = null;
    setState(() {});
  }

  @override
  void dispose() {
    _dayTimer?.cancel();
    _dayLifecycle?.dispose();
    super.dispose();
  }
}
