import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../notes/widgets/notes_list_tab.dart';
import '../providers/library_providers.dart';
import 'artifacts_list_tab.dart';

/// The Notes tab of an account with artifacts: the notes or the artifacts,
/// with a switch over them where there are both.
class LibraryTab extends ConsumerWidget {
  const LibraryTab({super.key, this.searchController});

  final TextEditingController? searchController;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final artifacts = ref.watch(libraryShowsArtifactsProvider);
    final list = artifacts
        ? ArtifactsListTab(searchController: searchController)
        : NotesListTab(searchController: searchController);
    if (ref.watch(libraryContentProvider) != LibraryContent.notesAndArtifacts) {
      return list;
    }
    final l10n = AppLocalizations.of(context)!;
    final layout = SidebarTabLayoutScope.maybeOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            Spacing.md,
            sidebarTabContentTopPadding(context),
            Spacing.md,
            Spacing.xs,
          ),
          child: AdaptiveValueSegmentedControl<bool>(
            segments: [
              AdaptiveSegment(value: false, label: Text(l10n.sidebarNotesTab)),
              AdaptiveSegment(value: true, label: Text(l10n.artifacts)),
            ],
            value: artifacts,
            semanticLabel: l10n.sidebarLibraryTab,
            onChanged: (artifacts) => ref
                .read(libraryChoiceProvider.notifier)
                .choose(artifacts: artifacts),
          ),
        ),
        Expanded(
          // The switch keeps clear of what is above; the list begins under it.
          child: SidebarTabLayoutScope(
            parentOwnsHeaderInset: true,
            bottomNavigationVisible: layout?.bottomNavigationVisible ?? true,
            floatingChromeInsets: layout?.floatingChromeInsets?.copyWith(
              top: 0,
            ),
            child: list,
          ),
        ),
      ],
    );
  }
}
