import 'dart:typed_data';

import 'package:conduit/features/chat/widgets/chat_send_flight.dart';
import 'package:conduit/features/chat/widgets/painted_when.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

final _scopeKey = GlobalKey<ChatSendFlightScopeState>();

final Finder _copy = find.byWidgetPredicate(
  (widget) => widget.runtimeType.toString() == '_FlightCopy',
);

Finder _bubble(String id) => find.byKey(ValueKey<String>('bubble-$id'));

final _sent = ChatSendFlightDraft();

/// Message ids a server gave in place of the ones minted on the device.
final _renamed = <String, String>{};

class _Harness extends StatefulWidget {
  const _Harness({
    required this.controller,
    required this.messages,
    this.disableAnimations = false,
    this.keyedById = true,
    this.painted,
    this.rows = 0,
    this.field = 0,
  });

  /// Another number builds the composer's field anew.
  final int field;

  final TextEditingController controller;
  final List<String> messages;
  final bool disableAnimations;

  /// Whether a bubble is built anew when its message's id changes.
  final bool keyedById;

  /// Another number builds every bubble anew.
  final int rows;

  /// Whether the transcript is painted.
  final bool Function()? painted;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  final FocusNode _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const style = TextStyle(fontSize: 16, color: Color(0xFF000000));
    return MediaQuery(
      data: MediaQueryData(
        size: const Size(400, 800),
        disableAnimations: widget.disableAnimations,
      ),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (context) => ChatSendFlightScope(
                key: _scopeKey,
                clipTop: 40,
                currentMessageId: (id) => _renamed[id] ?? id,
                child: Column(
                  children: [
                    Expanded(
                      child: PaintedWhen(
                        widget.painted,
                        child: ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: [
                            for (final (index, id) in widget.messages.indexed)
                              ChatSendFlightTarget(
                                key: widget.keyedById
                                    ? widget.rows == 0
                                          ? ValueKey<String>('bubble-$id')
                                          : ValueKey<String>(
                                              '${widget.rows}-$id',
                                            )
                                    : ValueKey<int>(index),
                                messageId: id,
                                child: Text('text of $id', style: style),
                              ),
                          ],
                        ),
                      ),
                    ),
                    ChatSendFlightSource(
                      key: ValueKey('field-${widget.field}'),
                      controller: widget.controller,
                      sent: _sent,
                      child: EditableText(
                        controller: widget.controller,
                        focusNode: _focus,
                        style: style,
                        cursorColor: const Color(0xFF000000),
                        backgroundCursorColor: const Color(0xFF808080),
                        maxLines: 4,
                        minLines: 1,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void main() {
  late TextEditingController controller;

  setUp(() {
    controller = TextEditingController(text: 'hello there');
    _sent.text = null;
    _renamed.clear();
  });
  tearDown(() => controller.dispose());

  /// Sends the composer's text as message [id], as the chat page does: the
  /// message is added and the flight launched in the same turn.
  Future<void> send(
    WidgetTester tester,
    String id, {
    required List<String> before,
    bool disableAnimations = false,
    String? sent,
  }) async {
    _sent.text = sent ?? controller.text;
    _scopeKey.currentState!.launch(id);
    await tester.pumpWidget(
      _Harness(
        controller: controller,
        messages: [...before, id],
        disableAnimations: disableAnimations,
      ),
    );
  }

  testWidgets('a composer send flies once into its bubble, then settles', (
    tester,
  ) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await send(tester, 'b', before: ['a']);
    await tester.pump(const Duration(milliseconds: 16));

    final scope = _scopeKey.currentState!;
    expect(scope.isActive, isTrue);
    expect(_copy, findsOneWidget);
    expect(tester.renderObject(_bubble('b')), paintsNothing);
    expect(tester.renderObject(_bubble('a')), paints..paragraph());
    expect(
      tester.renderObject(find.byType(ChatSendFlightSource)),
      paintsNothing,
    );

    await tester.pump(const Duration(milliseconds: 100));
    expect(_copy, findsOneWidget);
    expect(
      tester.renderObject(_copy),
      paints
        ..paragraph()
        ..paragraph(),
    );
    expect(tester.renderObject(_bubble('b')), paintsNothing);

    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(scope.isActive, isFalse);
    expect(_copy, findsNothing);
    expect(tester.renderObject(_bubble('b')), paints..paragraph());
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('the words stand where they were from the first frame, whether '
      'the field is emptied or its bubble is late', (tester) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    final field = tester.getTopLeft(find.byType(ChatSendFlightSource));
    _sent.text = controller.text;
    _scopeKey.currentState!.launch('b');
    controller.clear();
    for (final messages in [
      ['a'],
      ['a'],
      ['a', 'b'],
    ]) {
      await tester.pumpWidget(
        _Harness(controller: controller, messages: messages),
      );
      expect(
        tester.renderObject(_copy),
        paints..paragraph(offset: Offset.zero),
      );
      // Not over the emptied field's hint, until they take off.
      if (!messages.contains('b')) {
        expect(
          tester.renderObject(find.byType(ChatSendFlightSource)),
          paintsNothing,
        );
      }
      expect(
        tester.renderObject(_copy),
        paints..something((method, arguments) {
          if (method != #transform) return false;
          final at = Matrix4.fromFloat64List(arguments.single as Float64List);
          return at.getTranslation().x == field.dx &&
              at.getTranslation().y == field.dy;
        }),
      );
    }
    await tester.pump(const Duration(milliseconds: 16));
    expect(
      tester.renderObject(find.byType(ChatSendFlightSource)),
      paints..paragraph(),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(_copy, findsNothing);
    expect(tester.renderObject(_bubble('b')), paints..paragraph());
  });

  // The row is built anew when the list moves it, as the keyboard goes or a chat
  // is named by its server.
  testWidgets('the words are in one place in every frame, though the bubble is '
      'built anew in mid flight', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await send(tester, 'b', before: ['a']);
    var landed = false;
    for (var frame = 1; frame <= 70; frame++) {
      // In the bubble's old place for ten frames, then in another list row.
      await tester.pumpWidget(
        _Harness(
          controller: controller,
          messages: const ['a', 'b'],
          rows: frame < 10
              ? 0
              : frame < 20
              ? 1
              : 2,
        ),
        duration: const Duration(milliseconds: 16),
      );
      final bubble = isPainted(tester.renderObject(find.text('text of b')));
      expect(
        _scopeKey.currentState!.showsCopy,
        isNot(bubble),
        reason: 'frame $frame, bubble: $bubble',
      );
      // Once in it, they stay.
      expect(bubble || !landed, isTrue, reason: 'frame $frame');
      landed = bubble;
      expect(
        tester.getSemantics(find.text('text of b')).label,
        'text of b',
        reason: 'frame $frame',
      );
    }
    expect(landed, isTrue);
    semantics.dispose();
  });

  testWidgets('the hint stays out of the words that stand, though the field is '
      'built anew as it is emptied', (tester) async {
    final field = find.byType(EditableText);
    await tester.pumpWidget(_Harness(controller: controller, messages: []));
    _sent.lift(controller.text);
    controller.clear();
    await tester.pumpWidget(
      _Harness(controller: controller, messages: [], field: 1),
    );
    for (var frame = 0; frame < 3; frame++) {
      expect(_scopeKey.currentState!.showsCopy, isTrue);
      expect(isPainted(tester.renderObject<RenderBox>(field)), isFalse);
      await tester.pump(const Duration(milliseconds: 16));
    }

    _sent.settle();
    await tester.pump();
    await tester.pump();
    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(isPainted(tester.renderObject<RenderBox>(field)), isTrue);
  });

  testWidgets('words typed anew where the old ones still stand take their '
      'place', (tester) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    _sent.text = controller.text;
    _scopeKey.currentState!.launch('b');
    controller.clear();
    await tester.pump();
    expect(_copy, findsOneWidget);
    controller.text = 'next';
    await tester.pump();
    expect(_copy, findsNothing);
    expect(
      tester.renderObject(find.byType(ChatSendFlightSource)),
      paints..paragraph(),
    );
    await tester.pumpWidget(
      _Harness(controller: controller, messages: ['a', 'b']),
    );
    expect(tester.renderObject(_bubble('b')), paints..paragraph());
  });

  testWidgets('a flight waits for a bubble that is not painted yet', (
    tester,
  ) async {
    var painted = false;
    late StateSetter rebuild;
    Widget host(List<String> messages) => StatefulBuilder(
      builder: (context, setState) {
        rebuild = setState;
        return _Harness(
          controller: controller,
          messages: messages,
          painted: painted ? null : () => false,
        );
      },
    );
    await tester.pumpWidget(host(['a']));
    _sent.text = controller.text;
    _scopeKey.currentState!.launch('b');
    await tester.pumpWidget(host(['a', 'b']));
    for (var frame = 0; frame < 5; frame++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(_copy, findsOneWidget, reason: 'frame $frame');
      expect(
        tester.renderObject(_copy),
        paintsExactlyCountTimes(#drawParagraph, 1),
      );
    }
    rebuild(() => painted = true);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 100));
    // Both texts, one fading into the other: it flies.
    expect(
      tester.renderObject(_copy),
      paintsExactlyCountTimes(#drawParagraph, 2),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(_copy, findsNothing);
  });

  testWidgets('the field shows new text typed while the old text flies', (
    tester,
  ) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: []));
    await send(tester, 'b', before: []);
    await tester.pump(const Duration(milliseconds: 16));
    final field = tester.renderObject(find.byType(ChatSendFlightSource));
    expect(field, paintsNothing);

    controller.text = 'next';
    await tester.pump();
    expect(field, paints..paragraph());
    await tester.pump(const Duration(seconds: 2));
  });

  /// The field paints its text.
  Future<void> expectFieldShows(WidgetTester tester, bool shows) async {
    await tester.pump();
    final field = tester.renderObject(find.byType(ChatSendFlightSource));
    expect(field, shows ? (paints..paragraph()) : paintsNothing);
  }

  Future<void> sendAndLand(WidgetTester tester) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await send(tester, 'b', before: ['a']);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(_copy, findsNothing);
  }

  testWidgets('a landed text stays out of the field until its send ends', (
    tester,
  ) async {
    await sendAndLand(tester);
    await expectFieldShows(tester, false);

    _sent.settle();
    await expectFieldShows(tester, true);
  });

  testWidgets('a landed text stays gone once the field is cleared', (
    tester,
  ) async {
    await sendAndLand(tester);
    controller.clear();
    await tester.pump();
    controller.text = 'hello there';
    await expectFieldShows(tester, true);
  });

  testWidgets('a tap on the field after a landing shows its text', (
    tester,
  ) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    // The caret is already where the later tap lands, so that tap changes
    // nothing in the field.
    final spot = tester.getCenter(find.byType(ChatSendFlightSource));
    await tester.tapAt(spot);
    await tester.pump();
    await send(tester, 'b', before: ['a']);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(seconds: 2));
    await expectFieldShows(tester, false);

    await tester.tapAt(spot);
    await expectFieldShows(tester, true);
  });

  testWidgets('typing after a landing shows the field at once', (tester) async {
    await sendAndLand(tester);
    controller.text = 'hello there!';
    await expectFieldShows(tester, true);
  });

  testWidgets('a send that ends while its text flies gives it back', (
    tester,
  ) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await send(tester, 'b', before: ['a']);
    await tester.pump(const Duration(milliseconds: 16));
    _sent.settle();
    await expectFieldShows(tester, false);

    await tester.pump(const Duration(seconds: 2));
    await expectFieldShows(tester, true);
  });

