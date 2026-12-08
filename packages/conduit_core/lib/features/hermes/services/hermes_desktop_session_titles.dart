part of 'hermes_desktop_api_service.dart';

/// The most sessions whose title is kept in memory to tell a change from a
/// repeat: `session.info` carries the title with every other change too.
const int _kMaxHermesSessionTitles = 256;

extension _HermesDesktopSessionTitles on HermesDesktopApiService {
  /// Adopts the title Hermes gives session [sessionId] (a runtime or stored
  /// id): a `session.title` event's, or the `title` of a session's info (a
  /// resume's, a create's, or a `session.info` event's). An info without
  /// one, or with an empty one (a session not titled yet), changes nothing.
  void _adoptSessionTitle(String? sessionId, Object? title) {
    if (sessionId == null || sessionId.isEmpty) return;
    final adopted = validateHermesBoundedString(
      title,
      maxCharacters: kMaxHermesSessionTitleCharacters,
    );
    if (adopted == null) return;
    final key = _storedIdForRuntime(sessionId) ?? sessionId;
    final previous = _sessionTitles.remove(key);
    if (previous == null && _sessionTitles.length >= _kMaxHermesSessionTitles) {
      _sessionTitles.remove(_sessionTitles.keys.first);
    }
    _sessionTitles[key] = adopted;
    if (previous != adopted && !_closed) {
      _sessionTitleChanges.add((sessionId: key, title: adopted));
    }
  }
}
