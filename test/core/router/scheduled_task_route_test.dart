import 'package:checks/checks.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/features/notifications/services/notification_tap_router.dart';
import 'package:conduit/features/settings/pages/scheduled_task_settings_pages.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

final class _MockBuildContext extends Mock implements BuildContext {}

/// The app's redirects, none of which apply here, without the sign-in state
/// they follow.
final class _NoRedirects extends Fake
    with ChangeNotifier
    implements RouterNotifier {
  @override
  String? redirect(BuildContext context, GoRouterState state) => null;
}

final _navigatorProvider = Provider(AppNotificationTapNavigator.new);

/// The page of Settings the app's own route table opens at [uri].
String _settingsPageAt(GoRouter router, Uri uri) {
  final matches = router.configuration.findMatch(uri);
  final route = matches.last.route;
  final page = route.pageBuilder!(
    _MockBuildContext(),
    matches.last.buildState(router.configuration, matches, metadata: const {}),
  );
  return ((page as dynamic).child as SettingsDetailPage).detailId;
}

void main() {
  late ProviderContainer container;
  late GoRouter router;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    container = ProviderContainer(
      overrides: [routerNotifierProvider.overrideWithValue(_NoRedirects())],
    );
    router = container.read(goRouterProvider);
    addTearDown(() {
      NavigationService.detachRouter();
      router.dispose();
      container.dispose();
    });
  });

  for (final (task, account) in [
    ('task-1', 'acct-a'),
    ('task 1/ä?&', 'acct a/b?c=d&e+ü%'),
  ]) {
    test('a tapped scheduled task opens the page of $task for $account '
        'only', () {
      container
          .read(_navigatorProvider)
          .openOpenWebUiScheduledTask(task, accountId: account);

      check(_settingsPageAt(router, router.routeInformationProvider.value.uri))
          .equals(scheduledTaskPageId(task, accountId: account));
    });
  }

  test('a scheduled task opened with no account is for the one in use', () {
    final location = router.namedLocation(
      RouteNames.scheduledTaskDetail,
      pathParameters: {'id': 'task-1'},
    );
    check(_settingsPageAt(router, Uri.parse(location)))
        .equals(scheduledTaskPageId('task-1'));
  });
}
