import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/message_delete_refused_notice.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/sync/message_deletes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Said extends NullUiRequestPort {
  final words = <String>[];

  @override
  void notify(UiNoticeLevel level, String message) => words.add(message);
}

void main() {
  testWidgets('a delete that was taken back is said once', (tester) async {
    final said = _Said();
    final container = ProviderContainer(
      overrides: [uiRequestPortProvider.overrideWithValue(said)],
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
    container.read(messageDeletesTakenBackProvider).add('herons');
    await tester.pump();
    check(said.words).deepEquals([
      "The server didn't delete your message, so it's shown again.",
    ]);
  });
}
