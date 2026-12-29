import 'package:meta/meta.dart';

import 'made_artifact.dart';

/// An artifact as Open WebUI's list names it (0.14.1): a page its server
/// keeps for the account, or one somebody shares with it.
@immutable
final class SavedArtifact {
  const SavedArtifact({
    required this.id,
    required this.title,
    required this.ownerId,
    this.ownerName = '',
    this.updatedAt,
  });

  /// The server's id: a UUID, so it can stand in an address.
  final String id;

  /// Somebody's words, on one line and not too long: plain text, never
  /// markdown. Can be empty.
  final String title;

  final String ownerId;

  /// As [title]. Empty when the server names nobody.
  final String ownerName;

  final DateTime? updatedAt;

  /// Whether it is [user]'s own, which `SavedArtifacts.delete` takes.
  bool ownedBy(String? user) => ownerId == user;

  /// A row of the server's list, or null for one that can't be opened. The
  /// row's `write_access` is always false, whoever asks: it is not read.
  static SavedArtifact? tryParse(Object? row) {
    if (row is! Map) return null;
    final id = row['id'];
    final owner = row['user_id'];
    if (id is! String || !isArtifactId(id) || owner is! String) return null;
    final updated = row['updated_at'];
    final user = row['user'];
    return SavedArtifact(
      id: id,
      title: artifactTitle(row['title']),
      ownerId: owner,
      ownerName: user is Map ? artifactTitle(user['name']) : '',
      updatedAt: updated is int && updated > 0
          ? DateTime.fromMicrosecondsSinceEpoch(updated ~/ 1000, isUtc: true)
          : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SavedArtifact &&
      other.id == id &&
      other.title == title &&
      other.ownerId == ownerId &&
      other.ownerName == ownerName &&
      other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hash(id, title, ownerId, ownerName, updatedAt);
}

/// Whose artifacts the list shows.
enum SavedArtifactsShown {
  all(null),
  mine('created'),
  shared('shared');

  const SavedArtifactsShown(this.viewOption);

  /// The server's `view_option`, or null for both.
  final String? viewOption;
}

/// The pages of the list read so far, last changed first.
@immutable
final class SavedArtifactsData {
  const SavedArtifactsData({
    this.items = const [],
    this.total = 0,
    this.query = '',
    this.shown = SavedArtifactsShown.all,
    this.page = 1,
    this.exhausted = false,
    this.refusal,
  });

  final List<SavedArtifact> items;

  /// How many there are on the server for [query] and [shown].
  final int total;
  final String query;
  final SavedArtifactsShown shown;

  /// The last page read; those before it are in [items] too.
  final int page;

  /// The last page brought nothing: another would not either.
  final bool exhausted;

  /// Why the list could not be read again, or its next page not at all, while
  /// [items] still stand.
  final ArtifactRefusal? refusal;

  bool get hasMore => !exhausted && items.length < total;

  SavedArtifactsData refused(ArtifactRefusal refusal) => SavedArtifactsData(
    items: items,
    total: total,
    query: query,
    shown: shown,
    page: page,
    exhausted: exhausted,
    refusal: refusal,
  );

  SavedArtifactsData without(String id) {
    final kept = [
      for (final item in items)
        if (item.id != id) item,
    ];
    final gone = items.length - kept.length;
    return SavedArtifactsData(
      items: List.unmodifiable(kept),
      total: total - gone,
      query: query,
      shown: shown,
      page: page,
      exhausted: exhausted,
      refusal: refusal,
    );
  }
}

/// Only an artifact's owner deletes it here, though the server lets an admin
/// delete anybody's. Nothing was deleted.
final class ArtifactNotOwnedException implements Exception {
  const ArtifactNotOwnedException();

  @override
  String toString() => 'ArtifactNotOwnedException()';
}
