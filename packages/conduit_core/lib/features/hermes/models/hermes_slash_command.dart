import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';

/// What a window does for a Hermes `/` command instead of sending it as a
/// message, as Hermes Desktop does for the same command.
enum HermesSlashAction {
  /// `/btw <question>`: a side question, answered from a snapshot of the
  /// chat without interrupting it (`prompt.btw`).
  btw,

  /// `/bg <prompt>`: a run in a separate background session
  /// (`prompt.background`); its answer comes back to the chat.
  background,

  /// `/new`: a new chat.
  newChat,

  /// `/stop`: stops the running turn.
  stop,

  /// `/undo`: Undo Last Turn.
  undo,

  /// `/retry`: the last answer again.
  retry,

  /// `/steer <text>`: steers the running turn (sent as a message when
  /// none runs).
  steer,

  /// `/queue <text>`: the next message after the running turn (sent at
  /// once when none runs).
  queue,

  /// `/agents`: the chat's background work.
  agents,

  /// `/compress [focus]`: summarizes the chat's older messages.
  compress,

  /// `/rollback`: the chat's checkpoints, to look at and restore.
  rollback,
}

/// One row of a Hermes chat's `/` menu.
final class HermesSlashCommand {
  const HermesSlashCommand({
    required this.name,
    this.description,
    this.skill = false,
    this.action,
    this.argumentMode,
    this.aliases = const <String>[],
  });

  /// Without its `/`.
  final String name;
  final String? description;

  /// A skill, not one of Hermes' commands.
  final bool skill;

  /// What the window does for it; null when it is sent and Hermes runs it.
  final HermesSlashAction? action;

  /// `options`, `text` or `mixed`, when Hermes said.
  final String? argumentMode;

  /// Other names it answers to, without their `/`.
  final List<String> aliases;

  @override
  bool operator ==(Object other) =>
      other is HermesSlashCommand &&
      other.name == name &&
      other.description == description &&
      other.skill == skill &&
      other.action == action &&
      other.argumentMode == argumentMode &&
      _sameList(other.aliases, aliases);

  @override
  int get hashCode => Object.hash(
    name,
    description,
    skill,
    action,
    argumentMode,
    Object.hashAll(aliases),
  );

  @override
  String toString() =>
      'HermesSlashCommand(/$name${skill ? ', skill' : ''}'
      '${action == null ? '' : ', ${action!.name}'})';
}

bool _sameList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The commands Hermes Desktop answers with an action of its own, by their
/// canonical names; `/background` is its alias of `/bg`, which the gateway
/// does not list.
const Map<String, HermesSlashAction> _kActions = {
  'btw': HermesSlashAction.btw,
  'bg': HermesSlashAction.background,
  'new': HermesSlashAction.newChat,
  'stop': HermesSlashAction.stop,
  'undo': HermesSlashAction.undo,
  'retry': HermesSlashAction.retry,
  'steer': HermesSlashAction.steer,
  'queue': HermesSlashAction.queue,
  'agents': HermesSlashAction.agents,
  'compress': HermesSlashAction.compress,
  'rollback': HermesSlashAction.rollback,
};

const Map<String, List<String>> _kLocalAliases = {
  'bg': <String>['background'],
};

/// Commands Hermes Desktop answers with a window of its own that Conduit
/// has none of, or has as its own control (the model picker, Reasoning
/// Effort, approval mode, Rename, Branch from Here): run on the gateway
/// they would act on the gateway's terminal session, not this chat, so
/// they are not offered.
const Set<String> kHermesWindowOnlySlashCommands = {
  'model',
  'reasoning',
  'yolo',
  'title',
  'branch',
  'resume',
  'help',
  'profile',
  'skin',
  'wake',
  'handoff',
  'browser',
  'journey',
  'palette',
  'pet',
  'pets',
  'hatch',
  'config',
  'history',
  'save',
  'export',
  'import',
  'timestamps',
};

/// The most rows a catalog gives the menu.
const int kMaxHermesSlashCommands = 1000;

