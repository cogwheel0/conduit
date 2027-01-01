part of 'hermes_providers.dart';

/// What a change to a session is of. One waits for those asked for before of the
/// same.
enum _Of { title, flags, session, unread }

/// A change to session [id] that the gateway was asked for and has not answered.
final class _AskedChange {
  _AskedChange(this.id, this.of, this.change, {this.session, this.chatTitle});

  final String id;
  final _Of of;

  /// The session with it; null for a deleted one.
  final HermesSessionSummary? Function(HermesSessionSummary row) change;

  /// Its row as it was asked for: the list it moves to has none.
  final HermesSessionSummary? session;

  /// What the open chat was called before the first of the renames still out.
  final String? chatTitle;

  final answered = Completer<void>();

  /// The session was deleted since: whatever the answer, it brings nothing back.
  bool gone = false;
}

/// By the gateway's client, in the order asked. A list shows them over whatever
/// was read, before or since: refused, one is simply gone from here, and what the
/// gateway has shows again, also what another device changed meanwhile.
final Expando<List<_AskedChange>> _hermesAskedChanges = Expando(
  'hermes-asked-session-changes',
);

/// Counts each change asked for, and each refused: a host that sends its windows
/// the lists does so then.
final hermesSessionsShownOtherwiseProvider =
    NotifierProvider<HermesSessionsShownOtherwise, int>(
      HermesSessionsShownOtherwise.new,
    );

class HermesSessionsShownOtherwise extends Notifier<int> {
  @override
  int build() => 0;

  void _count() => state++;
}

/// Whether [service] was asked for a change to a session and has not answered.
bool hermesIsChangingSessions(HermesBackendService? service) =>
    service != null && (_hermesAskedChanges[service]?.isNotEmpty ?? false);

/// [rows], one of [service]'s two lists, with the changes it was asked for and has
/// not answered. [archived] says which list.
List<HermesSessionSummary> hermesRowsAsAsked(
  HermesBackendService? service,
  List<HermesSessionSummary> rows, {
  required bool archived,
}) {
  final asked = service == null ? null : _hermesAskedChanges[service];
  if (asked == null || asked.isEmpty) return rows;
  bool isHere(HermesSessionSummary row) =>
      !row.hidden && row.archived == archived;
  final shown = [
    for (final row in rows)
      if (_rowAsAsked(service, row) case final now? when isHere(now)) now,
  ];
  final listed = {for (final row in rows) row.id};
  for (final HermesSessionSummary row in asked.map((c) => c.session).nonNulls) {
    // Only one that comes here by a change: any other may be gone from the gateway.
    if (isHere(row) || !listed.add(row.id)) continue;
    final now = _rowAsAsked(service, row);
    if (now == null || !isHere(now)) continue;
    final at = now.updatedAt;
    final older = shown.indexWhere(
      (other) =>
          at != null &&
          (other.updatedAt == null || other.updatedAt!.isBefore(at)),
    );
    shown.insert(older < 0 ? shown.length : older, now);
  }
  return shown;
}

/// Counts the answers of gateways that hid a session or showed one again.
int _hidingsConfirmed = 0;

/// By the gateway's client, whether it has a session hidden since the change it
/// confirmed last, and which of [_hidingsConfirmed] that was.
final Expando<Map<String, ({bool hidden, int at})>> _hermesHidings = Expando(
  'hermes-confirmed-hidings',
);

/// [_hidingsConfirmed] as the read of a list of hidden sessions began.
final Expando<int> _hiddenReadAt = Expando('hermes-hidden-sessions-read-at');

/// [rows], read from [hermesHiddenSessionsProvider] for [service], that are still
/// hidden: by what was asked for them, and what the gateway confirmed since the
/// read. One whose showing was refused is back in its place.
List<HermesSessionSummary> hermesHiddenRowsAsAsked(
  HermesBackendService service,
  List<HermesSessionSummary> rows,
) {
  final confirmed = _hermesHidings[service] ?? const {};
  final readAt = _hiddenReadAt[rows] ?? 0;
  bool isHidden(String id) => switch (confirmed[id]) {
    (:final hidden, :final at) when at > readAt => hidden,
    _ => true,
  };
  return [
    for (final row in rows)
      if (_rowAsAsked(service, row.copyWith(hidden: isHidden(row.id)))
          case final now? when now.hidden)
        now,
  ];
}

/// [row] with what was asked for it; null once that is to delete it.
HermesSessionSummary? _rowAsAsked(
  HermesBackendService? service,
  HermesSessionSummary row,
) {
  HermesSessionSummary? now = row;
  for (final change
      in (service == null ? null : _hermesAskedChanges[service]) ??
          const <_AskedChange>[]) {
    if (change.id == row.id && now != null) now = change.change(now);
  }
  return now;
}

