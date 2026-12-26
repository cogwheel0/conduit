import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/reveal_on_show.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  // The Add Account sheet keeps each backend's form behind the open one.
  testWidgets('an error in a form behind the open one moves nothing until that '
      'form is open', (tester) async {
    var open = false;
    String? error;
    late StateSetter update;
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.conduit),
        home: StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return SingleChildScrollView(
              controller: scroll,
              child: Column(
                children: [
                  Visibility(
                    visible: open,
                    maintainState: true,
                    child: Column(
                      children: [
                        const SizedBox(height: 2000),
                        if (error case final message?)
                          RevealOnShow(message: message, child: Text(message)),
                      ],
                    ),
                  ),
                  const SizedBox(height: 2000),
                ],
              ),
            );
          },
        ),
      ),
    );
    scroll.jumpTo(300);

    update(() => error = 'No answer');
    await tester.pumpAndSettle();
    expect(scroll.offset, 300);

    update(() => open = true);
    await tester.pumpAndSettle();
    expect(find.text('No answer').hitTestable(), findsOneWidget);

    // Seen once, it doesn't take the page back there.
    scroll.jumpTo(0);
    update(() => open = false);
    await tester.pumpAndSettle();
    update(() => open = true);
    await tester.pumpAndSettle();
    expect(scroll.offset, 0);
  });
}
