import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';

/// Closes what iOS shows over the app and is no page of its own: the in-app
/// browser, where most links are tapped, a picture, and Settings or another
/// sheet that holds nothing unsaved. Waits until it has gone, as iOS presents
/// nothing over a sheet still leaving, and returns whether the app is in front.
/// When it is not, [tell] is shown over what stays.
Future<bool> uncoverApp({String? tell}) async {
  await closeInAppBrowser();
  return NativeSheetBridge.instance.uncover(tell: tell);
}