/// [title] of session [id], or the one [service] was asked to give it.
String hermesTitleAsAsked(
  HermesBackendService? service,
  String id,
  String title,
) =>
    _rowAsAsked(service, HermesSessionSummary(id: id, title: title))?.title ??
    title;

/// The open chat where it is session [sessionId]'s and named after it.
Conversation? _openHermesChatOf(
  T Function<T>(ProviderListenable<T> provider) read,
  String sessionId,
) {
  final active = read(activeConversationProvider);
  return active != null &&
          isNativeHermesConversation(active) &&
          active.metadata['hermesSessionId'] == sessionId &&
          chatHermesBotPresentation(active) == null
      ? active
      : null;
}

void _showHermesSessionTitle(
  T Function<T>(ProviderListenable<T> provider) read,
  String sessionId,
  String title,
) {
  final active = _openHermesChatOf(read, sessionId);
  if (active == null || active.title == title) return;
  // The shown messages, not the chat's last snapshot of them: a same-chat
  // update takes its messages as the transcript, and a reply may be
  // streaming.
  final shown = read(chatMessagesProvider);
  read(activeConversationProvider.notifier).set(
    inheritNativeHermesConversationProvenance(
      active,
      active.copyWith(
        title: title,
        messages: shown.isEmpty ? active.messages : shown,
      ),
    ),
  );
}

