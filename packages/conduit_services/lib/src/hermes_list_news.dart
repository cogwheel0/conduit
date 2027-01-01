import 'dart:async';

import 'package:collection/collection.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_session_news.dart';
import 'package:riverpod/riverpod.dart';

import 'settled.dart';

/// Announces the conversations once the gateway's word had them read again and
/// a list would show them otherwise: it tells of every step of an answer, and a
/// window told reads all it has of Hermes again.
final class HermesListNews<Began> {
  HermesListNews(
    this._container,
    this._announce, {
    required this._begins,
    required this._isRunning,
    required this._isArchived,
  }) {
    _news = _container.listen(
      hermesSessionNewsProvider,
      (_, news) => unawaited(_look(news.named)),
    );
  }

  final ProviderContainer _container;
  final void Function() _announce;

  /// Notes what a read that begins now will be weighed against.
  final Began Function() _begins;

  final bool Function(String id) _isRunning;

  /// Whether the windows list session [id] as archived.
  final bool Function(String id) _isArchived;
  late final ProviderSubscription<({int count, Set<String>? named})> _news;

  /// The read that a window was told of, and when, until one has asked for it.
  ({Began began, DateTime toldAt})? _read;

  /// The sessions that the windows were last told run.
  final Set<String> _toldRunning = {};

  void dispose() => _news.close();

  /// Whether session [id] runs, as the windows are told now.
  bool tellsRunning(String id) {
    final runs = _isRunning(id);
    runs ? _toldRunning.add(id) : _toldRunning.remove(id);
    return runs;
  }

  /// Announces that session [id] runs no more, where the windows have it running: a
  /// Stop is told before Hermes has stopped.
  void ranOut(String id) {
    if (_toldRunning.contains(id) && !_isRunning(id)) _announce();
  }

  /// The read made a moment ago for the window that asks now: the list isn't
  /// asked for again. What changed since had it dropped, and it is read anew
  /// all the same.
  Began? takeRead() {
    final read = _read;
    _read = null;
    if (read == null) return null;
    final list = _container.read(hermesSessionsProvider);
    // One that failed since is asked for again.
    if (list.hasError && !list.isLoading) return null;
    final since = hermesSessionsTime().difference(read.toldAt);
    return since < const Duration(seconds: 5) ? read.began : null;
  }

  Future<void> _look(Set<String>? named) async {
    // No window has asked for the list.
    if (!_container.read(hermesSessionsProvider.exists)) return;
    final began = _begins();
    // Those are another list, which is not read to find out: it has many pages.
    // One that is archived or brought back changes this list.
    final inArchive = named?.any(_isArchived) ?? false;
    final before = _container.read(hermesSessionsProvider).value;
    final List<HermesSessionSummary> now;
    try {
      now = await readSettled(_container, hermesSessionsProvider.future);
    } on Object {
      return;
    }
    if (!inArchive && before != null && _sameRows(before, now)) return;
    _read = (began: began, toldAt: hermesSessionsTime());
    _announce();
  }

  static bool _sameRows(
    List<HermesSessionSummary> before,
    List<HermesSessionSummary> now,
  ) => const ListEquality<Object?>().equals(
    [for (final session in before) _row(session)],
    [for (final session in now) _row(session)],
  );

  static Object _row(HermesSessionSummary session) {
    // The day, by which a list has its sections: the time moves with each step.
    final active = session.updatedAt?.toLocal();
    return (
      session.id,
      session.title,
      session.preview,
      session.pinned,
      session.unread,
      (active?.year, active?.month, active?.day),
    );
  }
}
