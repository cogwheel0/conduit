import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/navigation/utils/sidebar_create_action.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveSwitch;
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Channels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [];
}

class _Api implements ApiService {
  final created = <String>[];

  @override
  Future<Map<String, dynamic>> createChannel({
    required String name,
    String? type,
    String? description,
    bool? isPrivate,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    List<Map<String, dynamic>>? accessGrants,
    List<String>? groupIds,
    List<String>? userIds,
  }) async {
    created.add('$name, $description');
    return <String, dynamic>{'id': 'made', 'name': name, 'type': type};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  testWidgets('New Channel whose connection goes while the form is open stays '
      'as it was sent until Create ends, keeps what was typed when no '
      'connection comes back, and makes it once one has', (tester) async {
    final l10n = AppLocalizationsEn();
    final api = _Api();
    _Api? client = api;
    var configRead = Completer<ServerConfig?>()..complete(null);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) => configRead.future),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        channelsListProvider.overrideWith(_Channels.new),
      ],
    );
    addTearDown(container.dispose);
    // The channel list is on screen behind the form.
    container.listen(channelsListProvider, (_, _) {});
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => channelSidebarCreateAction.run(context, ref),
                child: const Text('New'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    check(fields.evaluate()).length.equals(2);
    await tester.enterText(fields.first, 'Seed swap');
    await tester.enterText(fields.last, 'Beans and peas');
    final create = find.widgetWithText(
      ConduitTextButton,
      l10n.channelCreateTitle,
    );

    // The connection goes, and does not come back.
    client = null;
    configRead = Completer<ServerConfig?>();
    container
      ..invalidate(apiServiceProvider)
      ..invalidate(activeServerProvider);
    await tester.tap(create);
    await tester.pump();
    await tester.tapAt(const Offset(5, 5));
    await tester.binding.handlePopRoute();
    await tester.tap(find.text(l10n.channelPrivate));
    await tester.pumpAndSettle();
    check(fields.evaluate()).length.equals(2);
    check(tester.widget<AdaptiveSwitch>(find.byType(AdaptiveSwitch)).value)
        .isFalse();
    check(tester.widget<ConduitTextButton>(create).onPressed).isNull();
    configRead.completeError(StateError('not read'));
    await tester.pumpAndSettle();
    check(find.text(l10n.unableToConnectServer).evaluate()).isNotEmpty();
    check(find.text('Seed swap').evaluate()).isNotEmpty();
    check(find.text('Beans and peas').evaluate()).isNotEmpty();

    // Then it does, and Create goes on from there.
    client = api;
    configRead = Completer<ServerConfig?>()..complete(null);
    container
      ..invalidate(apiServiceProvider)
      ..invalidate(activeServerProvider);
    await tester.tap(create);
    await tester.pumpAndSettle();
    check(api.created).deepEquals(['Seed swap, Beans and peas']);
    check(fields.evaluate()).isEmpty();
    check(container.read(channelsListProvider).value!.single.id).equals('made');
  });
}
