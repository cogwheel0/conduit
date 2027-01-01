import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/pages/workspace_knowledge_settings_pages.dart';
import 'package:conduit/features/settings/pages/workspace_page_ids.dart';
import 'package:conduit/features/settings/pages/workspace_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/features/workspace/widgets/workspace_export_controller.dart';
import 'package:conduit/features/workspace/widgets/workspace_access_grants.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/features/workspace/providers/workspace_knowledge_files.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';

part 'workspace_knowledge_settings_pages_fakes.dart';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

const _server = ServerConfig(
  id: 'server-1',
  name: 'Home server',
  url: 'https://owui.example',
);

User _user({String id = 'owner', String role = 'user'}) =>
    User(id: id, username: 'ada', email: 'ada@example.com', role: role);

const _newBase = '$workspaceKnowledgePagePrefix$workspaceNewKey';
final _base1 = workspaceKnowledgePageId('kb-1');
final _key = workspaceEditorKey('kb-1');
final _root = workspaceKnowledgeFolderPageId(_key, '');

WorkspaceKnowledgeSummary _summary({
  String id = 'kb-1',
  bool writeAccess = true,
  bool external = false,
  String userId = 'owner',
  Map<String, dynamic> meta = const {},
  List<WorkspaceAccessGrant> accessGrants = const [],
}) => WorkspaceKnowledgeSummary(
  id: id,
  name: 'Trail Notes',
  description: 'Hiking guides',
  userId: userId,
  writeAccess: writeAccess,
  meta: {if (external) 'source': 'external', ...meta},
  accessGrants: accessGrants,
);

const _folder = WorkspaceKnowledgeDirectory(
  id: 'dir-1',
  knowledgeId: 'kb-1',
  name: 'Maps',
  userId: 'owner',
);

const _file = WorkspaceKnowledgeFile(
  id: 'file-1',
  filename: 'route.txt',
  size: 2048,
);

FileInfo _serverFile(String id, String name) => FileInfo(
  id: id,
  filename: name,
  originalFilename: name,
  size: 12,
  mimeType: 'text/plain',
  createdAt: DateTime.fromMillisecondsSinceEpoch(0),
  updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
);

final class _Rig {
  _Rig(this.tester, this.container, this.surface, this.export);

  final WidgetTester tester;
  final ProviderContainer container;
  final _Surface surface;
  final _Export export;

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

  List<String> titles(String pageId) =>
      rows(pageId).map((r) => r.title).toList();

  List<String> get closed => [
    for (final MapEntry(:key, :value)
        in container.read(settingsPagesProvider).closeRequests.entries)
      for (var i = 0; i < value; i++) key,
  ];

  Future<void> open(String id, [AppLocalizations? l10n]) async {
    if (!container.read(settingsPagesProvider).contains(id)) {
      container.read(settingsPagesProvider.notifier).register([
        buildNativeLoadingDetail(l10n: _l10n, id: id, title: ''),
      ]);
    }
    await settle(_owner(id).hydrate(id, l10n ?? _l10n));
  }

  Future<void> change(String id, [Object? value = true]) => settle(() async {
    for (final module in container.read(settingsPageModulesProvider)) {
      if (await module.handleChange(id, value, _l10n)) return;
    }
  }());

  /// A row change handed to the modules without waiting for it.
  Future<void> send(String id, [Object? value = true]) async {
    for (final module in container.read(settingsPageModulesProvider)) {
      if (await module.handleChange(id, value, _l10n)) return;
    }
  }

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

String _row(String field, [String? key, String? extra]) =>
    workspaceRowId('knowledge-$field', key ?? workspaceNewKey, extra);

String _form(String kind, String target) =>
    workspaceKnowledgeFormPageId(kind, _key, target);

String _formRow(String field, String kind, String target) =>
    _row('form-$field', _key, '$kind|$target');

void main() {
  late ApiService api;

  setUp(() {
    api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
      authToken: 'token-a',
    );
  });

