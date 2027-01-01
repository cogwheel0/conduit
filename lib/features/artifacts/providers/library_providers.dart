import 'package:conduit_core/features/artifacts/saved_artifacts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesOnlyModeProvider;
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the Notes tab holds. With artifacts beside the notes it is the
/// Library, as on Open WebUI's own page.
enum LibraryContent {
  notes,
  notesAndArtifacts,
  artifacts;

  bool get hasArtifacts => this != notes;
}

final libraryContentProvider = Provider<LibraryContent>((ref) {
  if (!ref.watch(artifactsAvailableProvider) ||
      ref.watch(hermesOnlyModeProvider)) {
    return LibraryContent.notes;
  }
  return ref.watch(notesFeatureEnabledProvider)
      ? LibraryContent.notesAndArtifacts
      : LibraryContent.artifacts;
});

/// The side of the Library that was chosen last, also after a restart.
final libraryChoiceProvider = NotifierProvider<LibraryChoice, bool>(
  LibraryChoice.new,
);

/// True for the artifacts.
class LibraryChoice extends Notifier<bool> {
  @override
  bool build() =>
      PreferencesStore.getBool(PreferenceKeys.libraryShowsArtifacts) ?? false;

  void choose({required bool artifacts}) {
    state = artifacts;
    PreferencesStore.put(PreferenceKeys.libraryShowsArtifacts, artifacts);
  }
}

/// Whether the tab shows the artifacts now.
final libraryShowsArtifactsProvider = Provider<bool>(
  (ref) => switch (ref.watch(libraryContentProvider)) {
    LibraryContent.notes => false,
    LibraryContent.artifacts => true,
    LibraryContent.notesAndArtifacts => ref.watch(libraryChoiceProvider),
  },
);
