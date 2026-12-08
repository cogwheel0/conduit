/// The Hermes gateway's fallback models (Settings › Hermes Agent › Model):
/// what is shown of `fallback_providers`, and the rules a change follows.
///
/// The list is read from the config as written
/// (`GET /api/config?include_defaults=false`), never from the merged read:
/// that one expands each `${NAME}` reference to its value, and Hermes keeps
/// a reference on save only where it is unchanged at the same place, so a
/// list rebuilt from it writes secrets as plain text once entries move.
///
/// An entry may hold keys the user never sees (`api_key`, `base_url`,
/// `key_env`, `api_mode`, …), and an `api_key` written in plain text is
/// still a secret. They stay here: only each entry's provider and model
/// leave core. A change names each row by the place it was shown at, so
/// a kept entry carries its own keys exactly, also when two entries share
/// a model under different endpoints.
library;

import 'package:meta/meta.dart';

import 'hermes_gateway_model.dart';
import 'hermes_gateway_settings.dart';

/// The config key the list is stored under.
const String kHermesFallbacksKey = 'fallback_providers';

/// The older key Hermes still adds to the chain when it is set.
const String kHermesLegacyFallbackKey = 'fallback_model';

/// How many fallback models a change may leave once one is added.
const int kHermesFallbackLimit = 10;

/// The fallback models as shown.
@immutable
final class HermesGatewayFallbacks {
  const HermesGatewayFallbacks({
    required this.entries,
    this.legacy = const <HermesModelChoice>[],
  });

  /// In the order Hermes tries them: the entries it uses (a provider and a
  /// model each).
  final List<HermesModelChoice> entries;

  /// Entries of the older `fallback_model` key that Hermes tries after
  /// [entries] and that none of them already names: shown, not edited.
  final List<HermesModelChoice> legacy;
}

/// A row of a changed list.
@immutable
sealed class HermesFallbackRow {
  const HermesFallbackRow();
}

/// The entry shown at place [from], with everything it holds.
final class HermesFallbackKept extends HermesFallbackRow {
  const HermesFallbackKept(this.from);

  final int from;

  @override
  bool operator ==(Object other) =>
      other is HermesFallbackKept && other.from == from;

  @override
  int get hashCode => from.hashCode;
}

/// A model added to the list: it holds its provider and model only, and
/// Hermes resolves the provider's endpoint and key itself, as for an entry
/// Hermes Desktop adds.
final class HermesFallbackAdded extends HermesFallbackRow {
  const HermesFallbackAdded(this.choice);

  final HermesModelChoice choice;

  @override
  bool operator ==(Object other) =>
      other is HermesFallbackAdded && other.choice == choice;

  @override
  int get hashCode => choice.hashCode;
}

/// How a change of the list ended.
@immutable
final class HermesGatewayFallbacksChange {
  const HermesGatewayFallbacksChange(this.outcome, {this.reason, this.current});

  final HermesGatewaySettingOutcome outcome;
  final HermesGatewaySettingReason? reason;

  /// The list as read after the change (or before it, when refused unsent
  /// after a read); null when none came.
  final HermesGatewayFallbacks? current;
}

/// The entries of a `fallback_providers` (or `fallback_model`) value as
/// written: those Hermes uses (a map with a provider and a model), in
/// order, and the rest, which Hermes skips and a change carries as they
/// are.
({List<Map<String, Object?>> used, List<Object?> skipped})
hermesFallbackEntries(Object? value) {
  final all = switch (value) {
    final List<Object?> list => list,
    final Map<Object?, Object?> one => <Object?>[one],
    _ => const <Object?>[],
  };
  final used = <Map<String, Object?>>[];
  final skipped = <Object?>[];
  for (final entry in all) {
    if (entry is Map && _choiceOf(entry) != null) {
      used.add(entry.cast<String, Object?>());
    } else {
      skipped.add(entry);
    }
  }
  return (used: used, skipped: skipped);
}

/// The fallback models a config as written holds.
HermesGatewayFallbacks readHermesGatewayFallbacks(
  Map<String, Object?> asWritten,
) {
  final used = hermesFallbackEntries(asWritten[kHermesFallbacksKey]).used;
  final routes = {for (final entry in used) _route(entry)};
  final legacy = <HermesModelChoice>[];
  for (final entry in hermesFallbackEntries(
    asWritten[kHermesLegacyFallbackKey],
  ).used) {
    // Hermes skips one that names a route already listed.
    if (routes.add(_route(entry))) legacy.add(_choiceOf(entry)!);
  }
  return HermesGatewayFallbacks(
    entries: List.unmodifiable([for (final entry in used) _choiceOf(entry)!]),
    legacy: List.unmodifiable(legacy),
  );
}

/// Why [rows] can't be sent for a list shown as [seen], or null when they
/// can: a place not shown or kept twice, a blank or repeated model, or one
/// added to a list that would then be longer than [kHermesFallbackLimit].
HermesGatewaySettingReason? hermesFallbackRowsProblem(
  List<HermesFallbackRow> rows,
  List<HermesModelChoice> seen,
) {
  final kept = <int>{};
  final named = <HermesModelChoice>{};
  var added = false;
  for (final row in rows) {
    switch (row) {
      case HermesFallbackKept(:final from):
        if (from < 0 || from >= seen.length || !kept.add(from)) {
          return HermesGatewaySettingReason.notAllowed;
        }
      case HermesFallbackAdded(:final choice):
        final trimmed = _trimmed(choice);
        if (trimmed.provider.isEmpty || trimmed.model.isEmpty) {
          return HermesGatewaySettingReason.notAllowed;
        }
        added = true;
    }
  }
  // An added model must not repeat a row; two kept entries may share one
  // (another endpoint each).
  for (final row in rows) {
    if (row case HermesFallbackKept(:final from)) named.add(seen[from]);
  }
  for (final row in rows) {
    if (row case HermesFallbackAdded(:final choice)) {
      if (!named.add(_trimmed(choice))) {
        return HermesGatewaySettingReason.notAllowed;
      }
    }
  }
  if (added && rows.length > kHermesFallbackLimit) {
    return HermesGatewaySettingReason.outOfRange;
  }
  return null;
}

