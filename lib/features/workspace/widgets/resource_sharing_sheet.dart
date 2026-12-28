import 'dart:async';

import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/features/workspace/widgets/workspace_access_grants.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/utils/not_reached_message.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/conduit_loading.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit_core/features/sharing/models/resource_access.dart';
import 'package:conduit_core/features/sharing/providers/resource_access_controller.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_grant_editor.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Edits who can reach one chat, folder or note.
///
/// The sheet is a thin view over a [ResourceAccessController], which was
/// opened at the moment the user asked to share and holds the account, API and
/// resource id from then on. Opening or closing the sheet writes nothing; the
/// only write is the Save button, which sends the edited grants, reads the
/// server's answer back, and keeps the form open with a message if the save
/// is refused or the server kept only part of it.
class ResourceSharingSheet extends ConsumerStatefulWidget {
  const ResourceSharingSheet({
    super.key,
    required this.controller,
    this.onSaved,
    this.resourceName,
    this.owner,
  });

  final ResourceAccessController controller;

  /// Called with the server's answer after each successful save.
  final void Function(ResourceAccessSnapshot fresh)? onSaved;

  /// The chat, folder or note's name, shown under the title when known.
  final String? resourceName;

  /// Who owns the resource, shown at the top of the list when known.
  final WorkspaceAccessOwner? owner;

  /// Opens the session for [resourceId] now and shows the sheet.
  ///
  /// Returns the last saved state, or null when nothing was saved. [kind] and
  /// [resourceId] are fixed here, before the first request: for a chat
  /// [resourceId] is the chat's own id, not its link's `share_id`.
  static Future<ResourceAccessSnapshot?> show(
    BuildContext context,
    WidgetRef ref, {
    required ResourceKind kind,
    required String resourceId,
    String? resourceName,
    WorkspaceAccessOwner? owner,
  }) {
    final controller = ResourceAccessController.open(
      ref,
      kind: kind,
      resourceId: resourceId,
    );
    if (controller == null) return Future.value();
    return showWith(
      context,
      controller,
      resourceName: resourceName,
      owner: owner,
    );
  }

  /// Shows the sheet for a controller opened earlier, such as when a share
  /// flow began before a native sheet took over the screen.
  static Future<ResourceAccessSnapshot?> showWith(
    BuildContext context,
    ResourceAccessController controller, {
    String? resourceName,
    WorkspaceAccessOwner? owner,
  }) async {
    ResourceAccessSnapshot? saved;
    await ThemedSheets.showCustom<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => ResourceSharingSheet(
        controller: controller,
        resourceName: resourceName,
        owner: owner,
        onSaved: (fresh) => saved = fresh,
      ),
    );
    return saved;
  }

  @override
  ConsumerState<ResourceSharingSheet> createState() =>
      _ResourceSharingSheetState();
}

class _ResourceSharingSheetState extends ConsumerState<ResourceSharingSheet> {
  /// The loading and error states keep roughly the height of a short access
  /// list, so the sheet does not jump when the list arrives.
  static const _placeholderHeight = 220.0;

  ResourceAccessSnapshot? _snapshot;
  ResourceAccessException? _loadFailure;
  Object? _loadError;

