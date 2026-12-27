import 'package:conduit_core/features/chat/read_aloud/finished_answer_reading.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Has the answers of the chat [child] shows read aloud as they are finished,
/// where that is switched on.
class ReadsFinishedAnswers extends ConsumerStatefulWidget {
  const ReadsFinishedAnswers({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<ReadsFinishedAnswers> createState() =>
      _ReadsFinishedAnswersState();
}

class _ReadsFinishedAnswersState extends ConsumerState<ReadsFinishedAnswers> {
  late final FinishedAnswerReader _reader;
  late final AppLifecyclePort _lifecycle;

  /// Off under a page that covers this one; a sheet over it leaves it on.
  bool _onScreen = true;

  @override
  void initState() {
    super.initState();
    _lifecycle = ref.read(appLifecycleProvider);
    _reader = FinishedAnswerReader(
      ProviderScope.containerOf(context, listen: false),
      isInFront: () =>
          mounted && _onScreen && (_lifecycle.current?.isForeground ?? true),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _onScreen = TickerMode.valuesOf(context).enabled;
  }

  @override
  void dispose() {
    _reader.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
