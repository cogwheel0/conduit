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
  HermesListNews(this._container, this._announce, {required this._begins}) {
    _news = _container.listen(
      hermesSessionNewsProvider,
      (_, _) => unawaited(_look()),
    );
  }

  final ProviderContainer _container;
  final void Function() _announce;

  /// Notes what a read that begins now will be weighed against.
  final Began Function() _begins;
  late final ProviderSubscription<int> _news;

  /// The read that a window was told of, until one has asked for it.
  Began? _read;

  void dispose() => _news.close();

  /// The read made a moment ago for the window that asks now: the list isn't
  /// asked for again. What changed since had it dropped, and it is read anew
  /// all the same.
  Began? takeRead() {
    final read = _read;
    _read = null;
    final age = hermesSessionsAge(_container.read(hermesApiServiceProvider));
    return age != null && age < const Duration(seconds: 5) ? read : null;
  }

  Future<void> _look() async {
    // No window has asked for the list.
    if (!_container.read(hermesSessionsProvider.exists)) return;
    final began = _begins();
    final before = _container.read(hermesSessionsProvider).value;
    final List<HermesSessionSummary> now;
    try {
      now = await readSettled(_container, hermesSessionsProvider.future);
    } on Object {
      return;
    }
    if (before != null && _sameRows(before, now)) return;
    _read = began;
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