  Future<_Rig> pump(
    WidgetTester tester, {
    _Knowledge? knowledge,
    _Files? files,
    WorkspaceKnowledgeSummary? base,
    User? user,
    bool limits = true,
    WorkspaceCapabilities capabilities = WorkspaceCapabilities.all,
    List<WorkspaceUploadSource> picked = const [],
    List<FileInfo> userFiles = const [],
    Object? Function()? userFilesError,
    Duration? again,
    bool newBaseReadable = true,
    WorkspacePrincipalDirectory? directory,
    bool ownFiles = false,
  }) async {
    late final _Surface surface;
    final export = _Export();
    final container = ProviderContainer(
      retry: (_, _) => again,
      overrides: [
        if (directory != null)
          workspacePrincipalDirectoryProvider.overrideWithValue(directory),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWith(
          (ref) => ref.watch(_signedInProvider) ?? user ?? _user(),
        ),
        apiServiceProvider.overrideWithValue(api),
        authTokenProvider3.overrideWithValue('token-a'),
        activeServerProvider.overrideWith((ref) async => _server),
        knowledgeLimitsSupportedProvider.overrideWithValue(limits),
        workspaceCapabilitiesProvider.overrideWith((ref) async => capabilities),
        workspaceKnowledgeProvider.overrideWith(
          () => knowledge ?? _Knowledge(),
        ),
        workspaceKnowledgeDetailProvider('kb-1').overrideWith(
          (ref) async => WorkspaceKnowledgeDetail(summary: base ?? _summary()),
        ),
        workspaceKnowledgeDetailProvider('kb-new').overrideWith(
          (ref) async => newBaseReadable
              ? WorkspaceKnowledgeDetail(
                  summary: _summary(id: 'kb-new', userId: 'owner'),
                )
              : throw StateError('offline'),
        ),
        if (!ownFiles)
          workspaceKnowledgeFilesProvider('kb-1')
              .overrideWith(() => files ?? _Files()),
        workspaceKnowledgeFilesProvider('kb-new')
            .overrideWith(() => _Files(folders: const [], files: const [])),
        userFilesProvider.overrideWith(
          () => _UserFiles(userFiles, userFilesError),
        ),
        workspaceKnowledgeFilePickerProvider.overrideWithValue(
          () async => picked,
        ),
        settingsSurfaceProvider.overrideWith((ref) => surface = _Surface(ref)),
        workspaceExportControllerProvider.overrideWithValue(export),
      ],
    );
    addTearDown(container.dispose);
    container.read(settingsSurfaceProvider);
    container.listen(workspaceCapabilitiesProvider, (_, _) {});
    container.listen(activeServerProvider, (_, _) {});
    final rig = _Rig(tester, container, surface, export);
    await rig.settle(Future<void>.value());
    return rig;
  }

  group('the Knowledge list', () {
    final list = workspaceSectionPageId(WorkspaceSection.knowledge);

    testWidgets('filters by whose bases and where they come from', (
      tester,
    ) async {
      final knowledge = _Knowledge([_summary()]);
      final rig = await pump(tester, knowledge: knowledge);
      await rig.open(list);

      final view = rig.row(list, workspaceRowId('list-view', 'knowledge'))!;
      check(view.kind).equals(NativeSheetItemKind.segment);
      // The list starts on every base, which the menu names as its first.
      check(view.value).equals('');
      check(view.options.map((option) => option.id))
          .deepEquals(['', 'created', 'shared']);
      // Every base, as the provider's 'all' means, until another is picked.
      check(view.value).equals('');
      final base = rig.row(list, _base1)!;
      check(base.subtitle!).contains(_l10n.workspaceKnowledgeSourceLocal);

      await rig.change(workspaceRowId('list-view', 'knowledge'), 'shared');
      await rig.change(workspaceRowId('list-source', 'knowledge'), 'external');
      check(knowledge.views).deepEquals(['shared']);
      check(knowledge.sources).deepEquals(['external']);
    });

    testWidgets('a base offers Delete from its menu, and nothing to switch '
        'off; a connected one offers neither', (tester) async {
      final knowledge = _Knowledge([
        _summary(),
        _summary(id: 'kb-2', external: true),
      ]);
      final rig = await pump(tester, knowledge: knowledge);
      await rig.open(list);

      check(rig.row(list, _base1)!.rowActions.map((action) => action.id))
          .deepEquals([workspaceRowId('list-delete', 'knowledge', 'kb-1')]);
      check(rig.row(list, workspaceKnowledgePageId('kb-2'))!.rowActions)
          .isEmpty();

      await rig.change(workspaceRowId('list-delete', 'knowledge', 'kb-1'));
      check(knowledge.deleted).deepEquals(['kb-1']);
    });
  });

