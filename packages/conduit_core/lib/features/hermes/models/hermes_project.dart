import 'package:meta/meta.dart';

import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';

const int kMaxHermesProjectIdCharacters = 1024;
const int kMaxHermesProjectNameCharacters = 256;

/// A project of a Hermes profile: one somebody made, or a folder that Hermes
/// found by itself, which has the folder's path for its id. Both are private.
@immutable
final class HermesProject {
  const HermesProject({required this.id, required this.name, this.color});

  final String id;
  final String name;

  /// `#rrggbb`, where somebody chose one.
  final String? color;

  static final _rgb = RegExp(r'^#[0-9a-fA-F]{6}$');

  static HermesProject? of(Object? id, Object? name, Object? color) {
    final known = validateHermesBoundedString(
      id,
      maxCharacters: kMaxHermesProjectIdCharacters,
      // A folder's name can end in a space.
      trim: false,
    );
    final named = validateHermesBoundedString(
      name,
      maxCharacters: kMaxHermesProjectNameCharacters,
    );
    if (known == null || named == null) return null;
    return HermesProject(
      id: known,
      name: named,
      color: color is String && _rgb.hasMatch(color) ? color : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HermesProject &&
      other.id == id &&
      other.name == name &&
      other.color == color;

  @override
  int get hashCode => Object.hash(id, name, color);
}

/// Which project each Hermes chat is in, as Hermes last said, by session id. Null
/// for a chat in none; a chat that isn't there has no known place yet.
typedef HermesProjectPlaces = Map<String, HermesProject?>;

/// The places that a gateway's `projects.tree` names, or null where it is one that
/// doesn't name its chats (Hermes 0.21.0). Throws a [FormatException] for an
/// answer that is no tree.
///
/// A project or chat that can't be read is left out. One named twice stays where it
/// was named first, in a project somebody made before one that Hermes found.
HermesProjectPlaces? hermesProjectPlacesFrom(Object? tree) {
  final nodes = tree is Map ? tree['projects'] : null;
  if (nodes is! List) throw const FormatException('Not a tree of projects.');
  final projects = nodes.whereType<Map<Object?, Object?>>().toList();
  if (projects.isNotEmpty &&
      !projects.any((node) => node['sessionIds'] is List)) {
    return null;
  }
  final places = <String, HermesProject?>{};
  final known = <String, HermesProject>{};
  void place(Map<Object?, Object?> node, {required bool inNone}) {
    final chats = node['sessionIds'];
    if (chats is! List || chats.isEmpty) return;
    final HermesProject? project;
    if (inNone) {
      project = null;
    } else {
      final read = HermesProject.of(node['id'], node['label'], node['color']);
      if (read == null) return;
      project = known[read.id] ??= read;
    }
    for (final chat in chats) {
      final id = validateHermesOpaqueIdentifier(chat);
      if (id != null && !places.containsKey(id)) places[id] = project;
    }
  }

  bool isNone(Map<Object?, Object?> node) => node['isNoProject'] == true;
  for (final found in [false, true]) {
    for (final node in projects) {
      if (!isNone(node) && (node['isAuto'] == true) == found) {
        place(node, inNone: false);
      }
    }
  }
  for (final node in projects.where(isNone)) {
    place(node, inNone: true);
  }
  return places;
}
