import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_draft_queue_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart';
import 'package:conduit_core/features/hermes/providers/hermes_chat_queue_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final en = lookupAppLocalizations(const Locale('en'));

  group("a Hermes Desktop chat's gateway queue", () {
    testWidgets('shows in the Queued row, and its sheet offers Edit only '
        'where the gateway takes new words, and Delete', (tester) async {
      await _pumpHermesQueue(tester);

      expect(find.text(en.queuedDraftsCount(2)), findsOneWidget);
      expect(find.text('Then list the ferry times'), findsOneWidget);
      await _openHermesSheet(tester);

      expect(find.byKey(const Key('hermes-queued-edit-adm-2')), findsOneWidget);
      expect(find.byKey(const Key('hermes-queued-edit-adm-3')), findsNothing);
      expect(
        find.byKey(const Key('hermes-queued-delete-adm-3')),
        findsOneWidget,
      );
      expect(find.text(en.queuedDraftSendNow), findsNothing);
      expect(find.text(en.hermesQueueEditMovesLast), findsOneWidget);
    });

    testWidgets('its sheet closes for a tapped notification, but not while a '
        'message is edited', (tester) async {
      await _pumpHermesQueue(tester);
      await _openHermesSheet(tester);
      await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
      await tester.pumpAndSettle();
      final editor = find.byKey(const Key('hermes-queued-editor-adm-2'));
      await tester.enterText(editor, 'Evening ferry times');
      expect(NavigationService.closeOverChat(), isFalse);
      await tester.pumpAndSettle();
      expect(find.text('Evening ferry times'), findsOneWidget);

      await tester.tap(find.text(en.cancel));
      await tester.pumpAndSettle();
      expect(NavigationService.closeOverChat(), isTrue);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
      expect(_container(tester).read(composerTextInsertionProvider), isNull);
    });

    for (final (atOnce, outcome) in [
      (true, HermesQueueOutcome.done),
      (true, HermesQueueOutcome.unknown),
      (true, HermesQueueOutcome.started),
      (false, HermesQueueOutcome.done),
    ]) {
      testWidgets('Save ${atOnce ? 'closes the editor at once' : 'waits for '
          'Hermes while that is out of reach'}, and ${outcome.name} '
          '${outcome == HermesQueueOutcome.done ? 'leaves it closed' : 'brings '
              'it back with the words'}', (tester) async {
        final queue = await _pumpHermesQueue(tester);
        queue.showsEditsAtOnce = atOnce;
        _showComposer(tester, holdsText: true);
        await _openHermesSheet(tester);
        final edit = find.byKey(const Key('hermes-queued-edit-adm-2'));
        final editor = find.byKey(const Key('hermes-queued-editor-adm-2'));
        await tester.tap(edit);
        await tester.pumpAndSettle();
        await tester.enterText(editor, 'Evening ferry times');
        final held = queue.editHeld = Completer();
        await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
        await tester.pump();
        expect(editor, atOnce ? findsNothing : findsOneWidget);
        if (atOnce) {
          // One at a time: what this one comes to needs the editor.
          await tester.tap(edit);
          await tester.pump();
          expect(editor, findsNothing);
        }

        held.complete((outcome: outcome, submissionId: 'edit-1'));
        await tester.pumpAndSettle();
        final back = outcome != HermesQueueOutcome.done;
        expect(editor, back ? findsOneWidget : findsNothing);
        expect(
          find.text('Evening ferry times'),
          back ? findsOneWidget : findsNothing,
        );
      });
    }

    // The same words saved again are the same edit, under its id; other
    // words are a new edit, or Hermes would answer for the first.
    for (final (words, id) in [
      ('Evening ferry times', 'edit-1'),
      ('Morning ferry times', null),
    ]) {
      testWidgets('an edit Hermes did not answer stays open, and saving '
          '"$words" again goes under ${id ?? 'a new id'}', (tester) async {
        final queue = await _pumpHermesQueue(tester);
        await _openHermesSheet(tester);
        await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          'Evening ferry times',
        );

        queue.editAnswer = HermesQueueOutcome.unknown;
        await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
        await tester.pumpAndSettle();
        expect(find.text(en.hermesQueueEditUnknown), findsOneWidget);
        expect(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          findsOneWidget,
        );

        await tester.enterText(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          words,
        );
        queue.editAnswer = HermesQueueOutcome.done;
        await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
        await tester.pumpAndSettle();
        expect(queue.edits, [
          ('adm-2', 'Evening ferry times', null),
          ('adm-2', words, id),
        ]);
        expect(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          findsNothing,
        );
      });
    }

    for (final (outcome, notice, copy) in [
      (HermesQueueOutcome.started, en.hermesQueueEditStarted, null),
      (HermesQueueOutcome.gone, en.hermesQueueEditGone, null),
      (HermesQueueOutcome.unsupported, en.hermesQueueEditUnsupported, null),
      (HermesQueueOutcome.started, null, en.hermesQueueEditStartedCopy),
      (HermesQueueOutcome.gone, null, en.hermesQueueEditGoneCopy),
      (HermesQueueOutcome.unsupported, null, en.hermesQueueEditUnsupportedCopy),
    ]) {
      final where = copy == null
          ? 'an empty message box'
          : 'the editor, to copy,';
      testWidgets('an edit Hermes did not use (${outcome.name}) puts the '
          'words in $where and says why', (tester) async {
        final queue = await _pumpHermesQueue(tester);
        final copied = _copies(tester);
        _showComposer(tester, holdsText: copy != null);
        await _openHermesSheet(tester);
        await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          'Evening ferry times',
        );

        queue.editAnswer = outcome;
        await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
        await tester.pumpAndSettle();

        final given = _container(tester).read(composerTextInsertionProvider);
        if (copy != null) {
          expect(given, isNull);
          expect(find.text(copy), findsOneWidget);
          await tester.tap(find.byKey(const Key('hermes-queued-copy-adm-2')));
          await tester.pumpAndSettle();
          expect(copied, ['Evening ferry times']);
          return;
        }
        expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
        expect(find.text(notice!), findsOneWidget);
        expect(given?.text, 'Evening ferry times');
        expect(given?.targetId, chatComposerTextInsertionTargetId);
      });
    }

    for (final (outcome, notice) in [
      (HermesQueueOutcome.done, null),
      (HermesQueueOutcome.started, en.hermesQueueRemoveStarted),
      (HermesQueueOutcome.gone, en.hermesQueueRemoveGone),
      (HermesQueueOutcome.unknown, en.hermesQueueRemoveUnknown),
    ]) {
      testWidgets('a delete says what Hermes did (${outcome.name})', (
        tester,
      ) async {
        final queue = await _pumpHermesQueue(tester);
        await _openHermesSheet(tester);

        queue.removeAnswer = outcome;
        await tester.tap(find.byKey(const Key('hermes-queued-delete-adm-3')));
        await tester.pumpAndSettle();

        expect(queue.removals, ['adm-3']);
        for (final text in [
          en.hermesQueueRemoveStarted,
          en.hermesQueueRemoveGone,
          en.hermesQueueRemoveUnknown,
        ]) {
          expect(
            find.text(text),
            text == notice ? findsOneWidget : findsNothing,
          );
        }
      });
    }

    for (final (takesBack, holdsText) in [
      (true, false),
      (false, false),
      (false, true),
    ]) {
      testWidgets('a deleted message can be undone${takesBack ? '' : ', and '
          'one Hermes does not take back is ${holdsText ? 'there to copy' : 'in '
              'the message box'}'}', (tester) async {
        final queue = await _pumpHermesQueue(tester)
          ..takesBack = takesBack;
        _showComposer(tester, holdsText: holdsText);
        await _openHermesSheet(tester);
        await tester.tap(find.byKey(const Key('hermes-queued-delete-adm-2')));
        await tester.pumpAndSettle();
        // Over the list, which is still open.
        expect(find.text(en.queuedDraftRemoved).hitTestable(), findsOneWidget);
        check(queue.restored).isEmpty();
        await tester.tap(find.text(en.queuedDraftUndo));
        await tester.pumpAndSettle();
        check(queue.restored).deepEquals(['Then list the ferry times']);

        final failed = find.text(en.namedActionFailed(en.queuedDraftUndo));
        expect(
          failed.hitTestable(),
          takesBack ? findsNothing : findsOneWidget,
        );
        check(
          _container(tester).read(composerTextInsertionProvider)?.text,
        ).equals(takesBack || holdsText ? null : 'Then list the ferry times');
        expect(
          find.text(en.copy),
          !takesBack && holdsText ? findsOneWidget : findsNothing,
        );
        if (!takesBack && holdsText) {
          await tester.tap(find.text(en.close));
        }
        await tester.pumpAndSettle(const Duration(seconds: 10));
      });
    }

    for (final saving in [false, true]) {
      testWidgets('words Hermes does not take back leave the message box to the '
          'ones being ${saving ? 'saved' : 'edited'}', (tester) async {
        final queue = await _pumpHermesQueue(tester)
          ..takesBack = false;
        _showComposer(tester, holdsText: false);
        final copied = _copies(tester);
        await _openHermesSheet(tester);
        await tester.tap(find.byKey(const Key('hermes-queued-delete-adm-2')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          'Evening ferry times',
        );
        final held = queue.editHeld = Completer();
        if (saving) {
          await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(en.queuedDraftUndo));
        await tester.pumpAndSettle();
        expect(
          find.text(en.namedActionFailed(en.queuedDraftUndo)),
          findsOneWidget,
        );
        await tester.tap(find.text(en.copy));
        await tester.pumpAndSettle();
        check(copied).deepEquals(['Then list the ferry times']);
        check(_container(tester).read(composerTextInsertionProvider)).isNull();

        // The sheet is closed, and nobody answers the save.
        NavigationService.chatNavigatorKey.currentState!.pop();
        await tester.pumpAndSettle();
        if (saving) held.complete(null);
        await tester.pumpAndSettle(const Duration(seconds: 10));
        check(
          _container(tester).read(composerTextInsertionProvider)?.text,
        ).equals('Evening ferry times');
      });
    }

    testWidgets('the last one deleted closes the list, and can be undone '
        'after it', (tester) async {
      final queue = await _pumpHermesQueue(tester);
      await _openHermesSheet(tester);
      queue.leaves = ['adm-3', 'adm-2'];
      await tester.tap(find.byKey(const Key('hermes-queued-delete-adm-3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('hermes-queued-delete-adm-2')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
      await tester.tap(find.text(en.queuedDraftUndo).hitTestable());
      await tester.pumpAndSettle();
      check(queue.restored).deepEquals(['Then list the ferry times']);
    });

    testWidgets('a deleted message that can be more than its words offers no '
        'Undo', (tester) async {
      await _pumpHermesQueue(tester);
      await _openHermesSheet(tester);
      await tester.tap(find.byKey(const Key('hermes-queued-delete-adm-3')));
      await tester.pumpAndSettle();
      expect(find.text(en.queuedDraftUndo), findsNothing);
    });

    for (final (way, dismiss)
        in <(String, Future<void> Function(WidgetTester))>[
          ('a tap outside it', (tester) => tester.tapAt(const Offset(20, 20))),
          (
            'Back',
            (_) => NavigationService.chatNavigatorKey.currentState!.maybePop(),
          ),
        ]) {
      testWidgets('dismissing the sheet with $way gives words being edited '
          'back to an empty message box', (tester) async {
        await _pumpHermesQueue(tester);
        await _openHermesSheet(tester);
        await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          'Evening ferry times',
        );

        await dismiss(tester);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
        final given = _container(tester).read(composerTextInsertionProvider);
        expect(given?.text, 'Evening ferry times');
        expect(given?.onlyIntoEmpty, isTrue);
      });
    }

    testWidgets('an edit Hermes did not use, answered after the sheet was '
        'dismissed, still puts the words in the message box and says why', (
      tester,
    ) async {
      final queue = await _pumpHermesQueue(tester);
      final given = <ComposerTextInsertion>[];
      _container(tester).listen(composerTextInsertionProvider, (_, next) {
        if (next != null) given.add(next);
      });
      await _openHermesSheet(tester);
      await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('hermes-queued-editor-adm-2')),
        'Evening ferry times',
      );
      final held = queue.editHeld = Completer<HermesQueueEditResult?>();
      await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
      await tester.pump();

      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
      held.complete((
        outcome: HermesQueueOutcome.started,
        submissionId: 'edit-1',
      ));
      await tester.pumpAndSettle();

      expect(find.text(en.hermesQueueEditStarted), findsOneWidget);
      expect(
        [for (final insertion in given) insertion.text],
        ['Evening ferry times'],
      );
      expect(given.single.onlyIntoEmpty, isFalse);
    });

    for (final (why, outcome, notice, away) in [
      for (final (outcome, notice) in [
        (HermesQueueOutcome.gone, en.hermesQueueEditGoneCopy),
        (HermesQueueOutcome.unknown, en.hermesQueueEditUnknown),
      ])
        (
          'a full message box',
          outcome,
          notice,
          (WidgetTester tester) {
            _showComposer(tester, holdsText: true);
          },
        ),
      (
        'another chat',
        HermesQueueOutcome.gone,
        en.hermesQueueEditGoneCopy,
        (WidgetTester tester) {
          _container(tester).read(_openHermesChat.notifier).open('stored-2');
        },
      ),
    ]) {
      testWidgets('an edit Hermes did not use (${outcome.name}), answered after '
          'the sheet was dismissed, over $why, offers the words to copy', (tester) async {
        final queue = await _pumpHermesQueue(tester);
        final copied = _copies(tester);
        await _openHermesSheet(tester);
        await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          'Evening ferry times',
        );
        final held = queue.editHeld = Completer<HermesQueueEditResult?>();
        await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
        await tester.pump();
        await tester.tapAt(const Offset(20, 20));
        await tester.pumpAndSettle();
        away(tester);
        held.complete((outcome: outcome, submissionId: 'e-1'));
        await tester.pumpAndSettle();

        expect(_container(tester).read(composerTextInsertionProvider), isNull);
        // Nothing else holds the words: they stay until closed, not for
        // a notice's few seconds.
        await tester.pump(const Duration(minutes: 1));
        expect(find.text(notice), findsOneWidget);
        expect(find.text('Evening ferry times'), findsOneWidget);
        await tester.tap(find.text(en.copy));
        await tester.pump();
        expect(copied, ['Evening ferry times']);
      });
    }

    // The pop has begun but the sheet is still on its way out (its exit
    // animation) when Hermes answers a save: as to a closed sheet.
    for (final (outcome, notice, intoEmpty)
        in <(HermesQueueOutcome?, String?, bool?)>[
          (HermesQueueOutcome.started, en.hermesQueueEditStarted, false),
          (HermesQueueOutcome.gone, en.hermesQueueEditGone, false),
          (
            HermesQueueOutcome.unsupported,
            en.hermesQueueEditUnsupported,
            false,
          ),
          (HermesQueueOutcome.unknown, en.hermesQueueEditUnknown, false),
          // Another Hermes connection answered nothing.
          (null, null, true),
          // Saved: nothing comes back.
          (HermesQueueOutcome.done, null, null),
        ]) {
      testWidgets('a save answered (${outcome?.name ?? 'by no one'}) while '
          'the dismissed sheet is still leaving is answered as to a closed '
          'sheet', (tester) async {
        final queue = await _pumpHermesQueue(tester);
        final given = <ComposerTextInsertion>[];
        _container(tester).listen(composerTextInsertionProvider, (_, next) {
          if (next != null) given.add(next);
        });
        await _openHermesSheet(tester);
        await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('hermes-queued-editor-adm-2')),
          'Evening ferry times',
        );
        final held = queue.editHeld = Completer<HermesQueueEditResult?>();
        await tester.tap(find.byKey(const Key('hermes-queued-save-adm-2')));
        await tester.pump();

        await tester.tapAt(const Offset(20, 20));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const Key('hermes-queue-sheet')), findsOneWidget);
        held.complete(
          outcome == null ? null : (outcome: outcome, submissionId: 'edit-1'),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
        for (final text in [
          en.hermesQueueEditStarted,
          en.hermesQueueEditGone,
          en.hermesQueueEditUnsupported,
        ]) {
          expect(
            find.text(text),
            text == notice ? findsOneWidget : findsNothing,
          );
        }
        expect(
          [
            for (final insertion in given)
              (insertion.text, insertion.onlyIntoEmpty),
          ],
          [if (intoEmpty != null) ('Evening ferry times', intoEmpty)],
        );
      });
    }

    testWidgets('a sheet dismissed by a tap outside, then closing itself on '
        'its way out, closes only itself', (tester) async {
      await _pumpHermesQueue(tester);
      final navigator = tester.state<NavigatorState>(
        find.byType(Navigator).first,
      );
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(
              body: Column(
                children: [Text('Weekend chat'), ChatDraftQueueRow()],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openHermesSheet(tester);

      await tester.tapAt(const Offset(20, 20));
      await tester.pump();
      // Another chat comes on screen while the sheet is still leaving.
      _container(tester).read(_openHermesChat.notifier).open(null);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
      expect(find.text('Weekend chat'), findsOneWidget);
    });

    testWidgets('another chat on screen closes the sheet, and words being '
        'edited go back to an empty message box', (tester) async {
      await _pumpHermesQueue(tester);
      await _openHermesSheet(tester);
      await tester.tap(find.byKey(const Key('hermes-queued-edit-adm-2')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('hermes-queued-editor-adm-2')),
        'Evening ferry times',
      );

      _container(tester).read(_openHermesChat.notifier).open(null);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('hermes-queue-sheet')), findsNothing);
      expect(find.byKey(const Key('chat-draft-queue-row')), findsNothing);
      final given = _container(tester).read(composerTextInsertionProvider);
      expect(given?.text, 'Evening ferry times');
      expect(given?.onlyIntoEmpty, isTrue);
    });
  });
}

