part of 'workspace_settings_pages_test.dart';

User _user({String role = 'user'}) =>
    User(id: 'user-1', username: 'ada', email: 'ada@example.com', role: role);

const _newModel = '$workspaceModelPagePrefix$workspaceNewKey';
const _newPrompt = '$workspacePromptPagePrefix$workspaceNewKey';
final _model1 = workspaceModelPageId('model-1');
final _prompt1 = workspacePromptPageId('prompt-1');
final _model1Key = workspaceEditorKey('model-1');
final _prompt1Key = workspaceEditorKey('prompt-1');

WorkspaceModelSummary _writableModel({bool active = true}) =>
    WorkspaceModelSummary(
      id: 'model-1',
      name: 'Orbit Model',
      userId: 'user-1',
      baseModelId: 'base-1',
      writeAccess: true,
      isActive: active,
      meta: const {'description': 'Answers about orbits'},
    );

WorkspacePromptSummary _prompt({
  bool writeAccess = true,
  List<String> tags = const ['travel'],
  String? versionId = 'v2',
  String content = 'List what to pack for {{destination}}.',
  bool isActive = true,
}) => WorkspacePromptSummary(
  isActive: isActive,
  id: 'prompt-1',
  command: 'packing-list',
  name: 'Packing List',
  content: content,
  userId: 'user-1',
  tags: tags,
  versionId: versionId,
  writeAccess: writeAccess,
  accessGrants: const [
    WorkspaceAccessGrant(
      principalType: WorkspacePrincipalType.group,
      principalId: 'group-1',
      permission: WorkspaceGrantPermission.read,
    ),
  ],
);

final class _Models extends WorkspaceModels {
  /// Holds the answers to a switch, when a test sets it.
  AskedSides? switching;
  Object? switchError;

  _Models([this.items = const []]);

  final List<WorkspaceModelSummary> items;
  final created = <WorkspaceModelForm>[];
  final updated = <WorkspaceModelForm>[];
  final deleted = <String>[];
  final toggled = <String>[];
  final accessSaves = <List<WorkspaceAccessGrantInput>>[];
  final queries = <String>[];
  final imported = <Map<String, dynamic>>[];
  Completer<void>? importGate;
  bool failAccess = false;

  /// What the server keeps of a list sent: all of it unless a test says.
  List<WorkspaceAccessGrantInput> Function(List<WorkspaceAccessGrantInput>)
  keepAccess = (grants) => grants;

  /// Holds an access save, when a test sets it.
  Completer<void>? accessGate;
  Completer<void>? saveGate;

  @override
  Future<WorkspaceCollectionState<WorkspaceModelSummary>> build() async =>
      WorkspaceCollectionState(items: items, total: items.length);

  /// The list read again, as after a change made elsewhere.
  void reread() =>
      state = AsyncData(WorkspaceCollectionState(items: items, total: 1));

  @override
  Future<WorkspaceModelDetail> create(WorkspaceModelForm form) async {
    created.add(form);
    await saveGate?.future;
    return WorkspaceModelSummary(id: form.id, name: form.name, userId: 'u');
  }

  @override
  Future<WorkspaceModelDetail> updateItem(WorkspaceModelForm form) async {
    updated.add(form);
    await saveGate?.future;
    return WorkspaceModelSummary(id: form.id, name: form.name, userId: 'u');
  }

