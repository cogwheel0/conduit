import 'package:conduit/shared/services/navigation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// Makes [router] the app's until the test ends. The files of a shard share an
/// isolate, so a router left attached is the next file's, disposed by then.
void attachRouterForTest(GoRouter router) {
  NavigationService.attachRouter(router);
  addTearDown(NavigationService.detachRouter);
}
