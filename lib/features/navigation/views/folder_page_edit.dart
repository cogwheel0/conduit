part of 'folder_page.dart';

/// What was changed in Edit Folder; null for what was left as it was read.
typedef _FolderEdit = ({String? name, String? icon});

String _iconOf(Folder folder) =>
    normalizeFolderIconAlias(folder.meta?['icon']?.toString()) ?? '';

/// What is new in [name] and [icon], where the form had read [folder].
_FolderEdit _changedIn(Folder folder, String name, String icon) => (
  name: name == folder.name ? null : name,
  icon: icon == _iconOf(folder) ? null : icon,
);

bool _isTaken(ProviderContainer container, Folder folder, _FolderEdit edit) =>
    switch (edit.name) {
      final name? =>
        container.read(foldersProvider.notifier).nameIsTaken(folder.id, name),
      null => false,
    };

/// Edit Folder, from [_page]. Its form goes with Save, so the page can be gone by the
/// time the server refuses: it is told of over whatever is shown then, to the account
/// that asked.
final class _FolderEditing {
  _FolderEditing(this._page, this._folder);

  final _FolderPageState _page;
  final Folder _folder;
  late final ProviderContainer _container = _page.ref.container;
  late final Object _session = _container.read(
    openWebUiAuthSessionEpochProvider,
  );

  bool get _isMeant =>
      _context != null &&
      identical(_container.read(openWebUiAuthSessionEpochProvider), _session);

  BuildContext? get _context =>
      NavigationService.context ?? (_page.mounted ? _page.context : null);

  /// [typed]: what was chosen before.
  Future<void> open([_FolderEdit? typed]) async {
    if (!_isMeant) return;
    final form = _form(typed);
    final edit = await (_page.mounted ? _page.covering(form) : form);
    if (edit != null) await _save(edit);
  }

  /// Shows at once, and as it was again when the server refuses: the notice of
  /// that opens the form with what was chosen.
  Future<void> _save(_FolderEdit edit) async {
    try {
      await _container
          .read(foldersProvider.notifier)
          .editFolder(_folder.id, name: edit.name, icon: edit.icon);
      final context = _page.mounted ? _page.context : null;
      if (context == null || !context.mounted) return;
      UiUtils.showMessage(context, AppLocalizations.of(context)!.saved);
    } catch (error) {
      final context = _context;
      if (context == null || !context.mounted || !_isMeant) return;
      final l10n = AppLocalizations.of(context)!;
      AdaptiveSnackBar.show(
        context,
        message: folderFailedOrNotReached(
          l10n,
          error,
          l10n.errorMessage,
          name: edit.name ?? _listed.name,
        ),
        type: AdaptiveSnackBarType.error,
        duration: const Duration(seconds: 8),
        action: l10n.editFolder,
        onActionPressed: () => unawaited(open(edit)),
        whileMeant: () => _isMeant,
      );
    }
  }

  Folder get _listed =>
      _container
          .read(foldersProvider)
          .asData
          ?.value
          .where((folder) => folder.id == _folder.id)
          .firstOrNull ??
      _folder;

  /// What was changed, with nothing sent yet; null where it was left.
  Future<_FolderEdit?> _form(_FolderEdit? typed) async {
    if (NativeSheetBridge.instance.isAvailable) {
      try {
        return await _iosForm(typed);
      } catch (_) {
        // Its own form, then.
      }
    }
    final context = _context;
    if (context == null || !context.mounted) return null;
    return ThemedSheets.showCustom<_FolderEdit>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _FolderEditSheet(folder: _listed, typed: typed),
    );
  }

  Future<_FolderEdit?> _iosForm(_FolderEdit? typed) async {
    final l10n = AppLocalizations.of(_context!)!;
    final api = _container.read(apiServiceProvider);
    var latest = _listed;
    if (api != null) {
      try {
        final detail = await api.getFolderById(_folder.id);
        if (detail != null) latest = Folder.fromJson(detail);
      } catch (_) {}
    }
    final icon = typed?.icon ?? _iconOf(latest);
    final own = _iconOf(latest);
    const nameField = 'folder-name';
    NativeSheetDetailConfig form(
      String name,
      List<NativeSheetItemConfig> iconRows, {
      String? problem,
    }) => NativeSheetDetailConfig(
      id: 'folder-edit-sheet',
      title: l10n.editFolder,
      subtitle: l10n.editFolderDescription,
      confirmActionId: 'save-folder',
      announcement: problem,
      items: [
        NativeSheetItemConfig(
          id: nameField,
          title: l10n.folderName,
          sfSymbol: 'folder',
          kind: NativeSheetItemKind.textField,
          value: name,
          placeholder: l10n.folderName,
        ),
        if (problem != null)
          NativeSheetItemConfig(
            id: 'folder-name-taken',
            title: problem,
            sfSymbol: 'exclamationmark.triangle',
            kind: NativeSheetItemKind.info,
            destructive: true,
          ),
        ...iconRows,
      ],
    );
    String typedIn(NativeSheetActionResult? result) =>
        result?.values[nameField] as String? ?? '';
    String nameIn(NativeSheetActionResult? result) => typedIn(result).trim();
    _FolderEdit chosenIn(NativeSheetActionResult? result) =>
        _changedIn(latest, nameIn(result), folderIconFromSheet(result?.values));

    // A name another folder has keeps the sheet, which says so under it.
    Future<bool> mayClose(NativeSheetActionResult result) async {
      if (!_isTaken(_container, latest, chosenIn(result))) return true;
      final page = form(
        typedIn(result),
        folderIconSheetItemsAgain(l10n, result.values, own: own),
        problem: l10n.folderNameTaken(nameIn(result)),
      );
      return !await NativeSheetBridge.instance.applyDetailPatch(
        detailId: page.id,
        items: const [],
        whole: page,
      );
    }

    final result = await NativeSheetBridge.instance.presentSheet(
      root: form(
        typed?.name ?? latest.name,
        folderIconSheetItems(l10n, icon.isEmpty ? null : icon, own: own),
      ),
      rethrowErrors: true,
      mayConfirm: mayClose,
    );
    final context = _context;
    if (result?.actionId != 'save-folder' ||
        context == null ||
        !context.mounted) {
      return null;
    }
    if (api == null) {
      UiUtils.showMessage(context, l10n.unableToConnectServer, isError: true);
      return null;
    }
    if (nameIn(result).isEmpty) {
      UiUtils.showMessage(context, l10n.validationMissingRequired);
      return null;
    }
    return chosenIn(result);
  }
}