/// A gateway's queue for `stored-1`, as the core lists it, answering each
/// edit and removal with the outcome a test sets.
final class _FakeHermesQueue extends HermesChatQueueController {
  _FakeHermesQueue(super.storedId);

  HermesQueueOutcome editAnswer = HermesQueueOutcome.done;

  /// When set, an edit answers only once the test completes it.
  Completer<HermesQueueEditResult?>? editHeld;
  HermesQueueOutcome removeAnswer = HermesQueueOutcome.done;

  /// Where false, Hermes is out of reach.
  @override
  bool showsEditsAtOnce = true;
  final edits = <(String, String, String?)>[];
  final removals = <String>[];

  /// Those a removal takes off the list.
  List<String> leaves = const [];

  /// What Undo queued again, and whether Hermes takes it.
  final restored = <String>[];
  bool takesBack = true;

  @override
  Future<bool> Function()? undoOf(HermesQueuedTurn turn) => turn.editable
      ? () async {
          restored.add(turn.text);
          return takesBack;
        }
      : null;

  @override
  List<HermesQueuedTurn>? build() => const [
    HermesQueuedTurn(
      id: 'adm-2',
      text: 'Then list the ferry times',
      editable: true,
    ),
    HermesQueuedTurn(id: 'adm-3', text: 'And the parking'),
  ];

