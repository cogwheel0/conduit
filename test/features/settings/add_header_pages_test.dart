import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/pages/hermes_page_ids.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final _direct = directConnectionEditorKey(
  DirectConnectionEditorSource.local,
  null,
);

/// The pages that add a header, each with the page it belongs to and how its
/// rows are named. (A server address's is in its own page's test.)
final _pages = {
  'a Direct connection': (
    editor: directConnectionPageId(DirectConnectionEditorSource.local, null),
    header: '$directConnectionHeaderPagePrefix$_direct',
    row: (String field) => directConnectionRowId(field, _direct),
  ),
  'an MCP server': (
    editor: directMcpPageId(null),
    header: '${directMcpHeaderPagePrefix}new',
    row: (String field) => directMcpRowId(field, 'new'),
  ),
  'a Hermes connection': (
    editor: hermesConnectionPageId(null),
    header: '$hermesConnectionHeaderPagePrefix$hermesNewConnectionKey',
    row: (String field) => hermesConnectionRowId(field, hermesNewConnectionKey),
  ),
};

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  _pages.forEach((owner, ids) {
    testWidgets('the header being added to $owner stays as its page is drawn '
        'again, and goes as it is left', (tester) async {
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(
            InMemorySecureKeyValueStore(),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(hermesConfigProvider);
      await tester.pump(const Duration(milliseconds: 200));
      final module = container
          .read(settingsPageModulesProvider)
          .singleWhere((module) => module.ownsPage(ids.header));
      addTearDown(module.settingsClosed);

      Future<void> settle(Future<Object?> work) async {
        var done = false;
        unawaited(work.whenComplete(() => done = true));
        while (!done) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        await work;
      }

      Future<void> open(String id) => settle(module.hydrate(id, l10n));
      Future<void> change(String field, Object value) =>
          settle(module.handleChange(ids.row(field), value, l10n));
      // The rows by their ids: what is typed, or what a notice says.
      Map<String, Object?> shown() {
        final page = container.read(settingsPagesProvider)[ids.header]!;
        return {
          for (final row in [
            ...page.items,
            for (final section in page.sections) ...section.items,
          ])
            row.id: row.value ?? row.title,
        };
      }

      await open(ids.editor);
      await open(ids.header);
      final empty = shown();
      await change('header-name', 'Bad Name');
      await change('header-add', true);
      final refused = shown();
      check(refused[ids.row('header-name')]).equals('Bad Name');
      check(refused).length.equals(empty.length + 1);

      // As a new language draws it.
      await open(ids.header);
      check(shown()).deepEquals(refused);

      module.pageLeft(ids.header);
      await open(ids.header);
      check(shown()).deepEquals(empty);
    });
  });
}
