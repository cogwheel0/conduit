/// Settings › Chats › Tool Sign-Ins: the tools of the Open WebUI server the
/// user signed in to themselves, and the way out of each.
library;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';

import 'models/settings_page.dart';
import 'settings_page_parts.dart';

const settingsToolSignInsPageId = 'tool-sign-ins';

const _signOutPrefix = 'tool-sign-out:';

/// Where a Sign Out tapped on this visit stands.
enum ToolSignOutState { pending, failed }

/// The sign-outs of this visit, by tool id.
final toolSignOutsProvider =
    NotifierProvider<ToolSignOuts, Map<String, ToolSignOutState>>(
      ToolSignOuts.new,
    );

final class ToolSignOuts extends Notifier<Map<String, ToolSignOutState>> {
  @override
  Map<String, ToolSignOutState> build() {
    ref
      ..watch(settingsPageOpensProvider(settingsToolSignInsPageId))
      ..watch(openWebUiAuthSessionEpochProvider);
    return const {};
  }

  void set(String toolId, ToolSignOutState? to) => state = {
    for (final entry in state.entries)
      if (entry.key != toolId) entry.key: entry.value,
    toolId: ?to,
  };
}

SettingsPage buildToolSignInsPage(
  CoreStrings strings, {
  required SettingsLoad load,
  required List<Tool> tools,
  Map<String, ToolSignOutState> signOuts = const {},
}) {
  final signedIn = [
    for (final tool in tools)
      if (tool.signedIn) tool,
  ];
  if (load != SettingsLoad.ready || signedIn.isEmpty) {
    return settingsListPage(
      id: settingsToolSignInsPageId,
      title: strings.toolSignInsTitle,
      rows: [
        switch (load) {
          SettingsLoad.loading => settingsLoadingRow(
            strings,
            settingsToolSignInsPageId,
          ),
          SettingsLoad.failed => settingsErrorRow(
            settingsToolSignInsPageId,
            strings.unableToLoadOpenWebuiSettings,
          ),
          SettingsLoad.ready => SettingsRow(
            id: '$settingsToolSignInsPageId-none',
            title: strings.toolSignInsNone,
            symbol: SettingsSymbol.infoCircle,
            kind: SettingsRowKind.info,
          ),
        },
      ],
    );
  }
  return SettingsPage(
    id: settingsToolSignInsPageId,
    title: strings.toolSignInsTitle,
    sections: [
      for (final tool in signedIn)
        SettingsSection(
          title: tool.name,
          footer: signOuts[tool.id] == ToolSignOutState.failed
              ? strings.toolSignOutFailed
              : null,
          rows: [
            SettingsRow(
              id: '$_signOutPrefix${tool.id}',
              title: strings.signOut,
              symbol: SettingsSymbol.rectanglePortraitAndArrowRight,
              destructive: true,
              showsDisclosure: false,
              pending: signOuts[tool.id] == ToolSignOutState.pending,
              disabled: signOuts[tool.id] == ToolSignOutState.pending,
              confirmMessage: strings.toolSignOutConfirm(tool.name),
            ),
          ],
        ),
    ],
  );
}

/// The page of [pageId], read from the providers; null for any other page.
SettingsPage? toolSignInsSettingsPage(
  Ref ref,
  String pageId,
  CoreStrings strings,
) {
  if (pageId != settingsToolSignInsPageId) return null;
  final tools = ref.watch(toolsListProvider);
  return buildToolSignInsPage(
    strings,
    load: settingsLoadOf(tools),
    tools: tools.value ?? const <Tool>[],
    signOuts: ref.watch(toolSignOutsProvider),
  );
}

Future<void> actOnToolSignInsSettingsPage(Ref ref, String rowId) async {
  if (!rowId.startsWith(_signOutPrefix)) return;
  final toolId = rowId.substring(_signOutPrefix.length);
  final tools = ref.read(toolsListProvider).value ?? const <Tool>[];
  if (!tools.any((tool) => tool.id == toolId && tool.signedIn)) return;
  final signOuts = ref.read(toolSignOutsProvider.notifier)
    ..set(toolId, ToolSignOutState.pending);
  ToolSignOutState? outcome = ToolSignOutState.failed;
  try {
    await ref.read(toolSignInProvider.notifier).signOut(toolId);
    outcome = null;
  } finally {
    if (ref.mounted) signOuts.set(toolId, outcome);
  }
}
