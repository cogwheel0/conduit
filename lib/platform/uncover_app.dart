import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';

/// Closes what iOS presents over the app, which is no page of its own: the
/// in-app browser, where most links are tapped, a picture, and Settings, waited
/// for until it has gone: iOS presents nothing over a sheet still leaving.
Future<void> uncoverApp() async {
  await closeInAppBrowser();
  await NativeSheetBridge.instance.dismissSettings();
  await NativeSheetBridge.instance.dismiss();
}