/// The rows of a Hermes chat's `/` menu, read from a Desktop Gateway's
/// `commands.catalog` answer.
///
/// Hermes' own commands come first, in the catalog's order: only those the
/// gateway offers to remote clients (`commands[name].desktop` unset), under
/// their canonical names (each alias goes with its command), and not the
/// [kHermesWindowOnlySlashCommands]. Then the skills, most used first.
///
/// A gateway older than the per-command metadata says nothing about where
/// its commands run: every row it lists is kept, as sent.
List<HermesSlashCommand> hermesSlashCommandsFromCatalog(Object? catalog) {
  if (catalog is! Map) return const <HermesSlashCommand>[];
  final pairs = catalog['pairs'];
  if (pairs is! List) return const <HermesSlashCommand>[];
  final meta = catalog['commands'];
  final canon = catalog['canon'];
  final skills = catalog['skills'];
  final commands = <HermesSlashCommand>[];
  final skillRows = <(HermesSlashCommand, int)>[];
  final aliases = <String, List<String>>{};
  final seen = <String>{};

  for (final pair in pairs.take(kMaxHermesSlashCommands)) {
    if (pair is! List || pair.isEmpty) continue;
    final raw = pair.first;
    if (raw is! String || !raw.startsWith('/')) continue;
    final name = validateHermesOpaqueIdentifier(raw.substring(1));
    if (name == null || !seen.add(name)) continue;
    final description = pair.length > 1
        ? validateHermesBoundedString(
            pair[1],
            maxCharacters: 4096,
            allowEmpty: true,
          )?.trim()
        : null;
    final entry = meta is Map ? meta[raw] : null;
    final skillEntry = skills is Map ? skills[raw] : null;
    final isSkill = skillEntry != null || (meta is Map && entry == null);
    if (isSkill) {
      final usage = skillEntry is Map ? skillEntry['usage'] : null;
      skillRows.add((
        HermesSlashCommand(
          name: name,
          description: description == null || description.isEmpty
              ? null
              : description,
          skill: true,
        ),
        usage is int ? usage : 0,
      ));
      continue;
    }
    final canonical = canon is Map ? canon[raw] : null;
    if (canonical is String && canonical != raw) continue;
    if (meta is Map) {
      if (entry is! Map) continue;
      final desktop = entry['desktop'];
      if (desktop is String && desktop.isNotEmpty) continue;
      final subcommands = entry['desktop_subcommands'];
      if (subcommands is List && subcommands.isEmpty) continue;
    }
    if (kHermesWindowOnlySlashCommands.contains(name)) continue;
    final mode = entry is Map ? entry['argument_mode'] : null;
    commands.add(
      HermesSlashCommand(
        name: name,
        description: description == null || description.isEmpty
            ? null
            : description,
        action: _kActions[name],
        argumentMode: mode is String && mode.isNotEmpty ? mode : null,
      ),
    );
  }

  // Hermes lists an alias only in `canon` (alias -> canonical name).
  if (canon is Map) {
    for (final MapEntry(:key, :value) in canon.entries) {
      if (key is! String || value is! String || key == value) continue;
      if (!key.startsWith('/') || !value.startsWith('/')) continue;
      final alias = validateHermesOpaqueIdentifier(key.substring(1));
      if (alias == null) continue;
      final list = aliases.putIfAbsent(value.substring(1), () => <String>[]);
      if (!list.contains(alias)) list.add(alias);
    }
  }
  skillRows.sort((a, b) {
    final byUse = b.$2.compareTo(a.$2);
    return byUse != 0 ? byUse : a.$1.name.compareTo(b.$1.name);
  });
  return <HermesSlashCommand>[
    for (final command in commands)
      HermesSlashCommand(
        name: command.name,
        description: command.description,
        action: command.action,
        argumentMode: command.argumentMode,
        aliases: <String>[
          ...?aliases[command.name],
          ...?_kLocalAliases[command.name],
        ],
      ),
    for (final (skill, _) in skillRows) skill,
  ];
}
