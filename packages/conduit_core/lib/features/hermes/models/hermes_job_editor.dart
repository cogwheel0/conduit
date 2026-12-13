import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart';
import 'package:conduit_core/features/hermes/utils/hermes_schedule_validation.dart';

/// Null delivery and catch-up fields leave the server's values alone.
/// Notify is the offered switch value, applied separately after saving.
typedef HermesJobEditorResult = ({
  String name,
  String prompt,
  String schedule,
  String? deliver,
  HermesJobCatchUp? catchUp,
  bool? notify,
});

class HermesJobEditorDraft {
  HermesJobEditorDraft({
    required this.editing,
    this.name = '',
    this.prompt = '',
    this.schedule = '',
    String? deliver,
    this.catchUp = HermesJobCatchUp.hermesDefault,
    this.deliveryEditable = true,
    this.notify,
    this.notifyUnavailable = false,
  }) : _name = name,
       _prompt = prompt,
       _schedule = schedule,
       _catchUp = catchUp,
       _notify = notify,
       _push = hermesDeliverIncludesConduit(deliver),
       _checklist = hermesDeliverWithConduit(
         parseHermesDeliveryTargets(deliver).join(','),
         notify: false,
       ) {
    this.deliver = _checklist;
  }

  final bool editing;
  final bool deliveryEditable;
  final bool notifyUnavailable;
  final String _name, _prompt, _schedule, _checklist;
  final HermesJobCatchUp _catchUp;
  final bool? _notify;
  final bool _push;

  String name;
  String prompt;
  String schedule;
  late String deliver;
  HermesJobCatchUp catchUp;
  bool? notify;

  bool get _deliveryChanged => !hermesDeliveryTargetsMatch(deliver, _checklist);

  bool get edited =>
      name != _name ||
      prompt != _prompt ||
      schedule != _schedule ||
      catchUp != _catchUp ||
      notify != _notify ||
      _deliveryChanged;

  int get reservedCharacters =>
      _push || _notify != null ? kConduitHermesPluginName.length + 1 : 0;

  /// A new job starts without push. Editing only writes an explicit change.
  bool? get notifyChange {
    final value = _offeredNotify;
    return value == (editing ? _notify : false) ? null : value;
  }

  bool? get _offeredNotify =>
      deliveryEditable && !notifyUnavailable && _notify != null ? notify : null;

  HermesJobEditorResult? save({required bool scheduling}) {
    if (!hermesJobDraftIsValid(
      validateHermesJobDraft(name: name, prompt: prompt, schedule: schedule),
    )) {
      return null;
    }
    return (
      name: name.trim(),
      prompt: prompt.trim(),
      schedule: schedule.trim(),
      deliver: scheduling && deliveryEditable && (!editing || _deliveryChanged)
          ? hermesJobDeliverKeepingNotifyMe(deliver, notify: _push)
          : null,
      catchUp: scheduling && (!editing || catchUp != _catchUp) ? catchUp : null,
      notify: _offeredNotify,
    );
  }
}
