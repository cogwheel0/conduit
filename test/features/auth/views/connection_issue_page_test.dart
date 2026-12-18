import 'package:conduit/features/auth/views/connection_issue_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kTailscaleNotConnectedMessage;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A session kept for a server set to Always, whose Retry Tailscale refused.
final class _Refused extends AuthStateManager {
  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.error,
    token: 'kept-token',
    error: kTailscaleNotConnectedMessage,
  );
}

void main() {
  testWidgets('a kept session refused for a server set to Always says why', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateManagerProvider.overrideWith(_Refused.new),
          connectivityStatusProvider.overrideWithValue(
            ConnectivityStatus.online,
          ),
          activeServerProvider.overrideWith((ref) async => null),
        ],
        child: const MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ConnectionIssuePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        "This server is set to always use Tailscale, and Tailscale isn't "
        'connected.',
      ),
      findsOneWidget,
    );
  });
}
