part of 'personal_connection_settings_pages.dart';

/// What the list of personal connections shows.
@immutable
@visibleForTesting
final class PersonalConnectionsListState {
  const PersonalConnectionsListState({
    required this.advanced,
    this.block,
    this.snapshot,
    this.loading = false,
    this.failed = false,
    this.accounts,
    this.cleared = const [],
    this.pending = const {},
    this.leaving = const {},
    this.notice,
  });

  final bool advanced;
  final PersonalConnectionsBlock? block;
  final PersonalConnectionsSnapshot? snapshot;
  final bool loading;
  final bool failed;
  final List<OpenWebUiAccountEntry>? accounts;

  /// Selections in chat cleared since a server they named went away.
  final List<String> cleared;

  /// Switches moved from a row's menu and not yet answered, by editor key,
  /// with the state each was moved to.
  final Map<String, bool> pending;

  /// Being deleted, by what each was called then: one can be called by its place in the
  /// list, which another that is deleted changes.
  final Set<PersonalConnectionRef> leaving;
  final String? notice;
}

/// The account's personal tool servers and terminals: each opening its
/// editor, turned on or off from its menu, and a row adding one of each.
@visibleForTesting
NativeSheetDetailConfig buildPersonalConnectionsPage(
  AppLocalizations l10n,
  PersonalConnectionsListState state,
) {
  const pageId = personalConnectionsPageId;
  const key = personalConnectionsListKey;
  final block = state.block;
  final moved = block == PersonalConnectionsBlock.movedToTether;
  if (!state.advanced || (block != null && !moved)) {
    return NativeSheetDetailConfig(
      id: pageId,
      title: l10n.personalConnectionsTitle,
      items: [
        _note(
          '$pageId-unavailable',
          !state.advanced
              ? l10n.advancedRequiredMessage(l10n.personalConnectionsTitle)
              : personalConnectionsBlockText(l10n, block!),
          !state.advanced ? 'slider.horizontal.3' : 'lock',
        ),
      ],
    );
  }
  final snapshot = state.snapshot;
  if (snapshot == null) {
    return NativeSheetDetailConfig(
      id: pageId,
      title: l10n.personalConnectionsTitle,
      items: [
        if (state.failed) ...[
          _note(
            '$pageId-failed',
            l10n.personalConnectionsLoadFailed,
            'exclamationmark.triangle',
          ),
          NativeSheetItemConfig(
            id: personalConnectionRowId('retry', key),
            title: l10n.retry,
            sfSymbol: 'arrow.clockwise',
            accent: true,
            showsDisclosure: false,
          ),
        ] else
          buildNativeLoadingItem(l10n, id: '$pageId-loading'),
      ],
    );
  }
  if (moved) return _movedPage(l10n, snapshot);
  NativeSheetSectionConfig section(
    PersonalConnectionKind kind, {
    required String title,
    required String emptyText,
    required String emptyHint,
    required String addLabel,
    String? footer,
  }) {
    final list = snapshot.entriesOf(kind).firstOrNull?.list ?? const [];
    final leaving = {
      for (final it in state.leaving)
        if (it.kind == kind) indexOfPersonalConnection(kind, list, it.identity),
    };
    final entries = [
      for (final entry in snapshot.entriesOf(kind))
        if (!leaving.contains(entry.index)) entry,
    ];
    final add = NativeSheetItemConfig(
      id: personalConnectionEditorPageId(kind, null),
      title: entries.isEmpty ? emptyText : addLabel,
      subtitle: entries.isEmpty ? emptyHint : null,
      sfSymbol: 'plus.circle',
      accent: true,
    );
    return NativeSheetSectionConfig(
      title: title,
      footer: footer,
      items: [for (final entry in entries) _entryRow(l10n, state, entry), add],
    );
  }

  return NativeSheetDetailConfig(
    id: pageId,
    title: l10n.personalConnectionsTitle,
    announcement: state.notice,
    sections: [
      NativeSheetSectionConfig(
        footer: l10n.personalConnectionsKeyStorageNote,
        items: [
          _note(
            '$pageId-account',
            _storedOn(l10n, snapshot.session, state.accounts),
            'person.crop.circle',
          ),
          if (state.notice != null)
            _note(
              '$pageId-notice',
              state.notice!,
              'exclamationmark.triangle',
            ),
        ],
      ),
      if (state.cleared.isNotEmpty)
        NativeSheetSectionConfig(
          items: [
            _note(
              '$pageId-cleared',
              l10n.personalConnectionsSelectionCleared(
                personalSelectionNoticeText(l10n, state.cleared),
              ),
            ),
            NativeSheetItemConfig(
              id: personalConnectionRowId('cleared-ok', key),
              title: l10n.ok,
              sfSymbol: 'checkmark',
              accent: true,
              showsDisclosure: false,
            ),
          ],
        ),
      section(
        PersonalConnectionKind.toolServer,
        title: l10n.toolServers,
        emptyText: l10n.personalConnectionsEmptyToolServers,
        emptyHint: l10n.personalConnectionsEmptyToolServersHint,
        addLabel: l10n.personalConnectionsAddToolServer,
      ),
      section(
        PersonalConnectionKind.terminal,
        title: l10n.personalConnectionsTerminals,
        emptyText: l10n.personalConnectionsEmptyTerminals,
        emptyHint: l10n.personalConnectionsEmptyTerminalsHint,
        addLabel: l10n.personalConnectionsAddTerminal,
        footer: snapshot.terminals.length > 1
            ? l10n.personalConnectionsTerminalOneActive
            : null,
      ),
    ],
  );
}

