/// The Hermes gateway's background tasks (Settings › Hermes Agent ›
/// Background Tasks): the model and effort each task Hermes runs beside a
/// chat uses, and the rules a change follows.
///
/// Which tasks there are comes from GET `/api/model/auxiliary` (its 11
/// built-ins, then the tasks plugins registered, with their labels). What
/// each task uses comes from the config as written
/// (`GET /api/config?include_defaults=false`, its `auxiliary` block), never
/// from that route's routes: those are read from the merged config, with
/// each `${NAME}` reference expanded. A task's slot may hold keys the user
/// never sees (`api_key`, `base_url`, `key_env`, `api_mode`); they stay in
/// core, and only a task's provider, model and effort leave it.
library;

import 'package:meta/meta.dart';

import 'hermes_gateway_fallbacks.dart' show hermesFallbackValuesEqual;
import 'hermes_gateway_model.dart';

/// The config key the tasks' routes are stored under.
const String kHermesTasksKey = 'auxiliary';

/// The task name that resets every task to the main model
/// (POST `/api/model/set`, scope `auxiliary`).
const String kHermesResetAllTasks = '__reset__';

/// The tasks Hermes ships, in its order.
const List<String> kHermesBuiltInTasks = [
  'vision',
  'compression',
  'approval',
  'mcp',
  'title_generation',
  'review',
  'voice_chat',
  'triage_specifier',
  'kanban_decomposer',
  'profile_describer',
  'curator',
];

/// The efforts a task takes: `none` (reasoning off), then Hermes's levels.
const List<String> kHermesTaskEfforts = [
  'none',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
  'ultra',
];

/// How long a plugin's label for its task may be, in characters.
const int kHermesTaskLabelLimit = 80;

/// How many tasks a reply may name: more is refused whole (a list cut
/// short would let a change or the reset touch tasks never shown).
const int kHermesTaskLimit = 64;

/// The effort Hermes uses for a task whose slot names none, where it ships
/// one (`DEFAULT_CONFIG`'s `auxiliary.voice_chat.reasoning_effort`).
const Map<String, String> _shippedEffort = {'voice_chat': 'none'};

/// What a task uses, as shown: a model ([choice]; null is the main model)
/// and an effort ([effort]; null is the main model's).
@immutable
final class HermesTaskRoute {
  const HermesTaskRoute({this.choice, this.effort});

  final HermesModelChoice? choice;
  final String? effort;

  @override
  bool operator ==(Object other) =>
      other is HermesTaskRoute &&
      other.choice == choice &&
      other.effort == effort;

  @override
  int get hashCode => Object.hash(choice, effort);

  @override
  String toString() => 'HermesTaskRoute($choice, $effort)';
}

/// A background task as shown.
@immutable
final class HermesGatewayTask {
  const HermesGatewayTask({
    required this.key,
    required this.route,
    this.label,
    this.plugin = false,
    this.inheritsFrom,
  });

  /// Hermes's name for it (`title_generation`).
  final String key;

  /// A plugin's label for its task, cleaned; null for a built-in (Conduit
  /// names those).
  final String? label;

  /// Registered by a plugin.
  final bool plugin;

  /// The task a plugin's task follows while it uses the main model.
  final String? inheritsFrom;

  final HermesTaskRoute route;

  /// Whether it uses what it uses on the main model
  /// ([hermesMainTaskRoute]): no model of its own, and the effort Hermes
  /// ships for it. Use Main Model for All changes a task only when not.
  bool get onMainRoute => route == hermesMainTaskRoute(key);
}

/// The background tasks, in Hermes's order.
@immutable
final class HermesGatewayTasks {
  const HermesGatewayTasks({required this.tasks});

  final List<HermesGatewayTask> tasks;
}

/// How a change of the tasks ended. [outcome] and [reason] as for the
/// default model; [warning] with a [HermesGatewayModelOutcome.confirm].
@immutable
final class HermesGatewayTasksChange {
  const HermesGatewayTasksChange(
    this.outcome, {
    this.reason,
    this.current,
    this.warning,
  });

  final HermesGatewayModelOutcome outcome;
  final HermesGatewayModelReason? reason;

  /// The tasks as read after the change (or before it, when refused
  /// unsent after a read); null when none came.
  final HermesGatewayTasks? current;

  /// The gateway's own words when it asks first, cleaned.
  final String? warning;
}

