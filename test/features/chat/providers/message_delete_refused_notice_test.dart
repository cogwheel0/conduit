import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/message_delete_refused_notice.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/sync/message_delete_refusals.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Said extends NullUiRequestPort {
  final words = <String>[];

  @override
  void notify(UiNoticeLevel level, String message) => words.add(message);
}

void main() {
  testWidgets('a delete the server refuses is said once, unless whoever asked '
      'still waits, its chat is gone or another account asked', (tester) async {
    final said = _Said();
    final container = ProviderContainer(
      overrides: [
        uiRequestPortProvider.overrideWithValue(said),
        currentUserProvider2.overrideWithValue(
          const User(id: 'ada', username: 'ada', email: '', role: 'user'),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(messageDeleteRefusedNoticeProvider, (_, _) {});
    await tester.pumpWidget(
      Localizations(
        locale: const Locale('en'),
        delegates: AppLocalizations.localizationsDelegates,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Navigator(
            key: NavigationService.navigatorKey,
            onGenerateRoute: (_) => PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => const SizedBox(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final refusals = container.read(messageDeleteRefusalsProvider);
    Future<void> refuse({String askedBy = 'ada', bool back = true}) async {
      await refusals.refused(
        1,
        'herons',
        askedBy: askedBy,
        bringBack: () async => back,
      );
      await tester.pump();
    }

    check(await refusals.during(1, refuse)).isTrue();
    await refuse(back: false);
    await refuse(askedBy: 'grace');
    check(said.words).isEmpty();

    await refuse();
    check(said.words).deepEquals([
      "The server didn't delete your message, so it's shown again.",
    ]);
  });
}