  /// A save was not confirmed, and the access has not been read since.
  bool _unconfirmed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loadFailure = null;
      _loadError = null;
    });
    try {
      final snapshot = await widget.controller.load();
      if (_unconfirmed) {
        _unconfirmed = false;
        widget.onSaved?.call(snapshot);
      }
      if (!mounted) return;
      setState(() => _snapshot = snapshot);
    } on ResourceAccessException catch (error) {
      if (mounted) setState(() => _loadFailure = error);
    } catch (error) {
      if (mounted) setState(() => _loadError = error);
    }
  }

  String _failureMessage(AppLocalizations l10n, ResourceAccessException error) {
    return switch (error.failure) {
      ResourceAccessFailure.sessionChanged when error.sent || _unconfirmed =>
        l10n.resourceSharingSessionChangedUnconfirmed,
      ResourceAccessFailure.sessionChanged =>
        l10n.resourceSharingSessionChanged,
      ResourceAccessFailure.denied => l10n.resourceSharingDenied,
      ResourceAccessFailure.missing => l10n.resourceSharingMissing,
      ResourceAccessFailure.notEditable => l10n.resourceSharingDenied,
      ResourceAccessFailure.notConfirmed => l10n.resourceSharingNotConfirmed,
    };
  }

  /// Saves the edited grants and compares the server's answer with what was
  /// sent: anything it did not keep keeps the sheet open on that answer.
  Future<WorkspaceAccessSaveOutcome> _save(
    List<WorkspaceAccessGrantInput> grants,
    ResourceAudience? audience,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final base = _snapshot;
    if (base == null) {
      return WorkspaceAccessSaveOutcome.failed(l10n.resourceSharingSaveFailed);
    }
    try {
      final fresh = await widget.controller.save(
        base,
        grants,
        audience: audience,
      );
      widget.onSaved?.call(fresh);
      // A later save starts from the server's answer.
      if (mounted) setState(() => _snapshot = fresh);
      if (!workspaceGrantsRetained(
        grants,
        fresh.editableGrants,
        picked: audience,
        audience: fresh.audience,
      )) {
        return WorkspaceAccessSaveOutcome.partial(
          keptGrants: fresh.editableGrants,
          keptAudience: fresh.audience,
          message: l10n.resourceSharingFiltered,
        );
      }
      if (mounted) {
        AdaptiveSnackBar.show(
          context,
          message: l10n.resourceSharingSaved,
          type: AdaptiveSnackBarType.success,
        );
      }
      return const WorkspaceAccessSaveOutcome.saved();
    } on ResourceAccessException catch (error) {
      if (error.failure == ResourceAccessFailure.notConfirmed) {
        return _readAfterUnconfirmed(l10n, error);
      }
      return WorkspaceAccessSaveOutcome.failed(
        _failureMessage(l10n, error),
      );
    } catch (error) {
      return WorkspaceAccessSaveOutcome.failed(
        failedOrNotReached(l10n, error, l10n.resourceSharingSaveFailed),
      );
    }
  }

  /// Nothing more is saved over access that isn't known: what the server has
  /// now replaces the form, and while that can't be read, the form is gone and
  /// Retry reads it.
  Future<WorkspaceAccessSaveOutcome> _readAfterUnconfirmed(
    AppLocalizations l10n,
    ResourceAccessException unconfirmed,
  ) async {
    final message = _failureMessage(l10n, unconfirmed);
    try {
      final now = await widget.controller.load();
      widget.onSaved?.call(now);
      if (mounted) setState(() => _snapshot = now);
      return WorkspaceAccessSaveOutcome.unconfirmed(
        keptGrants: now.editableGrants,
        keptAudience: now.audience,
        message: message,
      );
    } catch (error) {
      _unconfirmed = true;
      if (mounted) {
        setState(() {
          _snapshot = null;
          _loadFailure = switch (error) {
            ResourceAccessException(
              failure: ResourceAccessFailure.sessionChanged,
            ) =>
              error,
            _ => unconfirmed,
          };
        });
      }
      return WorkspaceAccessSaveOutcome.failed(message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final snapshot = _snapshot;
    final capabilities = ref.watch(workspaceCapabilitiesProvider);

    if (snapshot != null && capabilities.hasValue) {
      final sharing = WorkspaceGrantRules.resource(
        capabilities.requireValue,
        snapshot,
      );
      return WorkspaceAccessGrantSheet(
        initialGrants: snapshot.editableGrants,
        capabilities: sharing.section,
        allowUserGrants: sharing.users,
        allowGroupGrants: sharing.groups,
        // Open WebUI's chat audience is read-only; folders and notes can have
        // recipients who edit.
        allowWriteGrants: sharing.write,
        readOnly: sharing.readOnly,
        // Only a chat has "Anyone with the link"; a folder offers no general
        // access and a note follows its own public flag.
        audience: widget.controller.kind == ResourceKind.chat
            ? WorkspaceAudienceChoice(
                initial: snapshot.audience,
                canChooseOpen: sharing.open,
              )
            : null,
        showVisibility: sharing.visibility,
        resourceName: widget.resourceName,
        owner: widget.owner,
        onSave: _save,
      );
    }

    final failure = _loadFailure;
    final theme = context.conduitTheme;
    final failed = failure != null || _loadError != null;
    return ConduitModalSheetSurface(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WorkspaceAccessSheetHeader(
            subtitle: widget.resourceName,
            onClose: () => Navigator.of(context).maybePop(),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: _placeholderHeight),
            child: Center(
              child: !failed
                  ? ConduitLoading.inline(context: context)
                  : Padding(
                      padding: const EdgeInsets.symmetric(vertical: Spacing.lg),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            failure == null
                                ? failedOrNotReached(
                                    l10n,
                                    _loadError,
                                    l10n.resourceSharingLoadFailed,
                                  )
                                : _failureMessage(l10n, failure),
                            key: const Key('resource-sharing-error'),
                            textAlign: TextAlign.center,
                            style: theme.bodyMedium?.copyWith(
                              color: theme.error,
                            ),
                          ),
                          if (failure?.failure !=
                                  ResourceAccessFailure.sessionChanged &&
                              failure?.failure !=
                                  ResourceAccessFailure.denied) ...[
                            const SizedBox(height: Spacing.md),
                            ConduitButton(
                              key: const Key('resource-sharing-retry'),
                              text: l10n.retry,
                              isSecondary: true,
                              isFullWidth: true,
                              onPressed: _load,
                            ),
                          ],
                        ],
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
