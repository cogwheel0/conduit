part of 'hermes_providers.dart';

/// The tree is asked for no more often than the list is for what the gateway tells.
const Duration _projectsGap = Duration(seconds: 10);

/// How long after a tree that could not be read.
const Duration _projectsGapAfterFailure = Duration(minutes: 1);

/// The projects change places no more often than this.
const Duration _orderLasts = Duration(minutes: 1);

/// The names of a connection's projects go with it, and with its sign-in.
Future<void> _forgetProjectsOf(String connectionId) => _kept(
  () => HermesProjectPlacesStore.clearScopes(
    (scope) => hermesSetAsideScopeOfConnection(scope, connectionId),
  ),
);

Future<void> _kept(Future<void> Function() change) async {
  try {
    await change();
  } on Object catch (error) {
    DebugLogger.warning(
      'places-not-kept',
      scope: 'hermes/projects',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// Whether and how the Hermes list is grouped by project.
@immutable
final class HermesProjectsState {
  const HermesProjectsState({this.places, this.tooOld = false});

  /// Null where the list stays as it is: it is not grouped, or Hermes has not said
  /// yet where the chats belong.
  final HermesProjectPlaces? places;

  /// The gateway doesn't say which chats a project has.
  final bool tooOld;
}

/// One project's chats, in the order of the list; [project] is null for those in
/// none.
typedef HermesProjectGroup = ({
  HermesProject? project,
  List<HermesSessionSummary> sessions,
});

final hermesProjectsProvider =
    NotifierProvider<HermesProjects, HermesProjectsState>(HermesProjects.new);

/// Keeps the places of the chats listed, while the list is grouped by project.
///
/// The list waits for none of this: it says what it read ([_listed]), and a tree is
/// asked for only then or later, and only where something may have moved.
class HermesProjects extends Notifier<HermesProjectsState> {
  HermesDesktopApiService? _service;
  var _wasOn = false;

  /// This time that the list is grouped: a tree asked for in another says nothing.
  var _time = Object();

  /// The chats last listed; null before the list was read.
  Set<String>? _chats;
  var _due = true;
  var _reading = false;
  var _failed = false;
  DateTime? _askedAt;
  Timer? _next;

  /// The projects as they were last shown, one below the other.
  var _order = <String>[];
  DateTime? _orderedAt;
  Timer? _reorder;

  @override
  HermesProjectsState build() {
    final service = ref.watch(hermesApiServiceProvider);
    final on = ref.watch(
      appSettingsProvider.select((s) => s.hermesGroupByProject),
    );
    _service = null;
    _time = Object();
    _chats = null;
    _due = true;
    _reading = _failed = false;
    _askedAt = null;
    _order = [];
    _orderedAt = null;
    ref.onDispose(() {
      _next?.cancel();
      _next = null;
      _reorder?.cancel();
      _reorder = null;
      _service = null;
    });
    if (_wasOn && !on) {
      unawaited(_kept(() => HermesProjectPlacesStore.clearScopes((_) => true)));
    }
    _wasOn = on;
    if (!on || service is! HermesDesktopApiService) {
      return const HermesProjectsState();
    }
    _service = service;
    final events = service.rpc.events.listen(_hear);
    ref.onDispose(events.cancel);
    final phases = ref.read(appLifecycleProvider).changes.listen((phase) {
      if (phase.isForeground && _due) _askUnlessListing();
    });
    ref.onDispose(phases.cancel);
    // A list that was read before.
    scheduleMicrotask(() {
      if (!identical(_service, service) ||
          !ref.read(hermesSessionsProvider.exists)) {
        return;
      }
      final rows = hermesStillRead(service, ref.read(hermesSessionsProvider));
      if (rows != null) _listed(service, rows);
    });
    return HermesProjectsState(
      places: HermesProjectPlacesStore.of(hermesSetAsideScope(service.config)),
    );
  }

  /// [service] listed [rows].
  void _listed(HermesBackendService service, List<HermesSessionSummary> rows) {
    if (service is! HermesDesktopApiService || !identical(service, _service)) {
      return;
    }
    _chats = {for (final row in rows) row.id};
    final places = state.places;
    // With no socket open, what the gateway told went unheard.
    if (_due ||
        places == null ||
        !service.rpc.isReady ||
        !_chats!.every(places.containsKey)) {
      _ask();
    }
  }

  void _hear(HermesDesktopEvent event) {
    switch (event.type) {
      // A gateway that was too old may be another now.
      case 'gateway.ready':
        if (_reading) return;
        _due = true;
        _askUnlessListing();
      case 'sessions.changed':
        final changes = event.payload['changes'];
        if (changes is! List ||
            !changes.any((c) => c is Map && c['tree_changed'] == true)) {
          return;
        }
        _due = true;
        // The list is read again for it, and asks; but not while a chat in it
        // is answered. One that is not in it yet comes with the list.
        final running = hermesChangedOnlyRunning(_service!, event.payload);
        if (running != null && (_chats?.containsAll(running) ?? false)) {
          _ask();
        }
      case 'projects.changed':
        _due = true;
        if (_chats != null) _ask();
    }
  }

  /// A list that is read again for the same news asks itself, for the chats it has
  /// then.
  void _askUnlessListing() => scheduleMicrotask(() {
    if (_service == null ||
        _chats == null ||
        ref.read(hermesSessionsProvider).isLoading) {
      return;
    }
    _ask();
  });

  void _ask() {
    final service = _service;
    if (service == null || _next != null || state.tooOld && !_due) return;
    // Nobody looks: it is asked as somebody comes back.
    if (ref.read(appLifecycleProvider).current?.isBackground ?? false) {
      _due = true;
      return;
    }
    if (_reading) {
      _due = true;
      return;
    }
    if (_askedAt case final asked?) {
      final wait =
          (_failed ? _projectsGapAfterFailure : _projectsGap) -
          clock.now().difference(asked);
      if (wait > Duration.zero) {
        _next = Timer(wait, () {
          _next = null;
          _ask();
        });
        return;
      }
    }
    unawaited(_read(service));
  }

  Future<void> _read(HermesDesktopApiService service) async {
    _reading = true;
    _due = false;
    _askedAt = clock.now();
    final chats = _chats ?? const <String>{};
    final time = _time;
    try {
      final tree = await service.readProjectPlaces();
      // Nothing of a connection that is not in use any more is kept.
      if (!ref.mounted ||
          !identical(service, ref.read(hermesApiServiceProvider)) ||
          !identical(time, _time)) {
        return;
      }
      _failed = false;
      if (tree == null) {
        state = const HermesProjectsState(tooOld: true);
        return;
      }
      // One that the tree leaves out, as a messenger's, is in no project.
      final places = {for (final chat in chats) chat: tree[chat]};
      if (const MapEquality<String, HermesProject?>().equals(
        places,
        state.places,
      )) {
        return;
      }
      state = HermesProjectsState(places: places);
      unawaited(
        _kept(
          () => HermesProjectPlacesStore.keep(
            hermesSetAsideScope(service.config),
            places,
          ),
        ),
      );
    } on Object catch (error) {
      if (!identical(time, _time)) return;
      _failed = _due = true;
      // No word of the answer: it has the names of projects.
      DebugLogger.warning(
        'projects-unread',
        scope: 'hermes/projects',
        data: {'errorType': error.runtimeType.toString()},
      );
    } finally {
      if (identical(time, _time)) {
        _reading = false;
        if (_due && !_failed) _ask();
      }
    }
  }

  /// [rows], the listed chats that are not pinned, newest first, by project: the
  /// project of the newest chat on top, those in none last. Null where the list is
  /// not grouped. Chats with no known place yet are [unplaced], for above them.
  ///
  /// The projects stay in that order for [_orderLasts], and a new one comes in where
  /// its newest chat puts it. Then whoever shows them is told, if they belong in
  /// another.
  ({List<HermesSessionSummary> unplaced, List<HermesProjectGroup> groups})?
  arrange(List<HermesSessionSummary> rows) {
    final places = state.places;
    if (places == null) return null;
    final now = clock.now();
    final ordered = _orderedAt;
    if (ordered == null || now.difference(ordered) >= _orderLasts) {
      _order = [];
      _orderedAt = now;
    }
    final unplaced = <HermesSessionSummary>[];
    final inNone = <HermesSessionSummary>[];
    final byProject = <String, HermesProjectGroup>{};
    for (final row in rows) {
      if (!places.containsKey(row.id)) {
        unplaced.add(row);
      } else if (places[row.id] case final project?) {
        (byProject[project.id] ??= (project: project, sessions: [])).sessions
            .add(row);
      } else {
        inNone.add(row);
      }
    }
    final order = [
      for (final id in _order)
        if (byProject.containsKey(id)) id,
    ];
    final had = order.toSet();
    var at = 0;
    for (final id in byProject.keys) {
      if (had.contains(id)) {
        at = order.indexOf(id) + 1;
      } else {
        order.insert(at++, id);
      }
    }
    _order = order;
    _reorder?.cancel();
    _reorder = const ListEquality<String>().equals(order, [...byProject.keys])
        ? null
        : Timer(
            _orderLasts - now.difference(_orderedAt!),
            ref.notifyListeners,
          );
    return (
      unplaced: unplaced,
      groups: [
        for (final id in order) byProject[id]!,
        if (inNone.isNotEmpty) (project: null, sessions: inNone),
      ],
    );
  }
}

/// The chat on screen, as opened this time, and the project that the list has it in, by
/// id; null while it has none there.
typedef _OpenChatPlace = ({int visit, String chat, String project});

final _openChatPlaceProvider = Provider<_OpenChatPlace?>((ref) {
  final places = ref.watch(hermesProjectsProvider).places;
  final open = ref.watch(activeConversationProvider.select((chat) => chat?.id));
  if (places == null ||
      open == null ||
      !open.startsWith(kHermesSessionConversationIdPrefix)) {
    return null;
  }
  final chat = open.substring(kHermesSessionConversationIdPrefix.length);
  final listed = ref.watch(
    hermesSessionsProvider.select(
      (rows) => rows.value?.any((row) => row.id == chat && !row.pinned),
    ),
  );
  return listed != true || !places.containsKey(chat)
      ? null
      : (
          visit: ref.watch(openChatVisitProvider),
          chat: chat,
          project: places[chat]?.id ?? '',
        );
});

/// The projects closed in the list of the connection in use, by id; '' for the chats
/// in none.
final hermesClosedProjectsProvider =
    NotifierProvider<HermesClosedProjects, Set<String>>(
      HermesClosedProjects.new,
    );

/// The one that the chat on screen is in opens as that is known: once each time that the
/// chat is opened, so that it can be closed over it.
class HermesClosedProjects extends Notifier<Set<String>> {
  _OpenChatPlace? _openedFor;

  @override
  Set<String> build() {
    final service = ref.watch(hermesApiServiceProvider);
    final on = ref.watch(
      appSettingsProvider.select((s) => s.hermesGroupByProject),
    );
    final place = ref.watch(_openChatPlaceProvider);
    if (service == null || !on) return const {};
    final closed = HermesProjectPlacesStore.closed(
      hermesSetAsideScope(service.config),
    );
    if (place == null || place == _openedFor) return closed;
    _openedFor = place;
    if (!closed.contains(place.project)) return closed;
    final others = {...closed}..remove(place.project);
    _keep(service, others);
    return others;
  }

  void toggle(HermesProject? project) {
    final service = ref.read(hermesApiServiceProvider);
    if (service == null) return;
    final id = project?.id ?? '';
    state = state.contains(id) ? ({...state}..remove(id)) : {...state, id};
    _keep(service, state);
  }

  void _keep(HermesBackendService service, Set<String> closed) => unawaited(
    _kept(
      () => HermesProjectPlacesStore.keepClosed(
        hermesSetAsideScope(service.config),
        closed,
      ),
    ),
  );
}
