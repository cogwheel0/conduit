import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/answer_steps.dart';
import 'package:conduit/shared/widgets/markdown/answer_keeper.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_pieces.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('an answer written again in its place brings its steps in anew', (
    tester,
  ) async {
    final keeper = AnswerKeeper();
    addTearDown(keeper.dispose);
    final seen = <String, bool>{};
    Future<void> show(List<String> steps) => tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: AnswerSteps(
          steps: [for (final step in steps) HermesAnswerPiece(step)],
          out: steps.join('\n\n').length,
          isStreaming: true,
          isFirst: true,
          isLast: true,
          keeper: keeper,
          composerTargetId: null,
          drawnWith: const [],
          builder:
              (
                source, {
                required scope,
                required isStreaming,
                required isFirst,
                required isLast,
                required isSelectable,
                required isNew,
                required order,
              }) {
                seen[source] = isNew;
                return Text(source);
              },
        ),
      ),
    );

    await show(['Low at five.', 'High at noon.']);
    check(seen).deepEquals({'Low at five.': false, 'High at noon.': false});
    // It was there; more of it comes.
    await show(['Low at five.', 'High at noon.', 'Done.']);
    check(seen['Done.']).equals(true);
    await show(['Another.']);
    await show(['Another.', 'One more.']);
    check(seen['One more.']).equals(true);
  });
}