  @override
  Future<WorkspaceModelDetail> updateAccess(
    String id,
    String name,
    List<WorkspaceAccessGrantInput> grants,
  ) async {
    accessSaves.add(grants);
    await accessGate?.future;
    if (failAccess) throw StateError('refused');
    return WorkspaceModelSummary(
      id: id,
      name: name,
      userId: 'u',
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
  Future<({bool last, WorkspaceModelDetail? item})> setActive(
    String id,
    bool on,
  ) async {
    toggled.add(id);
    final last = await switching?.ask(on) ?? true;
    if (switchError case final error?) throw error;
    return (
      last: last,
      item: WorkspaceModelSummary(id: id, name: id, userId: 'u', isActive: on),
    );
  }

  /// Holds the answer to a delete, when a test sets it.
  Completer<void>? deleteGate;

  @override
  Future<void> delete(String id) async {
    deleted.add(id);
    final before = state.requireValue;
    state = AsyncData(
      before.copyWith(
        items: [
          for (final item in before.items)
            if (item.id != id) item,
        ],
      ),
    );
    try {
      await deleteGate?.future;
    } catch (_) {
      state = AsyncData(before);
      rethrow;
    }
  }

  @override
  Future<List<WorkspaceModelDetail>> exportAll() async => items;

  @override
  Future<bool> importItems(List<Map<String, dynamic>> items) async {
    imported.addAll(items);
    final gate = importGate;
    importGate = null;
    await gate?.future;
    return true;
  }

  @override
  Future<void> setQuery(String query) async => queries.add(query);

  @override
  Future<void> refresh() async {}
}

final class _Prompts extends WorkspacePrompts {
  /// Holds the answers to a switch, when a test sets it.
  AskedSides? switching;

  final List<WorkspacePromptSummary> items = const [];
  final created = <WorkspacePromptForm>[];
  final updated = <WorkspacePromptForm>[];
  final toggled = <String>[];
  final deleted = <String>[];
  final liveSet = <String>[];
  Object? createError;
  List<WorkspacePromptHistoryEntry> versions = const [];
  Object? liveError;

  /// Holds a version made live or deleted, when a test sets it.
  Completer<void>? versionGate;

  final accessSaves = <List<WorkspaceAccessGrantInput>>[];

  /// What the server keeps of a list sent: all of it unless a test says.
  List<WorkspaceAccessGrantInput> Function(List<WorkspaceAccessGrantInput>)
  keepAccess = (grants) => grants;

  /// Holds an access save, when a test sets it.
  Completer<void>? accessGate;

  @override
  Future<WorkspacePromptDetail> updateAccess(
    String id,
    List<WorkspaceAccessGrantInput> grants,
  ) async {
    accessSaves.add(grants);
    await accessGate?.future;
    final prompt = _prompt();
    return WorkspacePromptSummary(
      id: prompt.id,
      command: prompt.command,
      name: prompt.name,
      content: prompt.content,
      userId: prompt.userId,
      tags: prompt.tags,
      versionId: prompt.versionId,
      writeAccess: prompt.writeAccess,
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
  Future<WorkspaceCollectionState<WorkspacePromptSummary>> build() async =>
      WorkspaceCollectionState(items: items, total: items.length);

  @override
  Future<WorkspacePromptDetail> create(WorkspacePromptForm form) async {
    final error = createError;
    if (error != null) throw error;
    created.add(form);
    return WorkspacePromptSummary(
      id: 'new',
      command: form.command,
      name: form.name,
      content: form.content,
      userId: 'u',
    );
  }

  @override
  Future<WorkspacePromptDetail> updateItem(
    String id,
    WorkspacePromptForm form,
  ) async {
    updated.add(form);
    return _prompt();
  }

  @override
  Future<({bool last, WorkspacePromptDetail? item})> setActive(
    String id,
    bool on,
  ) async {
    toggled.add(id);
    // As Open WebUI answers a toggle: no write access.
    return (
      last: await switching?.ask(on) ?? true,
      item: _prompt(isActive: on, writeAccess: false),
    );
  }

  @override
  Future<WorkspacePromptDetail> updateMetadata(
    String id, {
    required String name,
    required String command,
    List<String> tags = const [],
  }) async => _prompt();

  @override
  Future<void> delete(String id) async => deleted.add(id);

  @override
  Future<WorkspacePromptDetail> setProductionVersion(
    String id,
    String versionId,
  ) async {
    liveSet.add(versionId);
    await versionGate?.future;
    final error = liveError;
    if (error != null) throw error;
    final live = versions.where((entry) => entry.id == versionId).firstOrNull;
    return _prompt(
      versionId: versionId,
      content: live?.snapshot['content'] as String? ?? _prompt().content,
    );
  }

  final diffs = <(String, String)>[];
  Object? diffError;

  @override
  Future<Map<String, dynamic>> historyDiff(
    String id, {
    required String fromId,
    required String toId,
  }) async {
    diffs.add((fromId, toId));
    final error = diffError;
    if (error != null) throw error;
    return {
      'content_diff': [
        '--- v$fromId',
        '+++ v$toId',
        '@@ -1,2 +1,2 @@',
        ' Packing list',
        '-Pack a towel.',
        '+Pack a hat.',
      ],
      'name_changed': true,
    };
  }

  Object? historyError;
  Completer<void>? historyGate;

  @override
  Future<List<WorkspacePromptHistoryEntry>> history(
    String id, {
    int page = 0,
  }) async {
    final gate = historyGate;
    historyGate = null;
    await gate?.future;
    final error = historyError;
    if (error != null) throw error;
    return versions
        .skip(page * workspacePromptHistoryPageSize)
        .take(workspacePromptHistoryPageSize)
        .toList();
  }

  @override
  Future<void> deleteHistoryEntry(String id, String historyId) async {
    await versionGate?.future;
    versions = [
      for (final entry in versions)
        if (entry.id != historyId) entry,
    ];
  }

  @override
  Future<void> refresh() async {}
}

String _promptRow(String field, [String? key, String? extra]) =>
    workspaceRowId('prompt-$field', key ?? workspaceNewKey, extra);

const _grace = User(
  id: 'user-2',
  username: 'grace',
  email: 'grace@example.com',
  role: 'user',
);

typedef _Pump = Future<_Rig> Function(
  WidgetTester tester, {
  _Models? models,
  _Prompts? prompts,
  Map<String, WorkspaceModelSummary> modelDetails,
  Map<String, WorkspacePromptSummary> promptDetails,
});

/// Holds the read of a model, when a test sets it.
Completer<void>? _modelRead;

Future<WorkspaceModelSummary> _readModel(WorkspaceModelSummary model) async {
  await _modelRead?.future;
  return model;
}

void _switchCases(_Pump pump) {
  testWidgets('a switch pressed while its model is read again goes back', (
    tester,
  ) async {
    final asked = AskedSides()..answer.complete();
    final rig = await pump(
      tester,
      models: _Models()..switching = asked,
      modelDetails: {'model-1': _writableModel()},
    );
    await rig.open(_model1);
    final read = _modelRead = Completer<void>();
    addTearDown(() => _modelRead = null);
    await rig.change(_modelRow('active', _model1Key));
    await rig.change(_modelRow('active', _model1Key));
    check(asked.sides).deepEquals([false, true]);
    // Typed meanwhile, it is not given up for what is read.
    await rig.change(_modelRow('description', _model1Key), 'Charts stars');
    read.complete();
    await rig.settle(Future<void>.value());
    check(rig.row(_model1, _modelRow('description', _model1Key))!.value)
        .equals('Charts stars');
    check(rig.page(_model1).confirmActionId).isNotNull();
  });

  for (final (name, page, row) in [
    ('model', _model1, _modelRow('active', _model1Key)),
    ('prompt', _prompt1, _promptRow('active', _prompt1Key)),
  ]) {
    testWidgets("a $name's switch pressed again on the last account's page asks "
        'the next one for nothing', (tester) async {
      final asked = AskedSides();
      final rig = await pump(
        tester,
        models: _Models()..switching = asked,
        prompts: _Prompts()..switching = asked,
        modelDetails: {'model-1': _writableModel()},
        promptDetails: {'prompt-1': _prompt()},
      );
      await rig.open(page);
      await pressedForNobody(
        asked,
        press: () => rig.change(row),
        leaves: () => rig.container.read(_signedInProvider.notifier).use(_grace),
      );
      await rig.settle(Future<void>.value());
    });
  }

  testWidgets('a model switches with each tap on its page, also while the server '
      'is asked', (tester) async {
    final asked = AskedSides();
    final rig = await pump(
      tester,
      models: _Models()..switching = asked,
      modelDetails: {'model-1': _writableModel()},
    );
    await rig.open(_model1);
    await pressesWhileAsked(
      tester,
      rig.container,
      pageId: _model1,
      switchRow: _modelRow('active', _model1Key),
      asked: asked,
    );
  });

  for (final another in [false, true]) {
    testWidgets('a refused switch in the list '
        "${another ? "is nothing of the next account's" : 'is told of'}", (
      tester,
    ) async {
      final asked = AskedSides();
      final models = _Models([_writableModel()])
        ..switching = asked
        ..switchError = StateError('refused');
      final rig = await pump(tester, models: models);
      final page = workspaceSectionPageId(WorkspaceSection.models);
      await rig.open(page);
      final row = workspaceRowId('list-active', 'models', 'model-1');
      await rig.change(row);
      if (another) {
        rig.container
            .read(_signedInProvider.notifier)
            .use(_grace);
      }
      asked.answer.complete();
      await rig.settle(Future<void>.value());
      final told = rig
          .rows(page)
          .where((row) => row.title == _l10n.workspaceModelSaveFailed);
      check(told).length.equals(another ? 0 : 1);
    });
  }

  testWidgets('a prompt switches with each tap on its page, also while the '
      'server is asked', (tester) async {
    final asked = AskedSides();
    final rig = await pump(
      tester,
      prompts: _Prompts()..switching = asked,
      promptDetails: {'prompt-1': _prompt()},
    );
    await rig.open(_prompt1);
    await pressesWhileAsked(
      tester,
      rig.container,
      pageId: _prompt1,
      switchRow: _promptRow('active', _prompt1Key),
      asked: asked,
    );
  });
}

final class _Rig {
  _Rig(this.tester, this.container, this.surface, this.export);

  final WidgetTester tester;
  final ProviderContainer container;
  final _Surface surface;
  final _Export export;

  T module<T extends SettingsPageModule>() =>
      container.read(settingsPageModulesProvider).whereType<T>().single;

  SettingsPageModule _owner(String id) => container
      .read(settingsPageModulesProvider)
      .firstWhere((module) => module.ownsPage(id));

  NativeSheetDetailConfig page(String id) =>
      container.read(settingsPagesProvider)[id]!;

  List<NativeSheetItemConfig> rows(String id) {
    final detail = page(id);
    return [...detail.items, for (final s in detail.sections) ...s.items];
  }

  NativeSheetItemConfig? row(String pageId, String rowId) =>
      rows(pageId).where((row) => row.id == rowId).firstOrNull;

  Iterable<String> titles(String pageId) => rows(pageId).map((r) => r.title);

  List<String> get closed => [
    for (final MapEntry(:key, :value)
        in container.read(settingsPagesProvider).closeRequests.entries)
      for (var i = 0; i < value; i++) key,
  ];

  Future<void> open(String id) async {
    if (!container.read(settingsPagesProvider).contains(id)) {
      container.read(settingsPagesProvider.notifier).register([
        buildNativeLoadingDetail(l10n: _l10n, id: id, title: ''),
      ]);
    }
    await settle(_owner(id).hydrate(id, _l10n));
  }

  /// A row change, handed to the modules as the controller does.
  Future<void> change(
    String id, [
    Object? value = true,
    AppLocalizations? l10n,
  ]) => settle(() async {
    for (final module in container.read(settingsPageModulesProvider)) {
      if (await module.handleChange(id, value, l10n ?? _l10n)) return;
    }
  }());

  void leave(String id) => _owner(id).pageLeft(id);

  Future<void> settle(Future<Object?> work) async {
    var done = false;
    unawaited(work.whenComplete(() => done = true));
    for (var round = 0; round < 60 && !done; round++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    for (var round = 0; round < 3; round++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await work;
  }
}

String _modelRow(String field, [String? key, String? extra]) =>
    workspaceRowId('model-$field', key ?? workspaceNewKey, extra);
