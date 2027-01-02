import 'dart:ui' show CheckedState, Tristate;

import 'package:flutter/rendering.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

/// What a screen reader stops at, in its order: each element with words or with
/// something to do. Off the screen counts only with [hidden].
List<SemanticsData> screenReaderStops(
  WidgetTester tester, {
  bool hidden = false,
}) {
  final stops = <SemanticsData>[];
  void visit(SemanticsNode node) {
    final data = node.getSemanticsData();
    final presses =
        data.hasAction(SemanticsAction.tap) ||
        data.hasAction(SemanticsAction.increase);
    final routeAlone = data.flagsCollection.scopesRoute;
    if ((hidden || !data.flagsCollection.isHidden) &&
        !routeAlone &&
        (presses ||
            data.label.isNotEmpty ||
            data.value.isNotEmpty ||
            data.tooltip.isNotEmpty)) {
      stops.add(data);
    }
    if (node.mergeAllDescendantsIntoThisNode) return;
    node
        .debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)
        .forEach(visit);
  }

  visit(tester.binding.pipelineOwner.semanticsOwner!.rootSemanticsNode!);
  return stops;
}

/// What TalkBack can stop at, words or not: Flutter's Android side gives it each
/// element with words, with a press, or with one of these states
/// (`AccessibilityBridge.FOCUSABLE_FLAGS`).
List<SemanticsData> androidStops(WidgetTester tester) {
  final stops = <SemanticsData>[];
  void visit(SemanticsNode node) {
    final data = node.getSemanticsData();
    final flags = data.flagsCollection;
    final states =
        flags.isEnabled != Tristate.none ||
        flags.isToggled != Tristate.none ||
        flags.isFocused != Tristate.none ||
        flags.isChecked != CheckedState.none ||
        flags.isSelected == Tristate.isTrue ||
        flags.isTextField ||
        flags.isSlider;
    if (!flags.isHidden &&
        !flags.scopesRoute &&
        (states ||
            data.hasAction(SemanticsAction.tap) ||
            data.label.isNotEmpty ||
            data.value.isNotEmpty ||
            data.tooltip.isNotEmpty)) {
      stops.add(data);
    }
    if (node.mergeAllDescendantsIntoThisNode) return;
    node
        .debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)
        .forEach(visit);
  }

  visit(tester.binding.pipelineOwner.semanticsOwner!.rootSemanticsNode!);
  return stops;
}

/// A screen reader asks the list on screen for its next page. Says how far it
/// went.
Future<double> screenReaderNextPage(WidgetTester tester) async {
  final owner = tester.binding.pipelineOwner.semanticsOwner!;
  SemanticsNode? list(List<SemanticsAction> actions) {
    SemanticsNode? found;
    bool visit(SemanticsNode node) {
      if (actions.any(node.getSemanticsData().hasAction)) found = node;
      node.visitChildren(visit);
      return true;
    }

    visit(owner.rootSemanticsNode!);
    return found;
  }

  final node = list([SemanticsAction.scrollUp])!;
  final before = node.getSemanticsData().scrollPosition!;
  owner.performAction(node.id, SemanticsAction.scrollUp);
  await tester.pumpAndSettle();
  // At its end it only goes back.
  final after = list([SemanticsAction.scrollUp, SemanticsAction.scrollDown])!;
  return after.getSemanticsData().scrollPosition! - before;
}
