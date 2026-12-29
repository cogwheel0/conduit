import 'package:meta/meta.dart';

import '../../utils/undisguised_name.dart';
import '../../utils/utf16_sanitizer.dart';

/// An artifact a model made or changed in an answer with Open WebUI's
/// `manage_artifact` tool (0.14.1): a page its server keeps.
@immutable
final class MadeArtifact {
  const MadeArtifact({required this.id, required this.title});

  /// The server's id: a UUID, so it can stand in an address.
  final String id;

  /// The model's words, on one line: plain text, never markdown. Empty when it
  /// gave none.
  final String title;

  @override
  bool operator ==(Object other) =>
      other is MadeArtifact && other.id == id && other.title == title;

  @override
  int get hashCode => Object.hash(id, title);
}

/// A title of the server's, or of a model's, as the app shows it: on one line.
String artifactTitle(Object? title) {
  if (title is! String) return '';
  final line = undisguisedName(
    sanitizeUtf16(title).replaceAll(RegExp(r'\s+'), ' ').trim(),
  );
  return line.length <= 200
      ? line
      : '${sanitizeUtf16(line.substring(0, 200)).trimRight()}…';
}

/// Whether [id] is one the server gives an artifact.
bool isArtifactId(String id) => _uuid.hasMatch(id);

final _uuid = RegExp(r'^[0-9a-fA-F-]{36}$');

/// Why an artifact could not be opened.
enum ArtifactRefusal {
  /// The server could not be reached.
  offline,

  /// The user has to sign in first.
  signedOut,

  /// The user may not open it, or artifacts are switched off for them, or their
  /// server has none yet.
  notAllowed,

  /// It was deleted, or has no page.
  gone,

  /// Its page is too long to show here.
  tooLarge,

  /// Anything else.
  failed,
}

/// An artifact that could not be opened. It holds the reason alone: a failed
/// request names the page's address, which is good for a session.
final class ArtifactRefusedException implements Exception {
  const ArtifactRefusedException(this.reason);

  final ArtifactRefusal reason;

  @override
  String toString() => 'ArtifactRefusedException(${reason.name})';
}

/// What the server answers when an artifact is opened. [path] is good for a
/// session: it is kept for the page it opens, and goes nowhere else.
@immutable
final class ArtifactView {
  const ArtifactView({
    required this.path,
    required this.closed,
    required this.state,
  });

  final String path;

  /// The page may call tools, so it reaches nothing but its own files.
  final bool closed;

  /// What the page saved, by key.
  final Map<String, dynamic> state;

  @override
  String toString() => 'ArtifactView()';
}