/// Whether the list as read now ([fresh]) is still the one shown
/// ([seen]): the same models, in the same order and number. The one test
/// before a change is sent.
bool hermesFallbacksStillShown(
  List<HermesModelChoice> seen,
  HermesGatewayFallbacks fresh,
) {
  final now = fresh.entries;
  if (now.length != seen.length) return false;
  for (var i = 0; i < now.length; i++) {
    if (now[i] != seen[i]) return false;
  }
  return true;
}

/// The value to write for [rows]: each kept row is the entry read fresh
/// at its place, exactly as written (its hidden keys with it), each added
/// row its provider and model, then the entries Hermes skips, as they
/// were. [fresh] is the `fallback_providers` value as written, read right
/// before, whose used entries are the ones shown.
List<Object?> hermesFallbacksToWrite(
  List<HermesFallbackRow> rows,
  Object? fresh,
) {
  final entries = hermesFallbackEntries(fresh);
  return [
    for (final row in rows)
      switch (row) {
        HermesFallbackKept(:final from) => entries.used[from],
        HermesFallbackAdded(:final choice) => <String, Object?>{
          'provider': _trimmed(choice).provider,
          'model': _trimmed(choice).model,
        },
      },
    ...entries.skipped,
  ];
}

/// A change's outcome, by H4a's rule (`hermesGatewaySettingOutcome`),
/// judged on the entries themselves, not only their models: two entries
/// may share a model under different endpoints, and a swap of them reads
/// the same as pairs. A refused request is refused; [readBack] (the
/// `fallback_providers` value read after it, as written) equal to
/// [written] is made; equal to [before] (the value read right before it)
/// after an answer is not stored; anything else is not known. With no
/// read after, it is not known and unverified. [after] is what is shown of
/// [readBack].
HermesGatewayFallbacksChange hermesGatewayFallbacksOutcome({
  required HermesGatewaySettingSend send,
  required List<Object?> written,
  required Object? before,
  required ({Object? readBack, HermesGatewayFallbacks shown})? after,
}) {
  if (send == HermesGatewaySettingSend.refused) {
    return HermesGatewayFallbacksChange(
      HermesGatewaySettingOutcome.refused,
      reason: HermesGatewaySettingReason.failed,
      current: after?.shown,
    );
  }
  if (after == null) {
    return const HermesGatewayFallbacksChange(
      HermesGatewaySettingOutcome.unknown,
      reason: HermesGatewaySettingReason.unverified,
    );
  }
  if (hermesFallbackValuesEqual(written, after.readBack)) {
    return HermesGatewayFallbacksChange(
      HermesGatewaySettingOutcome.made,
      current: after.shown,
    );
  }
  if (send == HermesGatewaySettingSend.answered &&
      hermesFallbackValuesEqual(before, after.readBack)) {
    return HermesGatewayFallbacksChange(
      HermesGatewaySettingOutcome.refused,
      reason: HermesGatewaySettingReason.notStored,
      current: after.shown,
    );
  }
  return HermesGatewayFallbacksChange(
    HermesGatewaySettingOutcome.unknown,
    current: after.shown,
  );
}

/// Whether two `fallback_providers` values, as written, hold the same
/// entries in the same order: compared in full, values by equality (a
/// map's keys in any order; `1` and `1.0` alike), with an absent key the
/// empty list and a single entry written as a map a list of one, as Hermes
/// reads them.
bool hermesFallbackValuesEqual(Object? a, Object? b) =>
    _deepEqual(_asList(a), _asList(b));

List<Object?> _asList(Object? value) => switch (value) {
  null => const <Object?>[],
  final List<Object?> list => list,
  final Map<Object?, Object?> one => <Object?>[one],
  _ => <Object?>[value],
};

bool _deepEqual(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final MapEntry(:key, :value) in a.entries) {
      if (!b.containsKey(key) || !_deepEqual(value, b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEqual(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// [choice] as Hermes reads it back: without outer spaces.
HermesModelChoice _trimmed(HermesModelChoice choice) => HermesModelChoice(
  provider: choice.provider.trim(),
  model: choice.model.trim(),
);

HermesModelChoice? _choiceOf(Map<Object?, Object?> entry) {
  final provider = _text(entry['provider']);
  final model = _text(entry['model']);
  if (provider == null || model == null) return null;
  return HermesModelChoice(provider: provider, model: model);
}

String? _text(Object? value) {
  final text = switch (value) {
    final String s => s.trim(),
    final num n => '$n',
    _ => null,
  };
  return text == null || text.isEmpty ? null : text;
}

/// A route as Hermes tells two apart: provider and model, ignoring case,
/// and the endpoint (an endpoint only compared, never kept).
(String, String, String) _route(Map<Object?, Object?> entry) {
  final url = entry['base_url'];
  return (
    _text(entry['provider'])!.toLowerCase(),
    _text(entry['model'])!.toLowerCase(),
    url is String
        ? url.trim().replaceFirst(RegExp(r'/+$'), '').toLowerCase()
        : '',
  );
}
