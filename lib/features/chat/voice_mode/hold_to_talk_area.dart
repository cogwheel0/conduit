import 'package:conduit_core/voice/hold_to_talk.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

export 'package:conduit_core/voice/hold_to_talk.dart';

/// Where the finger is that holds a microphone button to talk.
enum HoldToTalkTouch { none, onButton, beside }

/// The touch on the call's microphone button, for the line that says what
/// letting go will do.
final callHoldTouchProvider =
    NotifierProvider<CallHoldTouch, HoldToTalkTouch>(CallHoldTouch.new);

final class CallHoldTouch extends Notifier<HoldToTalkTouch> {
  @override
  HoldToTalkTouch build() => HoldToTalkTouch.none;

  void set(HoldToTalkTouch touch) => state = touch;
}

/// Takes the touches on [child], a microphone button, which keeps what
/// it is to assistive technology and a keyboard: a hold is for a finger alone.
class HoldToTalkArea extends StatefulWidget {
  const HoldToTalkArea({
    super.key,
    required this.onBegin,
    required this.onEnd,
    required this.onTouch,
    required this.child,
  });

  final VoidCallback onBegin;

  /// [takenAway]: by the system, as for a phone call.
  final void Function(HoldToTalkEnd end, {required bool takenAway}) onEnd;
  final ValueChanged<HoldToTalkTouch> onTouch;
  final Widget child;

  @override
  State<HoldToTalkArea> createState() => _HoldToTalkAreaState();
}

class _HoldToTalkAreaState extends State<HoldToTalkArea> {
  /// How far beside the button the finger may be and still count as on it.
  static const double _margin = 48;

  int? _pointer;

  void _down(PointerDownEvent down) {
    if (_pointer != null || down.buttons & kPrimaryButton == 0) return;
    final box = context.findRenderObject()! as RenderBox;
    final button = (box.localToGlobal(Offset.zero) & box.size).inflate(_margin);
    final area = widget;
    var touch = HoldToTalkTouch.onButton;

    // Followed by its pointer: the button may give way to another meanwhile.
    void follow(PointerEvent event) {
      switch (event) {
        case PointerMoveEvent():
          final now = button.contains(event.position)
              ? HoldToTalkTouch.onButton
              : HoldToTalkTouch.beside;
          if (now != touch) area.onTouch(touch = now);
        case PointerUpEvent() || PointerCancelEvent():
          GestureBinding.instance.pointerRouter.removeRoute(
            down.pointer,
            follow,
          );
          _pointer = null;
          area
            ..onTouch(HoldToTalkTouch.none)
            ..onEnd(
              holdToTalkEnd(
                held: event.timeStamp - down.timeStamp,
                onButton: button.contains(event.position),
                takenAway: event is PointerCancelEvent,
              ),
              takenAway: event is PointerCancelEvent,
            );
      }
    }

    _pointer = down.pointer;
    GestureBinding.instance.pointerRouter.addRoute(down.pointer, follow);
    area
      ..onTouch(touch)
      ..onBegin();
  }

  @override
  Widget build(BuildContext context) => RawGestureDetector(
    excludeFromSemantics: true,
    behavior: HitTestBehavior.opaque,
    // No drag of the page or the drawer takes the finger over.
    gestures: {
      EagerGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
            EagerGestureRecognizer.new,
            (_) {},
          ),
    },
    child: Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _down,
      child: ExcludeSemantics(child: IgnorePointer(child: widget.child)),
    ),
  );
}