/// The page on a server that moved personal connections to Tether: why
/// they no longer apply, and the saved ones as they are, to read only.
NativeSheetDetailConfig _movedPage(
  AppLocalizations l10n,
  PersonalConnectionsSnapshot snapshot,
) {
  const pageId = personalConnectionsPageId;
  final saved =
      snapshot.toolServers.isNotEmpty || snapshot.terminals.isNotEmpty;
  NativeSheetSectionConfig? section(PersonalConnectionKind kind, String title) {
    final entries = snapshot.entriesOf(kind);
    if (entries.isEmpty) return null;
    return NativeSheetSectionConfig(
      title: title,
      items: [
        for (final entry in entries)
          _note(
            personalConnectionRowId(
              'saved',
              personalConnectionEditorKey(kind, entry.identity),
            ),
            entry.displayName,
            kind == PersonalConnectionKind.toolServer
                ? 'wrench.and.screwdriver'
                : 'terminal',
            _entrySubtitle(l10n, entry, entry.enabled),
          ),
      ],
    );
  }

  return NativeSheetDetailConfig(
    id: pageId,
    title: l10n.personalConnectionsTitle,
    sections: [
      NativeSheetSectionConfig(
        footer: saved ? l10n.personalConnectionsSavedListUnused : null,
        items: [_note('$pageId-moved', l10n.personalConnectionsMovedToTether)],
      ),
      ?section(PersonalConnectionKind.toolServer, l10n.toolServers),
      ?section(
        PersonalConnectionKind.terminal,
        l10n.personalConnectionsTerminals,
      ),
    ],
  );
}

String _entrySubtitle(
  AppLocalizations l10n,
  PersonalConnectionEntry entry,
  bool enabled,
) => [
  entry.editable
      ? personalConnectionPublicEndpoint(entry.url)
      : l10n.personalConnectionsUnsupported,
  if (!enabled) l10n.disabled,
].join('\n');

NativeSheetItemConfig _entryRow(
  AppLocalizations l10n,
  PersonalConnectionsListState state,
  PersonalConnectionEntry entry,
) {
  final key = personalConnectionEditorKey(entry.kind, entry.identity);
  final pending = state.pending[key];
  final enabled = pending ?? entry.enabled;
  return NativeSheetItemConfig(
    id: personalConnectionEditorPageId(entry.kind, entry.identity),
    title: entry.displayName,
    subtitle: _entrySubtitle(l10n, entry, enabled),
    sfSymbol: entry.kind == PersonalConnectionKind.toolServer
        ? 'wrench.and.screwdriver'
        : 'terminal',
    pending: pending == null ? null : true,
    rowActions: [
      if (canTogglePersonalConnection(
        advanced: state.advanced,
        available: state.block == null,
        pending: pending,
      ))
        NativeSheetRowAction(
          id: personalConnectionRowId(
            'enabled',
            key,
            entry.enabled ? 'off' : 'on',
          ),
          label: entry.enabled
              ? l10n.personalConnectionsTurnOff
              : l10n.personalConnectionsTurnOn,
          sfSymbol: entry.enabled ? 'pause.circle' : 'play.circle',
        ),
    ],
  );
}
