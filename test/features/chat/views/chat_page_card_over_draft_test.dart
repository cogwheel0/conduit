import 'dart:io' show File;
import 'dart:math' as math;

import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/widgets/attachment_chip.dart';
import 'package:conduit/features/chat/widgets/chat_scroll_to_latest_button.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/context_attachment_widget.dart';
import 'package:conduit/shared/widgets/composer_prompt_surface.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/sheet_column.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'chat_page_composer_spacing_test.dart' show pumpPage;

class _Prompt extends OpenWebUiLivePromptNotifier {
  @override
  OpenWebUiLivePromptState? build() => null;

  /// With a request of [lines], or none.
  void asks(int? lines) => state = lines != null
      ? OpenWebUiLivePromptState(
          conversationId: 'harbour',
          expiresAt: DateTime.utc(2100),
          prompt: OpenWebUiComposerPrompt(
            identity: 'berth',
            kind: OpenWebUiComposerPromptKind.toolApproval,
            title: 'Book the berth?',
            message: [for (var i = 0; i < lines; i++) 'Night $i'].join('\n'),
          ),
        )
      : null;
}

/// The top of the pages over the [card], as far as they are shown, else its own.
double _highest(WidgetTester tester, Rect card) {
  final pages = find.byType(ComposerAttachments);
  if (pages.evaluate().isEmpty || tester.getSize(pages).height == 0) {
    return card.top;
  }
  return tester
      .getRect(
        find.ancestor(of: pages, matching: find.byType(Scrollable)).first,
      )
      .top;
}