/// What a task uses while it uses the main model: no model of its own, and
/// the effort Hermes ships for it (none for most).
HermesTaskRoute hermesMainTaskRoute(String task) =>
    HermesTaskRoute(effort: _shippedEffort[task]);

/// The route the `auxiliary` block as written ([asWritten], the config)
/// gives [task].
HermesTaskRoute hermesTaskRouteAsWritten(
  Map<String, Object?> asWritten,
  String task,
) => _routeOf(_slotOf(asWritten[kHermesTasksKey], task), task);

/// The tasks a GET `/api/model/auxiliary` reply ([listed]) names, each with
/// the route the config as written ([asWritten]) gives it. Throws when the
/// reply holds no list of tasks, or names more than [kHermesTaskLimit]:
/// the tasks are read whole or not at all.
HermesGatewayTasks readHermesGatewayTasks(
  Object? listed,
  Map<String, Object?> asWritten,
) {
  final rows = listed is Map ? listed['tasks'] : null;
  if (rows is! List) {
    throw const FormatException('Hermes answered its tasks without a list.');
  }
  final tasks = <HermesGatewayTask>[];
  final seen = <String>{};
  for (final row in rows) {
    if (row is! Map) continue;
    final key = hermesGatewayName(row['task']);
    if (key == null || !seen.add(key)) continue;
    if (seen.length > kHermesTaskLimit) {
      throw const FormatException('Hermes named more tasks than are taken.');
    }
    final builtIn = kHermesBuiltInTasks.contains(key);
    final pluginName = row['plugin'];
    final plugin =
        !builtIn || (pluginName is String && pluginName.trim().isNotEmpty);
    final label = plugin
        ? cleanHermesGatewayText(
            row['label'] is String
                ? (row['label'] as String).replaceAll('\n', ' ')
                : null,
            limit: kHermesTaskLabelLimit,
          )
        : null;
    final inherits = hermesGatewayName(row['inherit_from']);
    tasks.add(
      HermesGatewayTask(
        key: key,
        label: label,
        plugin: plugin,
        inheritsFrom: inherits == key ? null : inherits,
        route: hermesTaskRouteAsWritten(asWritten, key),
      ),
    );
  }
  return HermesGatewayTasks(tasks: List.unmodifiable(tasks));
}

/// Whether [target] may be sent for [task], where it showed [seen]: not
/// for an unknown effort, the main model with an effort of its own, a
/// blank model or provider, or nothing to change.
bool hermesTaskChangeAllowed(
  String task,
  HermesTaskRoute target,
  HermesTaskRoute seen,
) {
  if (hermesGatewayName(task) != task || task == kHermesResetAllTasks) {
    return false;
  }
  final effort = target.effort;
  // An effort as written that isn't one Hermes lists is kept as it is; only
  // a new one must be listed.
  if (effort != null &&
      effort != seen.effort &&
      !kHermesTaskEfforts.contains(effort)) {
    return false;
  }
  final choice = target.choice;
  if (choice == null) {
    if (effort != null) return false;
  } else if (choice.provider.trim().isEmpty ||
      choice.model.trim().isEmpty ||
      choice.provider.trim().toLowerCase() == 'auto') {
    return false;
  }
  return target != seen;
}

/// The body of POST `/api/model/set` that makes [task] use [target], where
/// it showed [seen]: the main model clears the task's model, endpoint and
/// effort (`provider auto`, `model ""`, effort null), so the gateway's
/// confirmation can't hold it; a model is sent as its provider and model
/// only (Hermes resolves a named provider's endpoint and key itself), with
/// an effort only when it changes.
Map<String, Object?> hermesTaskChangeBody(
  String task,
  HermesTaskRoute target,
  HermesTaskRoute seen, {
  bool confirmed = false,
}) {
  final choice = target.choice;
  return {
    'scope': 'auxiliary',
    'task': task,
    if (choice == null) ...{
      'provider': 'auto',
      'model': '',
      'reasoning_effort': null,
    } else ...{
      'provider': choice.provider.trim(),
      'model': choice.model.trim(),
      if (target.effort != seen.effort) 'reasoning_effort': target.effort,
    },
    if (confirmed) 'confirm_expensive_model': true,
  };
}

/// [target] as it is sent ([hermesTaskChangeBody]): its provider and model
/// without outer spaces. What the read after a change is compared with.
HermesTaskRoute hermesTaskRouteSent(HermesTaskRoute target) {
  final choice = target.choice;
  return choice == null
      ? target
      : HermesTaskRoute(
          choice: HermesModelChoice(
            provider: choice.provider.trim(),
            model: choice.model.trim(),
          ),
          effort: target.effort,
        );
}