/// Changes to the sessions shown before the gateway has answered.
mixin _HermesSessionChanges on AsyncNotifier<List<HermesSessionSummary>> {
  HermesBackendService? get _service => ref.read(hermesApiServiceProvider);

  /// Shows [change] to session [id] in the lists at once, and [title] in its open
  /// chat, and makes it with [ask], in its turn ([_Of]). Refused, or without an
  /// answer, it shows no longer. Without [inTurn], [ask] keeps the order itself.
  Future<T> _atOnce<T>(
    String id,
    _Of of,
    HermesSessionSummary? Function(HermesSessionSummary row) change,
    Future<T> Function(_AskedChange mine) ask, {
    HermesSessionSummary? session,
    String? title,
    bool inTurn = true,
  }) async {
    final service = _service;
    if (service == null) {
      return ask(_AskedChange(id, of, change));
    }
    final asked = _hermesAskedChanges[service] ??= [];
    final before = [
      for (final other in asked)
        if (other.id == id && other.of == of) other,
    ];
    final mine = _AskedChange(
      id,
      of,
      change,
      session: session,
      chatTitle:
          before.firstOrNull?.chatTitle ??
          _openHermesChatOf(ref.read, id)?.title,
    );
    asked.add(mine);
    _showAsked(title: title, id: id);
    ref.read(hermesSessionsShownOtherwiseProvider.notifier)._count();
    bool inUse() => ref.mounted && identical(_service, service);
    void over() {
      asked.remove(mine);
      if (inUse()) ref.notifyListeners();
    }

    try {
      if (inTurn && before.isNotEmpty) {
        await Future.wait([for (final other in before) other.answered.future]);
        if (!inUse()) {
          throw StateError('Another Hermes connection came into use.');
        }
      }
      final result = await ask(mine);
      final now = session == null ? null : change(session);
      if (now != null) {
        (_hermesHidings[service] ??= {})[id] = (
          hidden: now.hidden,
          at: ++_hidingsConfirmed,
        );
      }
      over();
      return result;
    } on Object {
      over();
      if (inUse()) {
        if (title != null) _takeTitleBack(service, mine, title);
        ref.read(hermesSessionsShownOtherwiseProvider.notifier)._count();
      }
      rethrow;
    } finally {
      mine.answered.complete();
    }
  }

  /// Marks [session] read or [unread] on the gateway, which keeps read
  /// state for every app that shows the session, in its turn
  /// ([HermesReadMarks.write]). Refused for a session whose server keeps none
  /// ([HermesSessionSummary.unread] is null). Marked read, it loses the
  /// notifications it had when this began, or of [shown] when it is one of
  /// several marked together ([asOf]). Answers whether it was marked.
  ///
  /// What the person says of one session shows at once.
  Future<bool> setUnread(
    HermesSessionSummary session,
    bool unread, {
    Future<List<DeliveredNotification>>? shown,
    int? asOf,
    bool automatic = false,
  }) {
    // Asked for before it shows: a session on screen that only showed as unread
    // would be read again.
    final writing = ref
        .read(hermesReadMarksProvider)
        .write(
          session,
          unread,
          shown: shown,
          asOf: asOf,
          automatic: automatic,
        );
    Future<bool> mark() async {
      final (:written, listing: service) = await writing;
      // Another connection since: its list is not this one's.
      if (service != null) _marked(service, session.id, unread, asOf: asOf);
      return written;
    }

    if (session.unread == null || asOf != null || automatic) return mark();
    return _atOnce(
      session.id,
      _Of.unread,
      (row) => row.copyWith(unread: unread),
      (_) => mark(),
      inTurn: false,
    );
  }

  /// The gateway marked session [id] read or [unread].
  void _marked(
    HermesBackendService service,
    String id,
    bool unread, {
    required int? asOf,
  }) {
    // An archived or hidden session is in another list: read it again, once
    // for several.
    if (asOf == null) {
      ref.invalidate(hermesArchivedSessionsProvider);
      ref.invalidate(hermesHiddenSessionsProvider);
    }
    _confirm(service, id, (row) => row.copyWith(unread: unread));
    // A list that failed is still to be read.
    if (state.hasError && asOf == null) ref.invalidateSelf();
    final current = state.asData?.value;
    if (current == null) return;
    _showInstead(current, service, [
      for (final candidate in current)
        candidate.id == id ? candidate.copyWith(unread: unread) : candidate,
    ]);
  }

  /// Has the gateway make [change] to a session whose record was [previous] and is
  /// [record] now.
  ///
  /// A failed change keeps the record: Hermes may have applied it before its
  /// answer was lost. Its lookup reads the chat's flags and keeps, moves or drops
  /// the record to match, once no change is under way. Only a hidden chat that
  /// would have become an archived one gets its old record back: the hidden ones
  /// are looked up by it, and the lookup moves it if Hermes did.
  Future<void> _changeSetAside({
    required HermesSetAsideSession? previous,
    required HermesSetAsideSession? record,
    required String scope,
    required String sessionId,
    required Future<void> Function() change,
  }) async {
    try {
      await HermesSetAsideSessionStore.whileChanging(
        scope: scope,
        sessionId: sessionId,
        change: change,
      );
    } catch (_) {
      if (previous?.kind == HermesSetAsideKind.hidden &&
          record?.kind == HermesSetAsideKind.archived) {
        try {
          await HermesSetAsideSessionStore.replaceRecord(record!, previous!);
        } catch (error) {
          DebugLogger.warning(
            'set-aside-record-failed',
            scope: 'hermes/sessions',
            data: {'errorType': error.runtimeType.toString()},
          );
        }
      }
      rethrow;
    }
  }

  /// The gateway deleted session [id]: what else it was asked for counts no more.
  void _forgetAsked(HermesBackendService service, String id) {
    _hermesAskedChanges[service]?.removeWhere(
      (other) =>
          other.id == id && other.of != _Of.session && (other.gone = true),
    );
  }

  void _showAsked({required String id, String? title}) {
    if (title != null) _adoptHermesSessionTitle(ref.read, id, title);
    ref.notifyListeners();
  }

  /// The open chat is called [refused] no longer, unless it is called something
  /// else by now.
  void _takeTitleBack(
    HermesBackendService service,
    _AskedChange change,
    String refused,
  ) {
    if (_openHermesChatOf(ref.read, change.id)?.title != refused.trim()) return;
    final title =
        hermesKnownSessionTitles(service)[change.id] ?? change.chatTitle;
    if (title == null) return;
    _showHermesSessionTitle(
      ref.read,
      change.id,
      hermesTitleAsAsked(service, change.id, title),
    );
  }

  /// Notes what the gateway confirmed of session [id] on both lists held
  /// ([_noteConfirmedChange]). [session] is the row to list where it moves.
  void _confirm(
    HermesBackendService service,
    String id,
    HermesSessionSummary? Function(HermesSessionSummary row) change, {
    HermesSessionSummary? session,
  }) => _noteConfirmedChange(
    service,
    id,
    change,
    session: session,
    sessions: state,
    // Without starting its first read.
    archived: ref.read(hermesArchivedSessionsProvider.exists)
        ? ref.read(hermesArchivedSessionsProvider)
        : const AsyncLoading(),
  );

  /// Shows [rows] in the place of [current], with what was confirmed since
  /// that was read.
  void _showInstead(
    List<HermesSessionSummary> current,
    HermesBackendService service,
    List<HermesSessionSummary> rows,
  ) {
    _hermesConfirmedChanges[rows] = _hermesConfirmedChanges[current];
    state = AsyncData(hermesReadFrom(service, rows));
  }
}
