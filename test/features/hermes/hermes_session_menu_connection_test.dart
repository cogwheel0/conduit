import 'dart:async';

import 'package:conduit/features/hermes/widgets/hermes_session_tile.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _en = AppLocalizationsEn();

class _NoChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// The session list, recording each change that reaches it.
class _Sessions extends HermesSessionsController {
  _Sessions(this.calls, [this.answer]);

  final List<String> calls;

  /// Hermes's answer, where that is waited for.
  final Completer<void>? answer;

  Future<void> _call(String name) async {
    calls.add(name);
    await answer?.future;
  }

  @override
  Future<List<HermesSessionSummary>> build() async => const [];

  @override
  Future<void> setPinned(HermesSessionSummary session, bool pinned) =>
      _call('pin');

  @override
  Future<void> setArchived(HermesSessionSummary session, bool archived) =>
      _call('archive');

  @override
  Future<void> setHidden(HermesSessionSummary session, bool hidden) =>
      _call('hide');

  @override
  Future<String?> fork(String id) async {
    await _call('fork');
    return null;
  }

  @override
  Future<void> rename(String id, String title) => _call('rename');

  @override
  Future<bool> delete(String id, {void Function()? onAsked}) async {
    await _call('delete');
    return true;
  }
}

/// The connection in use.
class _Config extends HermesConfigController {
  _Config(this._name);

  final String _name;

  @override
  HermesConfig build() => _of(_name, 'synthetic-key');

  static HermesConfig _of(String name, String key) => HermesConfig(
    enabled: true,
    connectionId: name,
    baseUrl: 'https://$name.example',
    apiKey: key,
  );

  void use(String name, {String key = 'synthetic-key'}) =>
      state = _of(name, key);
}

/// The menu of a session's row, its item [label] to be chosen.
Future<ConduitContextMenuAction> _item(
  WidgetTester tester,
  ProviderContainer container,
  String label,
) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(
          body: HermesSessionTile(
            session: HermesSessionSummary(
              id: 'stored-1',
              title: 'Synthetic picnic',
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tester
      .widget<ConduitContextMenu>(find.byType(ConduitContextMenu))
      .actions
      .singleWhere((action) => action.label == label);
}

ProviderContainer _app(_Sessions sessions) {
  final container = ProviderContainer(
    overrides: [
      hermesConfigProvider.overrideWith(() => _Config('harbour')),
      hermesSessionsProvider.overrideWith(() => sessions),
      activeConversationProvider.overrideWith(_NoChat.new),
      isChatStreamingProvider.overrideWith((ref) => false),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  // Each change, the answer its question gets, and what is said when it did
  // not happen.
  final changes = <String, (String?, String)>{
    _en.pin: (null, _en.hermesSessionUpdateFailed),
    _en.archive: (null, _en.hermesSessionUpdateFailed),
    _en.hermesSessionHide: (null, _en.hermesSessionUpdateFailed),
    _en.hermesSessionFork: (null, _en.hermesSessionForkFailed),
    _en.rename: (_en.save, _en.hermesSessionRenameFailed),
    _en.delete: (_en.delete, _en.hermesSessionDeleteFailed),
  };
  for (final MapEntry(key: label, value: (answer, said)) in changes.entries) {
    for (final (asked, renewed) in [
      (false, false),
      if (answer != null) (true, false),
      (false, true),
    ]) {
      testWidgets(
        renewed
            ? '$label of a menu opened before the client of its connection '
                  'was built again is made'
            : '$label of a menu opened before another connection came into '
                  'use${asked ? ', as it asked' : ''}: nothing is changed '
                  'there, and it says so',
        (tester) async {
          final calls = <String>[];
          final container = _app(_Sessions(calls));
          final open = await _item(tester, container, label);
          Future<void> switched() async {
            final config =
                container.read(hermesConfigProvider.notifier) as _Config;
            renewed
                ? config.use('harbour', key: 'renewed-key')
                : config.use('orchard');
            await tester.pumpAndSettle();
          }

          if (!asked) await switched();
          final done = open.onSelected();
          await tester.pumpAndSettle();
          if (asked) await switched();
          if (answer != null) {
            if (label == _en.rename) {
              await tester.enterText(find.byType(TextField).last, 'Regatta');
            }
            await tester.tap(find.text(answer).last);
          }
          await done;
          await tester.pump(const Duration(milliseconds: 500));
          expect(calls, hasLength(renewed ? 1 : 0));
          expect(find.text(said), renewed ? findsNothing : findsOneWidget);
          await tester.pumpAndSettle(const Duration(seconds: 5));
        },
      );
    }
  }

  for (final MapEntry(key: label, value: (answer, said)) in changes.entries) {
    for (final (works, other) in [
      (false, true),
      (false, false),
      if (label == _en.hermesSessionHide) ...[(true, true), (true, false)],
    ]) {
      testWidgets('how $label ended, ${works ? 'done' : 'failed'}, is told '
          '${other ? 'no more once another connection is' : 'while its '
                    'connection is'} in use', (tester) async {
        final calls = <String>[];
        final held = Completer<void>();
        final container = _app(_Sessions(calls, held));
        final open = await _item(tester, container, label);
        final done = open.onSelected();
        await tester.pumpAndSettle();
        if (answer != null) {
          if (label == _en.rename) {
            await tester.enterText(find.byType(TextField).last, 'Regatta');
          }
          await tester.tap(find.text(answer).last);
          await tester.pumpAndSettle();
        }
        expect(calls, hasLength(1));
        if (other) {
          (container.read(hermesConfigProvider.notifier) as _Config).use(
            'orchard',
          );
        }
        works ? held.complete() : held.completeError(StateError('away'));
        await done;
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          find.text(works ? _en.hermesSessionHiddenNotice : said),
          other ? findsNothing : findsOneWidget,
        );
        await tester.pumpAndSettle(const Duration(seconds: 5));
      });
    }
  }
}
