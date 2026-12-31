import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesSetAsideScope;
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_set_aside_session_store.dart';

/// A Hermes gateway without a network, for hiding chats and showing them again.
final class HidingHermesGateway extends HermesApiService {
  HidingHermesGateway(String connectionId)
    : super(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://$connectionId.example',
          apiKey: 'synthetic-key',
          connectionId: connectionId,
        ),
      );

  /// The changes it took, in order.
  final List<({String id, bool? hidden})> changes = [];

  /// Whether it takes a change to `id`; at once and always until set.
  Future<bool> Function(String id)? takes;

  /// Has [session] as one that this device hid.
  Future<void> hides(HermesSessionSummary session) {
    _sessions[session.id] = {
      'id': session.id,
      'title': session.title,
      'hidden': true,
      'archived': session.archived,
    };
    return HermesSetAsideSessionStore.remember(
      HermesSetAsideSession(
        scope: hermesSetAsideScope(config),
        sessionId: session.id,
        title: session.title,
        kind: HermesSetAsideKind.hidden,
        archived: session.archived,
      ),
    );
  }

  /// The sessions it was given, as it has them.
  final Map<String, Map<String, dynamic>> _sessions = {};

  @override
  Future<Map<String, dynamic>?> getSession(String id) async => _sessions[id];

  /// Holds the answer to a rename until completed, when set.
  Completer<void>? renaming;

  @override
  Future<void> renameSession(String id, String title) async => renaming?.future;

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => const [];

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    if (!(await takes?.call(id) ?? true)) throw StateError('refused');
    changes.add((id: id, hidden: hidden));
    _sessions[id]?.addAll({'hidden': ?hidden, 'archived': ?archived});
  }
}
