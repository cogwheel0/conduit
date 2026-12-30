import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// What of an answer is still to be laid out: text prepared off the frame, or
/// blocks shown over several. Whoever has such work says so while it builds.
class AnswerKeeper extends ChangeNotifier {
  final Set<Object> _preparing = {};
  bool _disposed = false;

  bool get isWhole => _preparing.isEmpty;

  void preparing(Object part) => _preparing.add(part);

  /// Tells the listeners once nothing is left: the frame to come shows it all.
  void prepared(Object part) {
    if (!_preparing.remove(part) || _preparing.isNotEmpty) return;
    final scheduler = SchedulerBinding.instance;
    if (scheduler.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      scheduler.addPostFrameCallback((_) => _tellWhole());
    } else {
      _tellWhole();
    }
  }

  void _tellWhole() {
    if (!_disposed && isWhole) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// An answer's buttons, or their [room] until all above them is laid out. It
/// stands below the text and is built with it, so after the text said what it
/// lacks.
class AnswerButtons extends StatefulWidget {
  const AnswerButtons({
    required this.keeper,
    required this.room,
    required this.child,
    super.key,
  });

  final AnswerKeeper keeper;
  final Widget room;
  final Widget child;

  @override
  State<AnswerButtons> createState() => _AnswerButtonsState();
}

class _AnswerButtonsState extends State<AnswerButtons> {
  /// Buttons on screen stay, whatever the answer still gets.
  bool _shown = false;

  @override
  Widget build(BuildContext context) =>
      (_shown |= widget.keeper.isWhole) ? widget.child : widget.room;
}