  group("a base's editor", () {
    testWidgets('makes a base, then stays as its page with its files', (
      tester,
    ) async {
      final knowledge = _Knowledge();
      final rig = await pump(tester, knowledge: knowledge);
      await rig.open(_newBase);
      check(rig.page(_newBase).confirmActionLabel)
          .equals(_l10n.workspaceCreate);
      check(rig.titles(_newBase))
          .not((it) => it.contains(_l10n.workspaceKnowledgeFilesTitle));

      await rig.change(_row('name'), 'Trail Notes');
      await rig.change(_row('description'), 'Hiking guides');
      await rig.change(_row('save'));

      check(knowledge.created.single.name).equals('Trail Notes');
      check(knowledge.created.single.description).equals('Hiking guides');
      check(rig.closed).isEmpty();
      check(rig.titles(_newBase)).contains(_l10n.workspaceKnowledgeFilesTitle);
      check(rig.page(_newBase).announcement)
          .equals(_l10n.workspaceKnowledgeSaved);
      // Read again, the new base is one its maker may change.
      check(rig.row(_newBase, _row('name'))!.kind)
          .equals(NativeSheetItemKind.textField);
    });

    testWidgets('a new base that cannot be read again is still its '
        "maker's to change", (tester) async {
      final rig = await pump(tester, newBaseReadable: false);
      await rig.open(_newBase);

      await rig.change(_row('name'), 'Trail Notes');
      await rig.change(_row('save'));

      check(rig.row(_newBase, _row('name'))!.kind)
          .equals(NativeSheetItemKind.textField);
      check(rig.page(_newBase).confirmActionId).isNotNull();
    });

    testWidgets('saves nothing without a name', (tester) async {
      final knowledge = _Knowledge();
      final rig = await pump(tester, knowledge: knowledge);
      await rig.open(_newBase);

      await rig.change(_row('save'));

      check(knowledge.created).isEmpty();
      check(rig.page(_newBase).announcement)
          .equals(_l10n.workspaceKnowledgeNameRequired);
    });

    group('its file limits', () {
      testWidgets('a new base is made with the limits typed', (tester) async {
        final knowledge = _Knowledge();
        final rig = await pump(tester, knowledge: knowledge);
        await rig.open(_newBase);

        await rig.change(_row('name'), 'Trail Notes');
        await rig.change(_row('max-count'), '25');
        await rig.change(_row('save'));

        check(knowledge.created.single.limits)
            .equals((maxFileCount: 25, maxFileSize: null));
      });

      testWidgets('a limit that is not a whole number above zero is refused', (
        tester,
      ) async {
        final knowledge = _Knowledge();
        final rig = await pump(tester, knowledge: knowledge);
        await rig.open(_newBase);

        await rig.change(_row('name'), 'Trail Notes');
        await rig.change(_row('max-size'), '0');
        await rig.change(_row('save'));

        check(knowledge.created).isEmpty();
        check(rig.page(_newBase).announcement)
            .equals(_l10n.workspaceKnowledgeLimitInvalid);
      });

      testWidgets("the owner edits the base's limits, then goes back", (
        tester,
      ) async {
        final knowledge = _Knowledge();
        final rig = await pump(
          tester,
          knowledge: knowledge,
          base: _summary(meta: {'max_file_count': 10}),
        );
        await rig.open(_base1);
        check(rig.row(_base1, _row('max-count', _key))!.value).equals('10');

        await rig.change(_row('max-count', _key), '');
        await rig.change(_row('max-size', _key), '50');
        await rig.change(_row('save', _key));

        check(knowledge.updated.single.limits)
            .equals((maxFileCount: null, maxFileSize: 50));
        check(rig.closed).deepEquals([_base1]);
      });

      testWidgets('only the owner or an admin, on a server that has them, '
          'sees them', (tester) async {
        final someone = await pump(tester, user: _user(id: 'someone-else'));
        await someone.open(_base1);
        check(someone.row(_base1, _row('max-count', _key))).isNull();

        final admin = await pump(
          tester,
          user: _user(id: 'someone-else', role: 'admin'),
        );
        await admin.open(_base1);
        check(admin.row(_base1, _row('max-count', _key))).isNotNull();

        final older = await pump(tester, limits: false);
        await older.open(_base1);
        check(older.row(_base1, _row('max-count', _key))).isNull();
      });
    });

    testWidgets('resets and deletes the base once agreed', (tester) async {
      final knowledge = _Knowledge();
      final rig = await pump(tester, knowledge: knowledge);
      await rig.open(_base1);
      final reset = rig.row(_base1, _row('reset', _key))!;
      check(reset.confirmMessage)
          .equals(_l10n.workspaceKnowledgeResetConfirmMessage('Trail Notes'));

      await rig.change(_row('reset', _key));
      check(knowledge.resetIds).deepEquals(['kb-1']);
      check(rig.page(_base1).announcement)
          .equals(_l10n.workspaceKnowledgeResetDone);

      await rig.change(_row('delete', _key));
      check(knowledge.deleted).deepEquals(['kb-1']);
      check(rig.closed).deepEquals([_base1]);
    });

    testWidgets('exports the base through the share sheet', (tester) async {
      final rig = await pump(tester);
      await rig.open(_base1);

      await rig.change(_row('export', _key));

      // A ZIP, as Open WebUI exports a base.
      check(rig.export.shared).deepEquals(['Trail Notes.zip']);
    });

    testWidgets("an editor kept from another account is not shown to the "
        'next', (tester) async {
      final rig = await pump(tester);
      await rig.open(_base1);
      await rig.change(_row('name', _key), 'Private Trail');

      rig.container
          .read(_signedInProvider.notifier)
          .use(
            const User(
              id: 'user-2',
              username: 'grace',
              email: 'grace@example.com',
              role: 'user',
            ),
          );
      await rig.open(_base1);

      check(rig.row(_base1, _row('name', _key))?.value)
          .not((it) => it.equals('Private Trail'));
    });

    group('its access', () {
      final access = workspaceAccessPageId(WorkspaceSection.knowledge, _key);
      final everyone = workspaceRowId(
        'access-general',
        '${WorkspaceSection.knowledge.name}|$_key',
      );
      final done = workspaceRowId(
        'access-done',
        '${WorkspaceSection.knowledge.name}|$_key',
      );
      const grace = User(
        id: 'user-2',
        username: 'grace',
        email: 'grace@example.com',
        role: 'user',
      );

      testWidgets('described again while the groups load, it loads them once '
          'and shows them in the language then', (tester) async {
        final german = lookupAppLocalizations(const Locale('de'));
        final asked = <Completer<List<WorkspacePrincipalPreview>>>[];
        final rig = await pump(
          tester,
          directory: WorkspacePrincipalDirectory(
            searchUsers: (_) async => const [],
            loadGroups: () {
              asked.add(Completer());
              return asked.last.future;
            },
          ),
        );
        final add = workspaceAccessAddPageId(
          WorkspaceSection.knowledge,
          _key,
          groups: true,
        );
        await rig.open(_base1);
        await rig.open(access);
        await rig.open(add);
        await rig.open(add, german);
        check(asked).length.equals(1);

        asked.single.complete(const []);
        await rig.settle(Future<void>.value());
        check(rig.page(add).title).equals(german.workspaceAccessAddGroups);
      });

      testWidgets('stays on the list the server saved when it kept less '
          'than was sent', (tester) async {
        // The server drops what the account may not give: here, Everyone.
        final knowledge = _Knowledge()
          ..keepAccess = (grants) => [
            for (final grant in grants)
              if (grant.principalId != '*') grant,
          ];
        final rig = await pump(tester, knowledge: knowledge);
        await rig.open(_base1);
        await rig.open(access);

        await rig.change(everyone, 'server');
        await rig.change(done);

        check(knowledge.accessSaves.single.map((g) => g.principalId))
            .contains('*');
        check(rig.closed).not((it) => it.contains(access));
        check(rig.page(access).announcement)
            .equals(_l10n.resourceSharingFiltered);
        check(rig.row(access, everyone)!.value).equals('restricted');
      });

      testWidgets('is not saved once another account signed in', (
        tester,
      ) async {
        final knowledge = _Knowledge();
        final rig = await pump(tester, knowledge: knowledge);
        await rig.open(_base1);
        await rig.open(access);
        await rig.change(everyone, 'server');

        rig.container.read(_signedInProvider.notifier).use(grace);
        await rig.change(done);

        // A list opened for an account since gone is neither sent nor drawn
        // again, nor closed as if it were saved.
        check(knowledge.accessSaves).isEmpty();
        check(rig.closed).not((it) => it.contains(access));
        check(rig.page(access).announcement).isNull();
      });

      testWidgets("is not drawn again with another account's grants", (
        tester,
      ) async {
        final rig = await pump(tester);
        await rig.open(_base1);
        await rig.open(access);
        await rig.change(everyone, 'server');

        rig.container.read(_signedInProvider.notifier).use(grace);
        await rig.open(access);

        check(rig.closed).deepEquals([access]);
      });

      testWidgets("opens for the next account without the last one's draft", (
        tester,
      ) async {
        final rig = await pump(tester);
        await rig.open(_base1);
        await rig.open(access);
        await rig.change(everyone, 'server');
        check(rig.page(access).edited).isTrue();

        rig.container.read(_signedInProvider.notifier).use(grace);
        await rig.open(_base1);
        await rig.open(access);

        check(rig.page(access).edited).isFalse();
      });
    });

    testWidgets('a connected base reads without fields or file changes', (
      tester,
    ) async {
      final rig = await pump(tester, base: _summary(external: true));
      await rig.open(_base1);

      check(rig.page(_base1).confirmActionId).isNull();
      check(rig.row(_base1, _row('name', _key))!.kind)
          .equals(NativeSheetItemKind.readOnlyText);
      check(rig.row(_base1, _row('delete', _key))).isNull();

      await rig.open(_root);
      check(rig.row(_root, _row('upload', _key, ''))).isNull();
      check(rig.row(_root, '$_root-file-file-1')!.rowActions).isEmpty();
    });

    testWidgets('a save that lands after the editor was left changes '
        'nothing', (tester) async {
      final knowledge = _Knowledge()..saveGate = Completer<void>();
      final rig = await pump(tester, knowledge: knowledge);
      await rig.open(_newBase);
      await rig.change(_row('name'), 'Trail Notes');
      final saving = rig.send(_row('save'));
      await rig.settle(Future<void>.value());

      rig.leave(_newBase);
      knowledge.saveGate!.complete();
      await rig.settle(saving);

      check(knowledge.created).length.equals(1);
      check(rig.titles(_newBase))
          .not((it) => it.contains(_l10n.workspaceKnowledgeFilesTitle));
    });
  });

