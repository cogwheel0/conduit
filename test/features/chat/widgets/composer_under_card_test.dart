import 'package:conduit/features/chat/widgets/composer_under_card.dart';
import 'package:conduit/features/chat/widgets/docked_by_itself.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'a draft that is cleared under a card holds nothing back any more',
    (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(400, 480);
      addTearDown(tester.view.reset);
      final heights = DockedHeights();
      final draft = TextEditingController(
        text: [for (var i = 0; i < 12; i++) 'Line $i'].join('\n'),
      );
      addTearDown(draft.dispose);
      Future<void> show({required bool isOneRow}) => tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: DockedHeightsScope(
                heights: heights,
                child: ComposerUnderCard(
                  card: const SizedBox(key: Key('card'), height: 1000),
                  between: const [],
                  isOneRow: isOneRow,
                  // In one row the field has no lines to keep.
                  box: isOneRow
                      ? const SizedBox(height: 48)
                      : ComposerDraftField(
                          child: TextField(
                            controller: draft,
                            minLines: 1,
                            maxLines: 8,
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      );
      double card() => tester
          .getSize(
            find.ancestor(
              of: find.byKey(const Key('card')),
              matching: find.byType(DockedByItself),
            ),
          )
          .height;

      await show(isOneRow: false);
      expect(heights.total, lessThan(card() - 20));
      await show(isOneRow: true);
      expect(heights.total, card());
    },
  );

  testWidgets(
    'what is hidden under a card counts at once as high as it has become',
    (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(400, 800);
      addTearDown(tester.view.reset);
      final heights = DockedHeights();
      final tile = ValueNotifier<double>(140);
      addTearDown(tile.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: DockedHeightsScope(
                heights: heights,
                child: ComposerUnderCard(
                  attached: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AttachedHeight(
                        offstage: true,
                        child: ValueListenableBuilder(
                          valueListenable: tile,
                          builder: (context, height, _) =>
                              SizedBox(height: height),
                        ),
                      ),
                      const SizedBox(height: 45),
                    ],
                  ),
                  card: const SizedBox(key: Key('card'), height: 200),
                  between: const [],
                  isOneRow: true,
                  box: const SizedBox(height: 48),
                ),
              ),
            ),
          ),
        ),
      );
      final card = tester
          .getSize(
            find.ancestor(
              of: find.byKey(const Key('card')),
              matching: find.byType(DockedByItself),
            ),
          )
          .height;
      // The page takes off what the heights say: the card, less what gave way.
      expect(heights.total, card - (140 - 45));
      tile.value = 220;
      await tester.pump();
      expect(heights.total, card - (220 - 45));
    },
  );
}