  @override
  Future<HermesQueueEditResult?> edit(
    String turnId,
    String text, {
    String? submissionId,
  }) async {
    edits.add((turnId, text, submissionId));
    if (editHeld case final held?) return held.future;
    return (outcome: editAnswer, submissionId: submissionId ?? 'edit-1');
  }

  @override
  Future<HermesQueueOutcome?> remove(String turnId) async {
    removals.add(turnId);
    if (leaves.contains(turnId)) {
      state = [
        for (final turn in state!)
          if (turn.id != turnId) turn,
      ];
    }
    return removeAnswer;
  }
}

/// The Hermes session the open chat shows a queue for.
final _openHermesChat = NotifierProvider<_OpenHermesChat, String?>(
  _OpenHermesChat.new,
);

final class _OpenHermesChat extends Notifier<String?> {
  @override
  String? build() => 'stored-1';

  void open(String? storedId) => state = storedId;
}

/// What is put on the clipboard from now on.
List<String?> _copies(WidgetTester tester) {
  final copied = <String?>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      copied.add((call.arguments as Map)['text'] as String?);
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

/// The chat's message box, holding text or not.
void _showComposer(WidgetTester tester, {required bool holdsText}) =>
    _container(tester)
        .read(composerTextInsertionProvider.notifier)
        .showComposer(chatComposerTextInsertionTargetId, () => holdsText);

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(ChatDraftQueueRow)));

/// The Queued row of a Hermes Desktop chat whose gateway queued two
/// messages, the first editable.
Future<_FakeHermesQueue> _pumpHermesQueue(WidgetTester tester) async {
  late _FakeHermesQueue queue;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        activeChatDraftQueueProvider.overrideWithValue(null),
        hermesApiServiceProvider.overrideWithValue(null),
        hermesOpenChatQueueIdProvider.overrideWith(
          (ref) => ref.watch(_openHermesChat),
        ),
        hermesChatQueueProvider.overrideWith2(
          (storedId) => queue = _FakeHermesQueue(storedId),
        ),
      ],
      child: MaterialApp(
        navigatorKey: NavigationService.navigatorKey,
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        // The chat's page and its sheets are on a navigator of their own.
        home: Navigator(
          key: NavigationService.chatNavigatorKey,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => const Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatDraftQueueRow(),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return queue;
}

Future<void> _openHermesSheet(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('chat-draft-queue-row')));
  await tester.pumpAndSettle();
  expect(find.byKey(const Key('hermes-queue-sheet')), findsOneWidget);
}
