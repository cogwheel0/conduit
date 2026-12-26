import 'package:meta/meta.dart';

import 'artifact_page.dart' show webClientAddress;

/// What Open WebUI's server keeps a [MadeItem] as.
enum MadeItemKind { note, canvas }

/// A note or a canvas a model made or changed in an answer with Open WebUI's
/// `manage_note` or `manage_canvas` tool (0.14).
@immutable
final class MadeItem {
  const MadeItem({required this.kind, required this.id, required this.title});

  final MadeItemKind kind;

  /// The server's id: a UUID, so it can stand in an address.
  final String id;

  /// The model's words, on one line: plain text, never markdown. Empty when it
  /// gave none.
  final String title;

  @override
  bool operator ==(Object other) =>
      other is MadeItem &&
      other.kind == kind &&
      other.id == id &&
      other.title == title;

  @override
  int get hashCode => Object.hash(kind, id, title);
}

/// What a tap on a [MadeItem] does now. An item that does not open is shown as
/// its title alone.
@immutable
final class MadeItemOpening {
  const MadeItemOpening({required this.notes, required this.webClient});

  /// Whether the account has notes.
  final bool notes;

  /// The account's server, where a browser can reach it.
  final Uri? webClient;

  bool opens(MadeItemKind kind) => switch (kind) {
    MadeItemKind.note => notes,
    MadeItemKind.canvas => webClient != null,
  };

  /// Canvas [id] in the server's web client, which asks for a sign-in: no app
  /// shows a canvas itself.
  Uri? canvasAddress(String id) => switch (webClient) {
    final server? => webClientAddress(server, '/canvases/$id'),
    null => null,
  };

  @override
  bool operator ==(Object other) =>
      other is MadeItemOpening &&
      other.notes == notes &&
      other.webClient == webClient;

  @override
  int get hashCode => Object.hash(notes, webClient);
}
