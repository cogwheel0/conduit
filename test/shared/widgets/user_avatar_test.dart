import 'package:conduit/shared/widgets/user_avatar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  // Callers hand over a whole name or initials they already have.
  for (final (given, drawn) in [
    ('Avery Tester', 'AT'),
    ('AT', 'AT'),
    ('A', 'A'),
  ]) {
    testWidgets('an avatar without a picture draws "$given" as "$drawn"', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Center(child: UserAvatar(size: 28, fallbackText: given)),
          ),
        ),
      );
      expect(find.text(drawn), findsOneWidget);
    });
  }
}
