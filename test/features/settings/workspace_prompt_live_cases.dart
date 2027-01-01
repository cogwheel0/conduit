part of 'workspace_settings_pages_test.dart';

/// [version] on its page in [history] is made live, which [prompts] refuses.
Future<void> _refusedLive(
  WidgetTester tester,
  _Rig rig,
  _Prompts prompts,
  String history,
  String version,
) async {
  bool live() => rig
      .row(history, version)!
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
  check(live()).isTrue();
  answer.complete();
  await rig.settle(pressed);

  check(live()).isFalse();
  check(rig.page(version).announcement)
      .equals(_l10n.workspacePromptSaveFailed);
  check(rig.titles(version)).contains(_l10n.workspacePromptSaveFailed);
}