/// The body that resets every task to the main model. `model` is empty, so
/// the gateway's confirmation can't hold it (Hermes Desktop sends the main
/// model's name, which can).
const Map<String, Object?> kHermesResetTasksBody = {
  'scope': 'auxiliary',
  'task': kHermesResetAllTasks,
  'provider': 'auto',
  'model': '',
};

/// Whether the tasks as read now ([fresh]) are still the ones shown
/// ([seen]): the same tasks, in the same order, each with the same route.
bool hermesTasksStillShown(
  List<({String task, HermesTaskRoute route})> seen,
  HermesGatewayTasks fresh,
) {
  final now = fresh.tasks;
  if (now.length != seen.length) return false;
  for (var i = 0; i < now.length; i++) {
    if (now[i].key != seen[i].task || now[i].route != seen[i].route) {
      return false;
    }
  }
  return true;
}

/// A change's outcome, by H4a's rule, judged on what is read back as
/// written: [expected] read back for every task in [tasks] is made; the
/// `auxiliary` block read back exactly as it was before ([before], in
/// full, hidden keys included) after an answer is not stored; anything
/// else is not known. With no read after, it is not known and unverified.
HermesGatewayTasksChange hermesGatewayTasksOutcome({
  required HermesGatewayModelSend send,
  required Iterable<String> tasks,
  required HermesTaskRoute Function(String task) expected,
  required Object? before,
  required ({Map<String, Object?> asWritten, HermesGatewayTasks shown})? after,
}) {
  if (after == null) {
    return const HermesGatewayTasksChange(
      HermesGatewayModelOutcome.unknown,
      reason: HermesGatewayModelReason.unverified,
    );
  }
  final made = tasks.every(
    (task) => hermesTaskRouteAsWritten(after.asWritten, task) == expected(task),
  );
  if (made) {
    return HermesGatewayTasksChange(
      HermesGatewayModelOutcome.made,
      current: after.shown,
    );
  }
  if (send == HermesGatewayModelSend.answered &&
      _sameBlock(before, after.asWritten[kHermesTasksKey])) {
    return HermesGatewayTasksChange(
      HermesGatewayModelOutcome.refused,
      reason: HermesGatewayModelReason.notStored,
      current: after.shown,
    );
  }
  return HermesGatewayTasksChange(
    HermesGatewayModelOutcome.unknown,
    current: after.shown,
  );
}

/// Two `auxiliary` blocks as written hold the same, in full (an absent
/// block is an empty one).
bool _sameBlock(Object? a, Object? b) => hermesFallbackValuesEqual(
  [a ?? const <String, Object?>{}],
  [b ?? const <String, Object?>{}],
);

Map<Object?, Object?> _slotOf(Object? block, String task) {
  final slot = block is Map ? block[task] : null;
  return slot is Map ? slot : const <Object?, Object?>{};
}

HermesTaskRoute _routeOf(Map<Object?, Object?> slot, String task) {
  final provider = _text(slot['provider']);
  final model = _text(slot['model']);
  final pinned =
      (provider != null && provider.toLowerCase() != 'auto') || model != null;
  return HermesTaskRoute(
    choice: pinned
        ? HermesModelChoice(provider: provider ?? 'auto', model: model ?? '')
        : null,
    effort: slot.containsKey('reasoning_effort')
        ? _effort(slot['reasoning_effort'])
        : _shippedEffort[task],
  );
}

/// An effort as written: blank is the main model's; `none`, `false` and
/// `disabled` are none; a level is itself; anything else is shown as
/// written (bounded), as Hermes would refuse to read it.
String? _effort(Object? value) {
  if (value == false) return 'none';
  if (value is! String) return null;
  final written = value.trim();
  final effort = written.toLowerCase();
  if (effort.isEmpty) return null;
  if (const {'none', 'false', 'disabled'}.contains(effort)) return 'none';
  if (kHermesTaskEfforts.contains(effort)) return effort;
  return cleanHermesGatewayText(written, limit: 40);
}

String? _text(Object? value) {
  final text = switch (value) {
    final String s => s.trim(),
    final num n => '$n',
    _ => null,
  };
  return text == null || text.isEmpty ? null : text;
}
