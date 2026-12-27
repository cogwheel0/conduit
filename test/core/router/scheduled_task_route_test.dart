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

/// The page the app's own route table opens at [location].
({LocalKey? key, Widget child}) _pageAt(GoRouter router, String location) {
  final matches = router.configuration.findMatch(Uri.parse(location));
  final page = matches.last.route.pageBuilder!(
    _MockBuildContext(),
    matches.last.buildState(router.configuration, matches, metadata: const {}),
  );
  return (key: page.key, child: (page as dynamic).child as Widget);
}

/// The page of Settings the app's own route table opens at [location].
String _settingsPageAt(GoRouter router, String location) {
  var child = _pageAt(router, location).child;
  if (child is KeyedSubtree) child = child.child;
  return (child as SettingsDetailPage).detailId;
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
        'only', () async {
      container
          .read(_navigatorProvider)
          .openOpenWebUiScheduledTask(task, accountId: account);
      await pumpEventQueue();

      check(
        _settingsPageAt(
          router,
          router.routeInformationProvider.value.uri.toString(),
        ),
      ).equals(scheduledTaskPageId(task, accountId: account));
    });
  }

  test('a scheduled task opened with no account is for the one in use', () {
    final location = router.namedLocation(
      RouteNames.scheduledTaskDetail,
      pathParameters: {'id': 'task-1'},
    );
    check(_settingsPageAt(router, location))
        .equals(scheduledTaskPageId('task-1'));
  });

  // The router keeps one page for a route pattern: a second link to it
  // brings only a new child, which must not take over the state of the
  // first, still showing what that one was opened for.
  for (final (first, second) in [
    (
      '/profile/scheduled-tasks/task-1?account=a',
      '/profile/scheduled-tasks/task-1?account=b',
    ),
    ('/profile/scheduled-tasks/task-1', '/profile/scheduled-tasks/task-2'),
    (
      '/profile/scheduled-tasks/task-1/edit',
      '/profile/scheduled-tasks/task-2/edit',
    ),
    (
      '${Routes.calendar}?event=e1&start=5&account=a',
      '${Routes.calendar}?event=e1&start=5&account=b',
    ),
    (
      Routes.directMcpServerEditor.replaceFirst(':id', 'one'),
      Routes.directMcpServerEditor.replaceFirst(':id', 'two'),
    ),
    (
      Routes.directConnectionEditor.replaceFirst(':id', 'one'),
      Routes.directConnectionEditor.replaceFirst(':id', 'two'),
    ),
  ]) {
    test('$second opened over $first is a page of its own', () {
      final before = _pageAt(router, first);
      final after = _pageAt(router, second);
      check(after.key).equals(before.key);
      check(Widget.canUpdate(before.child, after.child)).isFalse();
      // The same link again keeps the page as it is.
      check(Widget.canUpdate(before.child, _pageAt(router, first).child))
          .isTrue();
    });
  }
}
