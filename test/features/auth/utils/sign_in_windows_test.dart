import 'package:conduit/features/auth/utils/sign_in_windows.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Every state built for a window, first to last.
final _built = <_WindowState>[];

class _Window extends StatefulWidget {
  const _Window(this.window);

  final SignInWindow window;

  @override
  State<_Window> createState() => _WindowState();
}

class _WindowState extends State<_Window> with SignInWindowState<_Window> {
  @override
  SignInWindow get window => widget.window;

  @override
  void initState() {
    super.initState();
    _built.add(this);
  }

  @override
  Widget build(BuildContext context) => Text(window.stopped ?? 'open');
}

/// The rule every sign-in page's windows go by.
void main() {
  Future<NavigatorState> open(WidgetTester tester) async {
    _built.clear();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Text('home'),
      ),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => SignInWindows(builder: _Window.new),
      ),
    );
    await tester.pumpAndSettle();
    return navigator.currentState!;
  }

  testWidgets('a window is over at once when it is stopped or started over, '
      'and nothing it still does reaches the next', (tester) async {
    await open(tester);
    final first = _built.single;

    first.stop((_) => 'why');
    // Before any frame: a step that waited may go on now.
    expect((first.mounted, first.window.replaced), (false, true));
    await tester.pump();
    expect(find.text('why'), findsOneWidget);

    first
      ..stop((_) => 'too late')
      ..window.startOver();
    await tester.pump();
    expect(find.text('why'), findsOneWidget);

    final said = _built.last;
    said.window.startOver();
    expect(said.mounted, isFalse);
    await tester.pump();
    expect(find.text('open'), findsOneWidget);
    expect(_built, hasLength(3));
    expect(_built.last.mounted, isTrue);
  });

  testWidgets('left, it is over as it is popped, while it still animates '
      'away, and no other takes its place', (tester) async {
    final navigator = await open(tester);
    navigator.pop();
    expect(_built.single.mounted, isFalse);
    expect(_built.single.window.replaced, isFalse);
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('open'), findsOneWidget);

    _built.single.window.startOver();
    await tester.pumpAndSettle();
    expect(_built, hasLength(1));
    expect(find.text('home'), findsOneWidget);
  });
}
