import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/settings/pages/workspace_item_delete.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Surface extends SettingsSurface {
  _Surface(super.ref);

  final closed = <String>[];
  final said = <String>[];

  /// Of those, what may hold a server's own words, and is taken back with its account.
  final foreign = <String>[];

  @override
  Future<void> closeDetail(String detailId) async => closed.add(detailId);

  @override
  Future<void> say(
    AppLocalizations l10n,
    String message, {
    bool isError = false,
    bool foreignWords = false,
    bool Function()? whileMeant,
  }) async {
    said.add(message);
    if (foreignWords && whileMeant!()) foreign.add(message);
  }
}

final _surface = Provider<_Surface>(_Surface.new);

void main() {
  final l10n = AppLocalizationsEn();

  for (final (how, name, error, stillIn, told) in [
    ('refused', 'Tides', StateError('no'), true, [l10n.deleteRefused('Tides')]),
    (
      'refused without a name',
      ' ',
      StateError('no'),
      true,
      [l10n.deleteRefused('tides-1')],
    ),
    (
      'refused for an account since gone',
      'Tides',
      StateError('no'),
      false,
      <String>[],
    ),
    (
      'taken for one',
      'Tides',
      const WorkspaceSessionChanged(),
      true,
      <String>[],
    ),
  ]) {
    test("a deleted item's page closes at once; $how, ${told.length} is "
        'told', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final surface = container.read(_surface);
      final answer = Completer<void>();
      await closeDeletedItem(
        surface,
        l10n,
        pageId: 'page',
        name: name,
        id: 'tides-1',
        deletion: answer.future,
        stillIn: () => stillIn,
      );
      check(surface.closed).deepEquals(['page']);
      check(surface.said).isEmpty();

      answer.completeError(error);
      await pumpEventQueue();
      check(surface.said).deepEquals(told);
      check(surface.foreign).deepEquals(told);
    });
  }
}