void main() {
  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final (name, size, keyboard) in [
      ('the keyboard up', const Size(400, 800), 300.0),
      ('a low window', const Size(400, 480), 0.0),
    ]) {
      for (final (what, asked, scale, atEnd, typed) in [
        ('a long request', 40, 1.03, true, false),
        ('a long request, further up', 40, 1.03, false, false),
        ('a long request, and lines typed meanwhile', 40, 1.03, true, true),
        ('a short request', 1, 1.03, true, false),
        ('a long request at the largest text', 40, 3.1, true, false),
        ('a long request, under attached pages', 40, 1.03, true, false),
      ]) {
        testWidgets('a long draft gives way to the card of $what, and the page '
            'stays, with $name on ${platform.name}', (tester) async {
          final container = await pumpPage(
            tester,
            platform,
            size: size,
            overrides: [openWebUiLivePromptProvider.overrideWith(_Prompt.new)],
          );
          container
              .read(activeConversationProvider.notifier)
              .set(
                Conversation(
                  id: 'harbour',
                  title: 'Harbour notes',
                  createdAt: DateTime.utc(2026, 10),
                  updatedAt: DateTime.utc(2026, 10),
                ),
              );
          final status = platform == TargetPlatform.iOS ? 59.0 : 24.0;
          tester.view
            ..viewInsets = FakeViewPadding(bottom: keyboard)
            ..viewPadding = FakeViewPadding(top: status, bottom: 34)
            // An open keyboard covers the home indicator.
            ..padding = FakeViewPadding(
              top: status,
              bottom: keyboard > 0 ? 0 : 34,
            );
          // Line heights that are no whole points, as on a phone.
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final field = find.byType(EditableText);
          String draft(int lines) =>
              [for (var i = 0; i < lines; i++) 'Line $i of the draft']
                  .join('\n');
          if (what.contains('attached')) {
            for (var i = 0; i < 3; i++) {
              container
                  .read(contextAttachmentsProvider.notifier)
                  .addWeb(
                    displayName: 'Tide table $i',
                    content: 'High water at six.',
                    url: 'https://tides.example.test/$i',
                  );
            }
          }
          await tester.enterText(field, draft(typed ? 2 : 12));
          await tester.pumpAndSettle();
          final list = tester
              .widget<ChatTimelineViewport>(find.byType(ChatTimelineViewport))
              .controller;
          list.jumpToLatest();
          await tester.pumpAndSettle();
          if (!atEnd) {
            await tester.dragFrom(
              Offset(200, size.height / 4),
              const Offset(0, 260),
            );
            await tester.pumpAndSettle();
          }

          final box = find.byKey(const ValueKey('composer-native-shell'));
          final full = tester.getSize(box).height;
          final row = find.byType(AssistantMessageWidget).last;
          final id = tester.widget<AssistantMessageWidget>(row).message.id;
          double top() => tester
              .getTopLeft(
                find.byWidgetPredicate(
                  (w) => w is AssistantMessageWidget && w.message.id == id,
                ),
              )
              .dy;
          var stands = top();
          late ({double pastEnd, double cursorBelow, double lineAbove}) seen;
          Future<void> staysFor(int frames) async {
            for (var frame = 0; frame < frames; frame++) {
              // As the frame is drawn, before anything that follows it.
              tester.binding.scheduleFrame();
              tester.binding.addPostFrameCallback((_) {
                final editor = tester.state<EditableTextState>(field);
                final draft = editor.renderEditable;
                final at = draft.offset as ScrollPosition;
                final cursor = draft
                    .getEndpointsForSelection(editor.textEditingValue.selection)
                    .first
                    .point
                    .dy;
                seen = (
                  pastEnd: at.pixels - at.maxScrollExtent,
                  cursorBelow: cursor - at.viewportDimension,
                  lineAbove: draft.preferredLineHeight - cursor,
                );
              });
              await tester.pump(const Duration(milliseconds: 16));
              expect(seen.pastEnd, lessThan(1), reason: 'frame $frame');
              expect(seen.cursorBelow, lessThan(1), reason: 'frame $frame');
              expect(seen.lineAbove, lessThan(1), reason: 'frame $frame');
              expect(top(), closeTo(stands, .5), reason: 'frame $frame');
            }
          }

          final prompt =
              container.read(openWebUiLivePromptProvider.notifier) as _Prompt;
          prompt.asks(asked);
          await staysFor(20);

          final card = tester.getRect(find.byType(ComposerPromptSurface));
          final bar = find
              .byType(FloatingAppBarButton)
              .evaluate()
              .map((it) => tester.getRect(find.byWidget(it.widget)).bottom)
              .reduce(math.max);
          expect(card.top, greaterThan(bar));
          // So does the button to the end of the chat, or it is away.
          final toLatest = find.descendant(
            of: find.byType(ChatScrollToLatestButton),
            matching: find.byType(AdaptiveTooltip),
          );
          if (toLatest.evaluate().isNotEmpty) {
            expect(tester.getRect(toLatest).top, greaterThanOrEqualTo(bar));
          }
          // Its beginning: at the largest text the title alone can need all there is.
          expect(
            find.text('Book the berth?').hitTestable(at: Alignment.topLeft),
            findsOneWidget,
          );
          final answers = [find.text('Approve'), find.text('Deny')];
          final all = find.byKey(SheetColumn.scrollKey);
          // A low window has no room for a row of pages, the text and the buttons.
          final crowded = what.contains('attached') && keyboard == 0;
          if (scale < 2 && !crowded) {
            for (final answer in answers) {
              expect(answer.hitTestable(), findsOneWidget);
            }
          } else if (!crowded) {
            // Too little room for them and the text: all of it scrolls, and a bar
            // says so.
            expect(
              find.ancestor(of: all, matching: find.byType(RawScrollbar)),
              paints..rrect(),
            );
            await tester.ensureVisible(answers.first);
            await tester.pump();
            expect(answers.first.hitTestable(), findsOneWidget);
          }
          // The draft gives what the card lacks up to the top bar, and no more.
          final held = tester.getSize(box).height;
          expect(
            held == full || _highest(tester, card) < bar + 24,
            isTrue,
            reason: 'the box $held of $full, the card $card',
          );
          if (asked > 1 && keyboard > 0 && scale < 2) {
            // Down to one line, and its buttons.
            expect(held, lessThan(110));
          }
          if (typed) {
            await tester.enterText(field, draft(5));
            await tester.pumpAndSettle();
            stands = top();
          }

          prompt.asks(null);
          await staysFor(20);
          expect(tester.getSize(box).height, typed ? greaterThan(full) : full);
          expect(tester.takeException(), isNull);
        });
      }
    }
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final (files, pages, scale) in [
      (0, 1, 1.0),
      (0, 12, 1.0),
      (0, 3, 3.1),
      (1, 0, 1.0),
      (1, 1, 1.0),
      (4, 0, 1.0),
      (1, 0, 3.1),
    ]) {
      testWidgets('what is attached while a card waits stays below the top bar and '
          'can be removed: $files files and $pages pages at $scale on '
          '${platform.name}', (tester) async {
        final container = await pumpPage(
          tester,
          platform,
          overrides: [openWebUiLivePromptProvider.overrideWith(_Prompt.new)],
        );
        container
            .read(activeConversationProvider.notifier)
            .set(
              Conversation(
                id: 'harbour',
                title: 'Harbour notes',
                createdAt: DateTime.utc(2026, 10),
                updatedAt: DateTime.utc(2026, 10),
              ),
            );
        final status = platform == TargetPlatform.iOS ? 59.0 : 24.0;
        tester.view
          ..viewInsets = const FakeViewPadding(bottom: 300)
          ..viewPadding = FakeViewPadding(top: status, bottom: 34)
          ..padding = FakeViewPadding(top: status);
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.enterText(find.byType(EditableText), 'A draft');
        (container.read(openWebUiLivePromptProvider.notifier) as _Prompt).asks(
          40,
        );
        await tester.pumpAndSettle();
        final attached = container.read(contextAttachmentsProvider.notifier);
        for (var i = 0; i < pages; i++) {
          attached.addWeb(
            displayName: 'Tide table $i',
            content: 'High water at six.',
            url: 'https://tides.example.test/$i',
          );
        }
        container.read(attachedFilesProvider.notifier).addUploaded([
          for (var i = 0; i < files; i++)
            FileUploadState(
              file: File('/ropes/rope$i.txt'),
              fileName: 'rope$i.txt',
              fileSize: 38,
              progress: 1,
              status: FileUploadStatus.completed,
              fileId: 'rope-$i',
            ),
        ]);
        await tester.pumpAndSettle();

        final bar = find
            .byType(FloatingAppBarButton)
            .evaluate()
            .map((it) => tester.getRect(find.byWidget(it.widget)).bottom)
            .reduce(math.max);
        Rect row() => tester.getRect(
          find
              .ancestor(
                of: find.byType(ComposerAttachments),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        if (scale > 2) {
          // Over the keyboard there may be no room for a whole row. Then there
          // is none until the keyboard has gone.
          expect(
            row().height,
            anyOf(
              0,
              greaterThan(
                tester.getSize(find.byType(AttachmentChip).last).height,
              ),
            ),
          );
          tester.view.viewInsets = FakeViewPadding.zero;
          await tester.pumpAndSettle();
        }
        final card = tester.getRect(find.byType(ComposerPromptSurface));
        // A whole row, not a part of a tile.
        final chip = tester.getRect(find.byType(AttachmentChip).last);
        expect(chip.top, greaterThan(_highest(tester, card)));
        expect(chip.bottom, lessThan(card.top));
        if (scale < 2) {
          for (final answer in ['Approve', 'Deny']) {
            expect(find.text(answer).hitTestable(), findsOneWidget);
          }
        }
        expect(_highest(tester, card), greaterThan(bar));
        expect(card.top, greaterThan(bar));
        // Each of them can be reached, the last one too.
        for (var left = files + pages; left > 0; left--) {
          final remove = find.descendant(
            of: find.byType(ComposerAttachments),
            matching: find.byIcon(Icons.close),
          );
          await tester.ensureVisible(remove.last);
          await tester.pump();
          expect(tester.getRect(remove.last).top, greaterThan(bar));
          await tester.tap(remove.last);
          await tester.pumpAndSettle();
        }
        expect(container.read(contextAttachmentsProvider), isEmpty);
        expect(container.read(attachedFilesProvider), isEmpty);
        expect(
          find.text('Book the berth?').hitTestable(at: Alignment.topLeft),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      'a file stands at the left edge, as a tile again once a card has '
      'gone, on ${platform.name}',
      (tester) async {
        final container = await pumpPage(
          tester,
          platform,
          overrides: [openWebUiLivePromptProvider.overrideWith(_Prompt.new)],
        );
        container
            .read(activeConversationProvider.notifier)
            .set(
              Conversation(
                id: 'harbour',
                title: 'Harbour notes',
                createdAt: DateTime.utc(2026, 10),
                updatedAt: DateTime.utc(2026, 10),
              ),
            );
        container.read(attachedFilesProvider.notifier).addUploaded([
          FileUploadState(
            file: File('/ropes/rope.txt'),
            fileName: 'rope.txt',
            fileSize: 38,
            progress: 1,
            status: FileUploadStatus.completed,
            fileId: 'rope',
          ),
        ]);
        await tester.pumpAndSettle();
        final size = find.text('38 B');
        final tile = tester.getRect(size);
        expect(tester.getRect(find.text('Attachments')).left, 16);
        expect(tile.left, lessThan(40));

        final prompt =
            container.read(openWebUiLivePromptProvider.notifier) as _Prompt;
        prompt.asks(40);
        await tester.pumpAndSettle();
        expect(size, findsNothing);
        expect(tester.getRect(find.byType(AttachmentChip)).left, 16);
        prompt.asks(null);
        await tester.pumpAndSettle();
        expect(tester.getRect(size), tile);
        expect(find.byType(AttachmentChip), findsNothing);
      },
    );
  }

  for (final (what, size, scale, shown) in [
    ('shared files that are still read', const Size(402, 874), 1.0, true),
    ('a file in a low window', const Size(400, 480), 1.0, true),
    // A part of a chip would only cost the card its title.
    ('a file in a low window', const Size(400, 480), 3.1, false),
  ]) {
    testWidgets(
      'under a card, $what at $scale: a whole row${shown ? '' : ' or none'}',
      (tester) async {
        final container = await pumpPage(
          tester,
          TargetPlatform.iOS,
          overrides: [openWebUiLivePromptProvider.overrideWith(_Prompt.new)],
        );
        container
            .read(activeConversationProvider.notifier)
            .set(
              Conversation(
                id: 'harbour',
                title: 'Harbour notes',
                createdAt: DateTime.utc(2026, 10),
                updatedAt: DateTime.utc(2026, 10),
              ),
            );
        tester.view
          ..physicalSize = size * tester.view.devicePixelRatio
          ..viewPadding = const FakeViewPadding(top: 59, bottom: 34)
          ..padding = const FakeViewPadding(top: 59);
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        (container.read(openWebUiLivePromptProvider.notifier) as _Prompt).asks(
          40,
        );
        if (what.startsWith('shared')) {
          container
              .read(sharedAttachmentImportStatusProvider.notifier)
              .set(
                const SharedAttachmentImportStatus(
                  expectedFileCount: 2,
                  isInProgress: true,
                ),
              );
        } else {
          container.read(attachedFilesProvider.notifier).addUploaded([
            FileUploadState(
              file: File('/ropes/rope.txt'),
              fileName: 'rope.txt',
              fileSize: 38,
              progress: 1,
              status: FileUploadStatus.completed,
              fileId: 'rope',
            ),
          ]);
        }
        // The sign that files are read goes on.
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        final bar = find
            .byType(FloatingAppBarButton)
            .evaluate()
            .map((it) => tester.getRect(find.byWidget(it.widget)).bottom)
            .reduce(math.max);
        final card = tester.getRect(find.byType(ComposerPromptSurface));
        expect(card.top, greaterThan(bar));
        final row = tester.getRect(
          find
              .ancestor(
                of: find.byType(ComposerAttachments),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        if (shown) {
          final chip = tester.getRect(find.byType(AttachmentChip));
          expect(chip.top, greaterThanOrEqualTo(row.top));
          expect(chip.bottom, lessThan(card.top));
          expect(row.top, greaterThan(bar));
        } else {
          expect(row.height, 0);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
}
