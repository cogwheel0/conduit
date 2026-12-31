part of 'workspace_tool_skill_settings_pages_test.dart';

final class _Tools extends WorkspaceTools {
  /// Holds the answers to a switch, when a test sets it.
  AskedSides? switching;

  _Tools([this.items = const []]);

  final List<WorkspaceToolSummary> items;
  final created = <WorkspaceToolForm>[];
  final updated = <WorkspaceToolForm>[];
  final toggled = <String>[];
  final deleted = <String>[];
  final fetched = <String>[];
  final valveSaves = <(bool, Map<String, dynamic>)>[];
  Completer<void>? urlGate;
  Object? createError;
  Object? valvesError;

  /// Runs as a switch or a valve save is sent, before it answers.
  void Function()? onSend;

  /// What a switch or a valve save fails with, once sent.
  Object? sendError;

  @override
  Future<WorkspaceCollectionState<WorkspaceToolSummary>> build() async =>
      WorkspaceCollectionState(items: items, total: items.length);

  @override
  Future<WorkspaceToolDetail> create(WorkspaceToolForm form) async {
    final error = createError;
    if (error != null) throw error;
    created.add(form);
    return WorkspaceToolSummary(id: form.id, name: form.name, userId: 'owner');
  }

  @override
  Future<WorkspaceToolDetail> updateItem(
    String id,
    WorkspaceToolForm form,
  ) async {
    updated.add(form);
    return _tool();
  }

  final accessSaves = <List<WorkspaceAccessGrantInput>>[];

  /// What the server keeps of an access list sent: by default all of it.
  List<WorkspaceAccessGrantInput> Function(
    List<WorkspaceAccessGrantInput> grants,
  )
  keepAccess = (grants) => grants;

  @override
  Future<WorkspaceToolDetail> updateAccess(
    String id,
    List<WorkspaceAccessGrantInput> grants,
  ) async {
    accessSaves.add(grants);
    return WorkspaceToolSummary(
      id: id,
      name: 'Star Chart',
      userId: 'owner',
      writeAccess: true,
      accessGrants: [
        for (final grant in keepAccess(grants))
          WorkspaceAccessGrant(
            principalType: grant.principalType,
            principalId: grant.principalId,
            permission: grant.permission,
          ),
      ],
    );
  }

  @override
  Future<({bool last, WorkspaceToolDetail? item})> setActive(
    String id,
    bool on,
  ) async {
    onSend?.call();
    if (sendError case final error?) throw error;
    toggled.add(id);
    // As Open WebUI answers a toggle: no source, no write access.
    return (
      last: await switching?.ask(on) ?? true,
      item: WorkspaceToolSummary(
        id: 'tool-1',
        name: 'Star Chart',
        userId: 'owner',
        isActive: on,
      ),
    );
  }

  @override
  Future<void> delete(String id) async => deleted.add(id);

  /// Runs as an export is read, before it answers.
  void Function()? onExport;

  @override
  Future<Map<String, dynamic>> exportOne(String id) async {
    onExport?.call();
    return {'id': id, 'content': 'class Tools:\n    pass\n'};
  }

  /// Holds the next read of the valves, when set.
  Completer<void>? valvesGate;

  /// What the server's valves read as: units, in turn, per read.
  final unitsRead = <String?>[];

  @override
  Future<Map<String, dynamic>> loadFromUrl(String url) async {
    fetched.add(url);
    await urlGate?.future;
    return {
      'name': 'moon_phase',
      'content': '"""\ntitle: Moon Phase\n"""\nclass Tools:\n    pass\n',
      'meta': {'description': 'Says the phase of the moon'},
    };
  }

  @override
  Future<WorkspaceValveSpec?> toolValvesSpec(String id) async =>
      const WorkspaceValveSpec(
        schema: {
          'properties': {
            'units': {
              'title': 'Units',
              'type': 'string',
              'enum': ['metric', 'imperial'],
            },
            'limit': {'title': 'Limit', 'type': 'integer', 'default': 5},
          },
        },
      );

  @override
  Future<Map<String, dynamic>> toolValves(String id) async {
    final gate = valvesGate;
    valvesGate = null;
    final units = unitsRead.isEmpty ? null : unitsRead.removeAt(0);
    await gate?.future;
    final error = valvesError;
    if (error != null) throw error;
    return {'units': units, 'limit': null};
  }

  @override
  Future<WorkspaceValveSpec?> userToolValvesSpec(String id) async => null;

  @override
  Future<Map<String, dynamic>> userToolValves(String id) async => {};

  @override
  Future<void> updateToolValves(String id, Map<String, dynamic> valves) async {
    onSend?.call();
    if (sendError case final error?) throw error;
    valveSaves.add((false, valves));
  }

  @override
  Future<void> refresh() async {}
}

final class _Skills extends WorkspaceSkills {
  /// Holds the answers to a switch, when a test sets it.
  AskedSides? switching;

  _Skills();

  final List<WorkspaceSkillSummary> items = const [];
  final created = <WorkspaceSkillForm>[];
  final updated = <WorkspaceSkillForm>[];
  final toggled = <String>[];
  final deleted = <String>[];
  final cloned = <(String, String)>[];
  Object? cloneError;

  /// Runs as a clone is asked for, before it answers.
  void Function()? onClone;

  @override
  Future<WorkspaceCollectionState<WorkspaceSkillSummary>> build() async =>
      WorkspaceCollectionState(items: items, total: items.length);

  @override
  Future<WorkspaceSkillDetail> clone(
    String id, {
    required String newId,
    required String name,
  }) async {
    onClone?.call();
    final error = cloneError;
    if (error != null) throw error;
    cloned.add((id, newId));
    return WorkspaceSkillSummary(id: newId, name: name, userId: 'owner');
  }

  Object? createError;

  @override
  Future<WorkspaceSkillDetail> create(WorkspaceSkillForm form) async {
    final error = createError;
    if (error != null) throw error;
    created.add(form);
    return WorkspaceSkillSummary(id: form.id, name: form.name, userId: 'owner');
  }

  /// Runs as a save is sent, before it answers.
  void Function()? onSave;

  /// What a save fails with, once sent.
  Object? saveError;

  @override
  Future<WorkspaceSkillDetail> updateItem(
    String id,
    WorkspaceSkillForm form,
  ) async {
    updated.add(form);
    onSave?.call();
    if (saveError case final error?) throw error;
    return _skill();
  }

  @override
  Future<({bool last, WorkspaceSkillDetail? item})> setActive(
    String id,
    bool on,
  ) async {
    toggled.add(id);
    // As Open WebUI answers a toggle: no write access.
    return (
      last: await switching?.ask(on) ?? true,
      item: WorkspaceSkillSummary(
        id: 'skill-1',
        name: 'Trail Planner',
        userId: 'owner',
        isActive: on,
      ),
    );
  }

  @override
  Future<void> delete(String id) async => deleted.add(id);

  @override
  Future<void> refresh() async {}
}
