import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';

/// Closes what iOS presents over the app, which is no page of its own: the
/// in-app browser, where most links are tapped, and Settings.
Future<void> uncoverApp() async {
  await closeInAppBrowser();
  await NativeSheetBridge.instance.dismiss();
}
