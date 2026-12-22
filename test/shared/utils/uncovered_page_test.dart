import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/shared/utils/uncovered_page.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a page waits for every sheet over it, the system ones too', (
    tester,
  ) async {
    final page = GlobalKey<_PageState>();
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xFF000000),
        pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
          settings: settings,
          pageBuilder: (context, _, _) => builder(context),
        ),
        home: _Page(key: page),
      ),
    );
    final navigator = Navigator.of(page.currentContext!);
    var done = 0;
    Future<void> wait() async {
      done = 0;
      unawaited(page.currentState!.untilUncovered().then((_) => done++));
      await tester.pumpAndSettle();
    }

    void push({required bool opaque}) => unawaited(
      navigator.push<void>(
        PageRouteBuilder<void>(
          opaque: opaque,
          pageBuilder: (_, _, _) => const SizedBox(),
        ),
      ),
    );

    await wait();
    check(done).equals(1);

    // A sheet of the system's under one of the app's.
    final system = Completer<void>();
    unawaited(page.currentState!.covering(system.future));
    push(opaque: false);
    await wait();
    check(done).equals(0);
    navigator.pop();
    await tester.pumpAndSettle();
    check(done).equals(0);
    system.complete();
    await tester.pumpAndSettle();
    check(done).equals(1);

    // A page over it is no sheet: the user has gone elsewhere.
    push(opaque: false);
    await wait();
    check(done).equals(0);
    push(opaque: true);
    await tester.pumpAndSettle();
    check(done).equals(1);
    navigator
      ..pop()
      ..pop();
    await tester.pumpAndSettle();

    // Nor does it wait once it is gone.
    push(opaque: false);
    await wait();
    check(done).equals(0);
    await tester.pumpWidget(const SizedBox());
    check(done).equals(1);
  });
}

class _Page extends StatefulWidget {
  const _Page({super.key});

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> with UncoveredPage {
  @override
  Widget build(BuildContext context) => const SizedBox();
}
