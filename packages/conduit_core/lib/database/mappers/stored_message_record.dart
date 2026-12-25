import '../../features/tether/tether_relay_failure.dart'
    show withStoredTetherRecord;
import 'device_text.dart';

/// [incoming], the next stored copy of a message, with what only this device
/// knows of it and the copy it replaces ([stored], that copy's JSON) records.
/// [fromServer] as for [withStoredDeviceText].
Map<String, dynamic> withStoredRecord(
  Map<String, dynamic> incoming,
  String? stored, {
  bool fromServer = false,
}) => withStoredTetherRecord(
  withStoredDeviceText(incoming, stored, fromServer: fromServer),
  stored,
);