  for (final keyedById in [true, false]) {
    testWidgets('a flight carries on when the server renames its message '
        '(keyed by id: $keyedById)', (tester) async {
      await tester.pumpWidget(
        _Harness(controller: controller, messages: ['a'], keyedById: keyedById),
      );
      _sent.text = controller.text;
      _scopeKey.currentState!.launch('b');
      await tester.pumpWidget(
        _Harness(
          controller: controller,
          messages: ['a', 'b'],
          keyedById: keyedById,
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(_copy, findsOneWidget);

      _renamed['b'] = 'server-b';
      await tester.pumpWidget(
        _Harness(
          controller: controller,
          messages: ['a', 'server-b'],
          keyedById: keyedById,
        ),
      );
      await tester.pump(const Duration(milliseconds: 16));

      final scope = _scopeKey.currentState!;
      expect(scope.isActive, isTrue);
      expect(_copy, findsOneWidget);
      expect(
        tester.renderObject(find.byType(ChatSendFlightTarget).last),
        paintsNothing,
      );

      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(scope.isActive, isFalse);
      expect(
        tester.renderObject(find.byType(ChatSendFlightTarget).last),
        paints..paragraph(),
      );
    });
  }

  testWidgets('reduced motion starts no flight', (tester) async {
    await tester.pumpWidget(
      _Harness(
        controller: controller,
        messages: ['a'],
        disableAnimations: true,
      ),
    );
    await send(tester, 'b', before: ['a'], disableAnimations: true);
    await tester.pump(const Duration(milliseconds: 16));

    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(_copy, findsNothing);
    expect(tester.renderObject(_bubble('b')), paints..paragraph());
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('with reduced motion the words stand until their bubble is there', (
    tester,
  ) async {
    _Harness page(List<String> messages) => _Harness(
      controller: controller,
      messages: messages,
      disableAnimations: true,
    );
    await tester.pumpWidget(page(['a']));
    _sent.lift(controller.text);
    controller.clear();
    for (var frame = 0; frame < 40; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.renderObject(_copy), paints..paragraph());
    }
    _scopeKey.currentState!.launch('b');
    await tester.pumpWidget(page(['a', 'b']));
    expect(tester.renderObject(_bubble('b')), paints..paragraph());
    expect(_scopeKey.currentState!.isActive, isFalse);
    await tester.pump();
    expect(_copy, findsNothing);
  });

  testWidgets('a message that arrives another way starts no flight', (
    tester,
  ) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await tester.pumpWidget(
      _Harness(controller: controller, messages: ['a', 'b']),
    );
    await tester.pump(const Duration(milliseconds: 16));

    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(_copy, findsNothing);
    expect(tester.renderObject(_bubble('b')), paints..paragraph());
  });

  testWidgets('a draft typed after the send does not fly', (tester) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    final sent = controller.text;
    controller.text = '$sent and a newer thought';
    await send(tester, 'b', before: ['a'], sent: sent);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(_copy, findsNothing);
  });

  testWidgets('a page that never sent leaves cleanly', (tester) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('a send whose bubble never shows is dropped', (tester) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    _sent.text = controller.text;
    _scopeKey.currentState!.launch('elsewhere');
    for (var frame = 0; frame <= 30; frame++) {
      await tester.pump();
    }

    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(_copy, findsNothing);
    expect(
      tester.renderObject(find.byType(ChatSendFlightSource)),
      paints..paragraph(),
    );
  });

  testWidgets('switching chat mid-flight ends it with nothing left behind', (
    tester,
  ) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await send(tester, 'b', before: ['a']);
    await tester.pump(const Duration(milliseconds: 50));
    expect(_copy, findsOneWidget);

    await tester.pumpWidget(
      _Harness(controller: controller, messages: ['other']),
    );
    await tester.pump();

    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(_copy, findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
    expect(
      tester.renderObject(find.byType(ChatSendFlightSource)),
      paints..paragraph(),
    );
  });

  testWidgets('disposing the page mid-flight leaves nothing ticking', (
    tester,
  ) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await send(tester, 'b', before: ['a']);
    await tester.pump(const Duration(milliseconds: 50));
    expect(_copy, findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    expect(_copy, findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('a drag on the transcript ends the flight', (tester) async {
    await tester.pumpWidget(_Harness(controller: controller, messages: ['a']));
    await send(tester, 'b', before: ['a']);
    await tester.pump(const Duration(milliseconds: 50));
    expect(_copy, findsOneWidget);

    await tester.drag(find.byType(ListView), const Offset(0, 40));
    await tester.pump();

    expect(_scopeKey.currentState!.isActive, isFalse);
    expect(_copy, findsNothing);
    expect(tester.renderObject(_bubble('b')), paints..paragraph());
    await expectFieldShows(tester, false);
    _sent.settle();
    await expectFieldShows(tester, true);
    await tester.pumpAndSettle();
  });
}
