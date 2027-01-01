part of 'hermes_service.dart';

/// The lists as the windows get them.
extension _HermesListView on HermesService {
  /// The windows' lists of [sessions] and [archived], with the sessions
  /// opened past the page ([_opened]) as [_known] has them now.
  HermesSessions _view(
    List<HermesSessionSummary> sessions,
    List<HermesSessionSummary> archived, {
    required bool archivedFailed,
  }) {
    final opened = [
      for (final id in _opened)
        if (_known[id] case final session? when !session.hidden) session,
    ];
    final service = _container.read(hermesApiServiceProvider);
    final active = hermesRowsAsAsked(service, archived: false, [
      ...sessions,
      for (final session in opened)
        if (!session.archived) session,
    ]);
    final archivedRows = hermesRowsAsAsked(service, archived: true, [
      ...archived,
      for (final session in opened)
        if (session.archived) session,
    ]);
    // Scheduled agents' runs are left out here, as the phone's list leaves
    // them out, when a server could not leave them out itself; how many
    // is said, so a list of only runs does not read as empty.
    final showScheduled = _container
        .read(appSettingsProvider)
        .hermesShowScheduledSessions;
    final listed = hermesListedSessions(active, showScheduled: showScheduled);
    final archivedListed = hermesListedSessions(
      archivedRows,
      showScheduled: showScheduled,
    );
    // Read one after the other, a session archived in between is in both:
    // the later read, the archive, has it.
    final archivedIds = <String>{
      for (final session in archivedRows) session.id,
    };
    final shown = listed.where((s) => !archivedIds.contains(s.id));
    final rows = <HermesSessionDto>[
      for (final session in shown)
        if (!session.pinned) _sessionDto(session),
    ];
    return HermesSessions(
      sessions: <HermesSessionDto>[
        // Pinned first, as the phone's list sections them.
        for (final session in shown)
          if (session.pinned) _sessionDto(session),
        ...rows,
      ],
      archived: <HermesSessionDto>[
        for (final session in archivedListed) _sessionDto(session),
      ],
      archivedFailed: archivedFailed,
      hiddenScheduledRuns:
          active.length -
          listed.length +
          archivedRows.length -
          archivedListed.length,
      projects: _groups(shown, {
        for (final row in rows)
          if (row.unread ?? false) row.id,
      }),
      canGroupByProject: service is HermesDesktopApiService,
      projectsTooOld: _container.read(hermesProjectsProvider).tooOld,
    );
  }

  /// [listed], the conversations, by project; null where they are not grouped.
  List<HermesProjectGroupDto>? _groups(
    Iterable<HermesSessionSummary> listed,
    Set<String> unread,
  ) => _container
      .read(hermesProjectsProvider.notifier)
      .arrange([
        for (final session in listed)
          if (!session.pinned) session,
      ])
      ?.groups
      .map(
        (group) => HermesProjectGroupDto(
          id: group.project?.id,
          name: group.project?.name ?? '',
          color: group.project?.color,
          unread: group.sessions.any((session) => unread.contains(session.id)),
          sessionIds: [for (final session in group.sessions) session.id],
        ),
      )
      .toList();
}
