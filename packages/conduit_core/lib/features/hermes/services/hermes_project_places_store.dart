import 'dart:convert';
import 'dart:math' show max;

import 'package:conduit_core/features/hermes/models/hermes_project.dart';
import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';

typedef _Change = List<String> Function(List<String> records);

/// The places of the chats last listed, on this device alone, one record for each
/// connection (`hermesSetAsideScope`): with them a start shows the groups at once.
abstract final class HermesProjectPlacesStore {
  static const int _maxChats = 400;
  static const int _maxClosed = 200;
  static const int _maxRecordCharacters = 512 * 1024;

  static Future<void>? _writes;

  /// The changes that are not written yet, oldest first: what is read counts them in.
  static final _unwritten = <(String key, _Change change)>[];

  /// Null where none are kept, or none that can be read.
  static HermesProjectPlaces? of(String scope) {
    for (final record in _records(PreferenceKeys.hermesProjectPlaces)) {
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
    return _put(PreferenceKeys.hermesProjectPlaces, scope, record);
  }

  /// The projects closed in the list, by id; '' for the chats in none.
  static Set<String> closed(String scope) {
    for (final record in _records(PreferenceKeys.hermesClosedProjects)) {
      final value = _decoded(record);
      if (value?['scope'] != scope) continue;
      if (value?['closed'] case final List<Object?> ids) {
        return ids.whereType<String>().toSet();
      }
    }
    return const {};
  }

  static Future<void> keepClosed(String scope, Set<String> ids) => _put(
    PreferenceKeys.hermesClosedProjects,
    scope,
    jsonEncode({
      'scope': scope,
      'closed': ids.skip(max(0, ids.length - _maxClosed)).toList(),
    }),
  );

  /// Each key is tried, whatever becomes of the other; then a failure is told.
  static Future<void> clearScopes(bool Function(String scope) test) =>
      Future.wait([
        for (final key in const [
          PreferenceKeys.hermesProjectPlaces,
          PreferenceKeys.hermesClosedProjects,
        ])
          _change(
            key,
            (records) => [
              for (final record in records)
                if (_scopeOf(record) case final scope? when !test(scope))
                  record,
            ],
          ),
      ]);

  static List<String> _records(String key) => [
    for (final (changed, change) in _unwritten)
      if (changed == key) change,
  ].fold(_written(key), (records, change) => change(records));

  static List<String> _written(String key) => PreferencesStore.isReady
      ? PreferencesStore.getStringList(key) ?? const []
      : const [];

  static Future<void> _put(String key, String scope, String record) => _change(
    key,
    (records) => [
      for (final other in records)
        if (_scopeOf(other) != scope) other,
      if (record.length <= _maxRecordCharacters) record,
    ],
  );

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
  static Future<void> _change(String key, _Change change) {
    final unwritten = (key, change);
    _unwritten.add(unwritten);
    final result = (_writes ?? Future<void>.value()).then((_) async {
      try {
        final before = _written(key);
        final after = change(before);
        if (before.isEmpty && after.isEmpty) return;
        await PreferencesStore.putChecked(key, after);
      } finally {
        _unwritten.remove(unwritten);
      }
    });
    late final Future<void> tail;
    tail = result.catchError((_) {}).whenComplete(() {
      if (identical(_writes, tail)) _writes = null;
    });
    _writes = tail;
    return result;
  }
}
