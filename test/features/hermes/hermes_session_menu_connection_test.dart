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
  _Sessions(this.calls);

  final List<String> calls;

  @override
  Future<List<HermesSessionSummary>> build() async => const [];

  @override
  Future<void> setPinned(HermesSessionSummary session, bool pinned) async =>
      calls.add('pin');

  @override
  Future<void> setArchived(HermesSessionSummary session, bool archived) async =>
      calls.add('archive');

  @override
  Future<void> setHidden(HermesSessionSummary session, bool hidden) async =>
      calls.add('hide');

  @override
  Future<String?> fork(String id) async {
    calls.add('fork');
    return null;
  }

  @override
  Future<void> rename(String id, String title) async => calls.add('rename');

  @override
  Future<bool> delete(String id, {void Function()? onAsked}) async {
    calls.add('delete');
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
          final container = ProviderContainer(
            overrides: [
              hermesConfigProvider.overrideWith(() => _Config('harbour')),
              hermesSessionsProvider.overrideWith(() => _Sessions(calls)),
              activeConversationProvider.overrideWith(_NoChat.new),
              isChatStreamingProvider.overrideWith((ref) => false),
            ],
          );
          addTearDown(container.dispose);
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
          final open = tester
              .widget<ConduitContextMenu>(find.byType(ConduitContextMenu))
              .actions
              .singleWhere((action) => action.label == label);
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
}