  group("a base's files", () {
    Future<_Rig> files(
      WidgetTester tester, {
      _Files? browser,
      User? user,
      List<WorkspaceUploadSource> picked = const [],
      List<FileInfo> userFiles = const [],
    }) async {
      final rig = await pump(
        tester,
        files: browser,
        user: user,
        picked: picked,
        userFiles: userFiles,
      );
      await rig.open(_base1);
      await rig.open(_root);
      return rig;
    }

    testWidgets('list the folders, each a page of its own, and the files', (
      tester,
    ) async {
      final browser = _Files(
        inside: const {
          'dir-1': [WorkspaceKnowledgeFile(id: 'file-2', filename: 'peak.txt')],
        },
      );
      final rig = await files(tester, browser: browser);

      check(rig.titles(_root)).deepEquals([
        'Maps',
        'route.txt',
        _l10n.workspaceKnowledgeUploadFiles,
        _l10n.workspaceKnowledgeAttachExisting,
        _l10n.workspaceKnowledgeAddText,
        _l10n.workspaceKnowledgeNewFolder,
      ]);
      check(rig.row(_root, '$_root-file-file-1')!.subtitle).equals('2.0 KB');

      // Every page its rows open is known, with a title, which the native
      // sheet needs to open it.
      for (final kind in [
        WorkspaceKnowledgeForms.attach,
        WorkspaceKnowledgeForms.text,
        WorkspaceKnowledgeForms.folder,
      ]) {
        check(rig.container.read(settingsPagesProvider)[_form(kind, '')])
            .isNotNull()
            .has((page) => page.title, 'title')
            .isNotEmpty();
      }

      final maps = workspaceKnowledgeFolderPageId(_key, 'dir-1');
      await rig.open(maps);
      check(browser.opened).deepEquals(['dir-1']);
      check(rig.page(maps).title).equals('Maps');
      check(rig.titles(maps)).contains('peak.txt');
    });

    testWidgets('an empty folder says so', (tester) async {
      final rig = await files(
        tester,
        browser: _Files(folders: const [], files: const []),
      );

      check(rig.titles(_root).first).equals(_l10n.workspaceKnowledgeFilesEmpty);
    });

    testWidgets('uploads the files picked, and says why the base refused', (
      tester,
    ) async {
      final browser = _Files();
      final picked = <WorkspaceUploadSource>[
        (name: 'one.txt', size: 3, read: () async => [1, 2, 3]),
        (name: 'two.txt', size: 2, read: () async => [4, 5]),
      ];
      final rig = await files(tester, browser: browser, picked: picked);

      await rig.change(_row('upload', _key, ''));
      check(browser.uploaded).deepEquals([
        ['one.txt', 'two.txt'],
      ]);

      browser.failure = const KnowledgeUploadRefused(
        'Too many files.',
        said: (name: 'Harbour', words: 'Too many files.'),
      );
      await rig.change(_row('upload', _key, ''));
      final notice = rig.row(_root, '$_root-notice')!;
      check(notice.title).equals(
        '${_l10n.workspaceKnowledgeUploadFailed}\n'
        'Harbour says: "Too many files."',
      );
      check(notice.sfSymbol).equals('exclamationmark.triangle');

      browser.failure = _sentOnToHttps();
      await rig.change(_row('upload', _key, ''));
      check(rig.row(_root, '$_root-notice')!.title)
          .equals(_l10n.serverTakesFilesHttpsOnly);
    });

    testWidgets('the owner may also delete a file it removes; another may '
        'not', (tester) async {
      final browser = _Files();
      final rig = await files(tester, browser: browser);
      rig.surface.answer = 'delete';

      await rig.change(_row('detach', _key, 'file-1'));

      check(rig.surface.asked.single)
          .deepEquals(['cancel', 'detach', 'delete']);
      check(browser.detached).deepEquals([('file-1', true)]);

      final other = _Files();
      final shared = await files(
        tester,
        browser: other,
        user: _user(id: 'someone-else'),
      );
      shared.surface.answer = 'detach';
      await shared.change(_row('detach', _key, 'file-1'));
      check(shared.surface.asked.single).deepEquals(['cancel', 'detach']);
      check(other.detached).deepEquals([('file-1', false)]);
    });

    testWidgets('a folder is made from its form, which then closes', (
      tester,
    ) async {
      final browser = _Files();
      final rig = await files(tester, browser: browser);
      final form = _form(WorkspaceKnowledgeForms.folder, '');
      await rig.open(form);

      await rig.change(_formRow('done', WorkspaceKnowledgeForms.folder, ''));
      check(browser.made).isEmpty();
      check(rig.page(form).announcement)
          .equals(_l10n.workspaceKnowledgeNameRequired);

      await rig.change(
        _formRow('name', WorkspaceKnowledgeForms.folder, ''),
        'Summits',
      );
      check(rig.page(form).edited).isTrue();
      await rig.change(_formRow('done', WorkspaceKnowledgeForms.folder, ''));
      check(browser.made).deepEquals(['Summits']);
      check(rig.closed).deepEquals([form]);
    });

    testWidgets('a folder that cannot be made keeps its form with why', (
      tester,
    ) async {
      final browser = _Files()..failure = StateError('refused');
      final rig = await files(tester, browser: browser);
      final form = _form(WorkspaceKnowledgeForms.folder, '');
      await rig.open(form);

      await rig.change(
        _formRow('name', WorkspaceKnowledgeForms.folder, ''),
        'Summits',
      );
      await rig.change(_formRow('done', WorkspaceKnowledgeForms.folder, ''));

      check(rig.closed).isEmpty();
      check(rig.page(form).announcement)
          .equals(_l10n.workspaceKnowledgeFolderCreateFailed);
    });

    testWidgets('a file is renamed from a form that starts from its name', (
      tester,
    ) async {
      final browser = _Files();
      final rig = await files(tester, browser: browser);
      final form = _form(WorkspaceKnowledgeForms.renameFile, 'file-1');
      // The file's menu opens the form.
      check(rig.row(_root, '$_root-file-file-1')!.rowActions.map((a) => a.id))
          .contains(form);
      await rig.open(form);
      final name = _formRow(
        'name',
        WorkspaceKnowledgeForms.renameFile,
        'file-1',
      );
      check(rig.row(form, name)!.value).equals('route.txt');
      // Untouched, the name it opened with is no change to ask about.
      check(rig.page(form).edited).isFalse();

      // Typed into, it keeps the text through the folder drawn again.
      await rig.change(name, 'trail.txt');
      await rig.open(_root);
      check(rig.row(form, name)!.value).equals('trail.txt');

      await rig.change(name, 'trail.txt');
      await rig.change(
        _formRow('done', WorkspaceKnowledgeForms.renameFile, 'file-1'),
      );

      check(browser.renamed).deepEquals([('file-1', 'trail.txt')]);
    });

    testWidgets('a connected base pages through its files too', (tester) async {
      final browser = _Files(more: true);
      final rig = await pump(
        tester,
        base: _summary(external: true),
        files: browser,
      );
      await rig.open(_base1);
      await rig.open(_root);

      await rig.change(_row('files-more', _key, ''));

      check(browser.loadedMore).equals(1);

      // It sent no file.
      browser.moreFailure = _sentOnToHttps();
      await rig.change(_row('files-more', _key, ''));
      check(rig.row(_root, '$_root-notice')!.title)
          .equals(_l10n.workspaceKnowledgeFilesLoadFailed);
    });

    testWidgets('Retry reads a folder that failed once', (tester) async {
      final browser = _Files()..buildError = StateError('offline');
      final rig = await files(tester, browser: browser);
      check(rig.row(_root, _row('files-retry', _key, ''))).isNotNull();

      browser.buildError = null;
      await rig.change(_row('files-retry', _key, ''), true);

      check(rig.row(_root, '$_root-file-file-1')).isNotNull();
    });

    testWidgets('a file moves to the folder picked', (tester) async {
      final browser = _Files();
      final rig = await files(tester, browser: browser);
      final form = _form(WorkspaceKnowledgeForms.move, 'file-1');
      await rig.open(form);

      check(rig.titles(form))
          .deepEquals([_l10n.workspaceKnowledgeMoveRoot, 'Maps']);
      await rig.change(_row('move-to', _key, 'file-1|dir-1'));

      check(browser.moved).deepEquals([('file-1', 'dir-1')]);
      check(rig.closed).deepEquals([form]);
    });

    testWidgets('a rename or a move closes its form with the press, and the '
        'folder says where it was refused', (tester) async {
      final rename = WorkspaceKnowledgeForms.renameFile;
      final renameFolder = WorkspaceKnowledgeForms.renameFolder;
      for (final (kind, target, press, said) in [
        (
          rename,
          'file-1',
          _formRow('done', rename, 'file-1'),
          _l10n.workspaceKnowledgeFileRenameFailed,
        ),
        (
          renameFolder,
          'dir-1',
          _formRow('done', renameFolder, 'dir-1'),
          _l10n.workspaceKnowledgeFolderRenameFailed,
        ),
        (
          WorkspaceKnowledgeForms.move,
          'file-1',
          _row('move-to', _key, 'file-1|dir-1'),
          _l10n.workspaceKnowledgeFileMoveFailed,
        ),
      ]) {
        final browser = _Files()
          ..failure = StateError('refused')
          ..answer = Completer<void>();
        final rig = await files(tester, browser: browser);
        final form = _form(kind, target);
        await rig.open(form);

        final sent = rig.send(press);
        await tester.pump(const Duration(milliseconds: 10));
        check(browser.renamed.length + browser.moved.length).equals(1);
        check(rig.closed).deepEquals([form]);
        check(rig.row(_root, '$_root-notice')).isNull();

        browser.answer!.complete();
        await rig.settle(sent);
        check(rig.row(_root, '$_root-notice')!.title).equals(said);
      }
    });

    testWidgets('back from a form, the files stand while they are read again', (
      tester,
    ) async {
      final server = _FilesServer();
      api.dio
        ..interceptors.clear()
        ..httpClientAdapter = server;
      final rig = await pump(tester, ownFiles: true);
      await rig.open(_base1);
      server.list = Completer<void>();
      final opened = rig._owner(_root).hydrate(_root, _l10n);
      await tester.pump(const Duration(milliseconds: 10));
      // Nothing is known of them yet.
      check(rig.row(_root, '$_root-loading')).isNotNull();
      server.list!.complete();
      await rig.settle(opened);
      check(rig.titles(_root)).contains('route.txt');

      final rename = WorkspaceKnowledgeForms.renameFile;
      await rig.open(_form(rename, 'file-1'));
      await rig.change(_formRow('name', rename, 'file-1'), 'trail.txt');
      server
        ..list = Completer<void>()
        ..rename = Completer<void>();
      final saved = rig.send(_formRow('done', rename, 'file-1'));
      await tester.pump(const Duration(milliseconds: 10));
      final back = rig._owner(_root).hydrate(_root, _l10n);
      await tester.pump(const Duration(milliseconds: 10));
      check(rig.titles(_root)).contains('trail.txt');
      check(rig.row(_root, '$_root-loading')).isNull();

      server.rename!.complete();
      server.list!.complete();
      await rig.settle(Future.wait([saved, back]));
      check(rig.titles(_root)).contains('trail.txt');
      check(rig.row(_root, '$_root-notice')).isNull();
    });

    testWidgets('files that cannot be read again stay, with Retry below', (
      tester,
    ) async {
      final server = _FilesServer();
      api.dio
        ..interceptors.clear()
        ..httpClientAdapter = server;
      final rig = await pump(tester, ownFiles: true);
      await rig.open(_base1);
      await rig.open(_root);
      final retry = _row('files-retry', _key, '');
      check(rig.row(_root, retry)).isNull();

      server.away = true;
      await rig.open(_root);
      check(rig.titles(_root).take(2))
          .deepEquals(['route.txt', _l10n.workspaceKnowledgeFilesLoadFailed]);
      check(rig.row(_root, retry)).isNotNull();

      // Nothing is known of another folder.
      final maps = workspaceKnowledgeFolderPageId(_key, 'dir-1');
      await rig.open(maps);
      check(rig.titles(maps))
          .deepEquals([_l10n.workspaceKnowledgeFilesLoadFailed]);

      await rig.open(_root);
      server
        ..away = false
        ..name = 'trail.txt';
      await rig.change(retry);
      check(rig.titles(_root)).contains('trail.txt');
      check(rig.row(_root, retry)).isNull();
    });

    testWidgets("adds a text file, and attaches one of the account's", (
      tester,
    ) async {
      final browser = _Files();
      final rig = await files(
        tester,
        browser: browser,
        userFiles: [_serverFile('srv-1', 'gear.md')],
      );
      final text = _form(WorkspaceKnowledgeForms.text, '');
      await rig.open(text);
      await rig.change(
        _formRow('name', WorkspaceKnowledgeForms.text, ''),
        'notes.txt',
      );
      await rig.change(
        _formRow('content', WorkspaceKnowledgeForms.text, ''),
        'Bring water.',
      );
      final done = _formRow('done', WorkspaceKnowledgeForms.text, '');
      browser.failure = _sentOnToHttps();
      await rig.change(done);
      check(rig.page(text).announcement)
          .equals(_l10n.serverTakesFilesHttpsOnly);
      browser.failure = null;
      await rig.change(done);
      check(browser.texts).deepEquals([('notes.txt', 'Bring water.')]);

      final attach = _form(WorkspaceKnowledgeForms.attach, '');
      await rig.open(attach);
      check(rig.titles(attach)).deepEquals(['gear.md']);
      await rig.change(_row('attach-pick', _key, '|srv-1'));
      check(browser.attached).deepEquals(['srv-1']);
      check(rig.closed).deepEquals([text, attach]);
    });

    testWidgets('a folder that cannot be read offers Retry, not the last '
        "folder's files", (tester) async {
      final browser = _Files()..openError = StateError('offline');
      final rig = await files(tester, browser: browser);
      final maps = workspaceKnowledgeFolderPageId(_key, 'dir-1');

      await rig.open(maps);

      check(rig.row(maps, _row('files-retry', _key, 'dir-1'))).isNotNull();
      check(rig.row(maps, '$maps-file-file-1')).isNull();
    });

    testWidgets("another account's Attach form shows none of the last one's "
        'files', (tester) async {
      final rig = await files(
        tester,
        userFiles: [_serverFile('srv-1', 'gear.md')],
      );
      final attach = _form(WorkspaceKnowledgeForms.attach, '');
      await rig.open(attach);
      check(rig.titles(attach)).deepEquals(['gear.md']);
      rig.leave(attach);

      rig.container
          .read(_signedInProvider.notifier)
          .use(
            const User(
              id: 'user-2',
              username: 'grace',
              email: 'grace@example.com',
              role: 'user',
            ),
          );
      await rig.open(attach);

      // Its editor was the last account's: the form closes, undrawn.
      check(rig.closed).deepEquals([attach]);
    });

    testWidgets("a folder kept from another account's editor closes", (
      tester,
    ) async {
      final rig = await files(tester);

      rig.container
          .read(_signedInProvider.notifier)
          .use(
            const User(
              id: 'user-2',
              username: 'grace',
              email: 'grace@example.com',
              role: 'user',
            ),
          );
      await rig.open(_root);

      check(rig.closed).deepEquals([_root]);
    });

    testWidgets("a row of another account's editor reads and sends nothing", (
      tester,
    ) async {
      final browser = _Files(more: true);
      final rig = await files(tester, browser: browser);

      rig.container
          .read(_signedInProvider.notifier)
          .use(
            const User(
              id: 'user-2',
              username: 'grace',
              email: 'grace@example.com',
              role: 'user',
            ),
          );
      await rig.change(_row('files-more', _key, ''));
      await rig.change(_row('reindex', _key, 'file-1'));

      check(browser.loadedMore).equals(0);
      check(browser.reindexed).isEmpty();
    });

    testWidgets("another account signing in closes the last one's folder "
        'pages rather than drawing them again', (tester) async {
      final rig = await files(tester, browser: _Files());
      // Settings keeps its pages' modules followed while it is open.
      final modules = rig.container.listen(
        settingsPageModulesProvider,
        (_, _) {},
      );
      addTearDown(modules.close);

      rig.container
          .read(_signedInProvider.notifier)
          .use(
            const User(
              id: 'user-2',
              username: 'grace',
              email: 'grace@example.com',
              role: 'user',
            ),
          );
      // The base's files are read again for the account signed in now.
      rig.container.invalidate(workspaceKnowledgeFilesProvider('kb-1'));
      await rig.settle(Future<void>.value());

      check(rig.closed).contains(_root);
    });

    testWidgets('back from a folder, the one below is read again, and what '
        'is made goes there', (tester) async {
      // As on Settings's own pages, which do not say they appeared again.
      final browser = _Files();
      final rig = await files(tester, browser: browser);
      final maps = workspaceKnowledgeFolderPageId(_key, 'dir-1');
      await rig.open(maps);
      check(browser.opened).deepEquals(['dir-1']);

      rig.leave(maps);
      await rig.settle(Future<void>.value());

      check(browser.opened).deepEquals(['dir-1', '']);
      check(rig.row(_root, '$_root-file-file-1')).isNotNull();
      final form = _form(WorkspaceKnowledgeForms.folder, '');
      await rig.open(form);
      await rig.change(
        _formRow('name', WorkspaceKnowledgeForms.folder, ''),
        'Summits',
      );
      await rig.change(_formRow('done', WorkspaceKnowledgeForms.folder, ''));
      check(browser.madeIn).deepEquals(['']);
    });

    testWidgets('an Attach read that fails shows Retry at once, not its last '
        'answer, and Retry reads again', (tester) async {
      Object? failure;
      var reads = 0;
      final rig = await pump(
        tester,
        userFiles: [_serverFile('srv-1', 'gear.md')],
        userFilesError: () {
          reads++;
          return failure;
        },
        again: const Duration(minutes: 1),
      );
      await rig.open(_base1);
      await rig.open(_root);
      final attach = _form(WorkspaceKnowledgeForms.attach, '');
      final retry = _row(
        'attach-retry',
        _key,
        '${WorkspaceKnowledgeForms.attach}|',
      );
      await rig.open(attach);
      check(rig.titles(attach)).deepEquals(['gear.md']);

      // Read again, as after files change elsewhere, and it fails.
      failure = StateError('offline');
      rig.container.invalidate(userFilesProvider);
      await rig.change(retry);
      check(rig.row(attach, retry)).isNotNull();
      check(rig.titles(attach)).not((it) => it.contains('gear.md'));

      failure = null;
      reads = 0;
      await rig.change(retry);
      check(rig.titles(attach)).deepEquals(['gear.md']);
      check(reads).equals(1);
    });

    testWidgets('a form left keeps nothing typed into it', (tester) async {
      final rig = await files(tester);
      final form = _form(WorkspaceKnowledgeForms.folder, '');
      await rig.open(form);
      final name = _formRow('name', WorkspaceKnowledgeForms.folder, '');
      await rig.change(name, 'Summits');

      rig.leave(form);
      await rig.open(form);

      check(rig.row(form, name)!.value).equals('');
    });
  });
}

DioException _sentOnToHttps() {
  final options = RequestOptions(path: 'http://chat.example/api/v1/files/');
  return DioException.badResponse(
    statusCode: 301,
    requestOptions: options,
    response: Response<void>(
      requestOptions: options,
      statusCode: 301,
      headers: Headers.fromMap({
        'location': ['https://chat.example/api/v1/files/'],
      }),
    ),
  );
}
