part of 'workspace_settings_pages_test.dart';

/// [version] on its page in [history] is made live, which [prompts] refuses.
Future<void> _refusedLive(
  WidgetTester tester,
  _Rig rig,
  _Prompts prompts,
  String history,
  String version,
) async {
  bool live([String? page]) => rig
      .row(history, page ?? version)!
      .subtitle!
      .startsWith(_l10n.workspacePromptHistoryLive);
  final answer = prompts.versionGate = Completer<void>();
  final pressed = rig
      .module<WorkspacePromptSettingsPages>()
      .handleChange(
        _promptRow('version-live', _prompt1Key, 'v1'),
        true,
        _l10n,
      );
  await tester.pump(const Duration(milliseconds: 20));
  final before = workspacePromptVersionPageId(_prompt1Key, 'v2');
  check((live(), live(before))).equals((true, false));
  answer.complete();
  await rig.settle(pressed);

  check((live(), live(before))).equals((false, true));
  check(rig.page(version).announcement)
      .equals(_l10n.workspacePromptSaveFailed);
  check(rig.titles(version)).contains(_l10n.workspacePromptSaveFailed);
}
