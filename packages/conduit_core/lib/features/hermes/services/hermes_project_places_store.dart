import 'dart:convert';

import 'package:conduit_core/features/hermes/models/hermes_project.dart';
import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';

/// The places of the chats last listed, on this device alone, one record for each
/// connection (`hermesSetAsideScope`): with them a start shows the groups at once.
abstract final class HermesProjectPlacesStore {
  static const int _maxChats = 400;
  static const int _maxRecordCharacters = 512 * 1024;

  static Future<void>? _writes;

  /// Null where none are kept, or none that can be read.
  static HermesProjectPlaces? of(String scope) {
    for (final record in _records()) {
      if (_scopeOf(record) == scope) return _places(record);
    }
    return null;
  }

  static Future<void> keep(String scope, HermesProjectPlaces places) {
    final kept = places.entries.take(_maxChats).toList();
    final projects = {
      for (final project in kept.map((place) => place.value).nonNulls)
        project.id: project,
    };
    final record = jsonEncode({
      'scope': scope,
      'projects': [
        for (final project in projects.values)
          [project.id, project.name, project.color],
      ],
      'places': {
        for (final MapEntry(key: chat, value: project) in kept)
          chat: project?.id,
      },
    });
    return _change(
      (records) => [
        for (final other in records)
          if (_scopeOf(other) != scope) other,
        if (record.length <= _maxRecordCharacters) record,
      ],
    );
  }

  static Future<void> clearScopes(bool Function(String scope) test) => _change(
    (records) => [
      for (final record in records)
        if (_scopeOf(record) case final scope? when !test(scope)) record,
    ],
  );

  static List<String> _records() => PreferencesStore.isReady
      ? PreferencesStore.getStringList(PreferenceKeys.hermesProjectPlaces) ??
            const []
      : const [];

  static Map<Object?, Object?>? _decoded(String record) {
    if (record.length > _maxRecordCharacters) return null;
    try {
      final value = jsonDecode(record);
      return value is Map ? value : null;
    } on FormatException {
      return null;
    }
  }

  static String? _scopeOf(String record) => switch (_decoded(record)?['scope']) {
    final String scope => scope,
    _ => null,
  };

  static HermesProjectPlaces? _places(String record) {
    final value = _decoded(record);
    final projects = value?['projects'], places = value?['places'];
    if (projects is! List || places is! Map) return null;
    final read = [
      for (final project in projects)
        if (project case [final id, final name, final color])
          ?HermesProject.of(id, name, color),
    ];
    final known = {for (final project in read) project.id: project};
    return {
      for (final MapEntry(key: chat, value: project) in places.entries)
        if (project == null || known.containsKey(project))
          ?validateHermesOpaqueIdentifier(chat): known[project],
    };
  }

  /// One after the other: each writes the records of all connections.
  static Future<void> _change(
    List<String> Function(List<String> records) change,
  ) {
    final result = (_writes ?? Future<void>.value()).then((_) async {
      final before = _records();
      final after = change(before);
      if (before.isEmpty && after.isEmpty) return;
      await PreferencesStore.putChecked(
        PreferenceKeys.hermesProjectPlaces,
        after,
      );
    });
    late final Future<void> tail;
    tail = result.catchError((_) {}).whenComplete(() {
      if (identical(_writes, tail)) _writes = null;
    });
    _writes = tail;
    return result;
  }
}
