import 'dart:io';

import 'package:conduit_core/features/terminal/controllers/terminal_controller_gateways.dart';
import 'package:conduit_core/features/terminal/services/terminal_port_preview.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../platform/webview_cookie_helper.dart' show isWebViewSupported;
import '../models/terminal_models.dart';

// The gateway contracts and the Riverpod adapter moved to conduit_core; this
// file keeps the Flutter plugin gateway.
export 'package:conduit_core/features/terminal/controllers/terminal_controller_gateways.dart';

/// Whether a port preview's web view keeps a store of its own (iOS). On
/// Android a private one would clear the app's whole store, so the preview
/// shares it, sign-in pages' cookies and storage included.
bool terminalPreviewKeepsOwnStore({TargetPlatform? platform}) =>
    (platform ?? defaultTargetPlatform) == TargetPlatform.iOS;

/// Shows a port preview in the app's own page; false when it could not.
typedef TerminalPortPreviewPresenter = Future<bool> Function(
  TerminalPortPreview preview,
);

/// Shows a port in the Computer page; false when it could not.
typedef TerminalComputerPortPresenter = Future<bool> Function(
  TerminalComputerPort port,
);

/// Platform plugin adapter for file picking, saving, and port previews.
final class DefaultTerminalBrowserPlatformGateway
    implements TerminalBrowserPlatformGateway {
  const DefaultTerminalBrowserPlatformGateway({
    this.showPreview,
    this.showComputerPort,
  });

  /// Opens the app's preview page. Without it, or where the app has no web
  /// view, a port opens through the proxy in the platform browser as it
  /// always did.
  final TerminalPortPreviewPresenter? showPreview;

  /// Opens the Computer page at a port. Without it, or where the app has no
  /// web view to show the page in, the port does not open.
  final TerminalComputerPortPresenter? showComputerPort;

  @override
  Future<TerminalUploadFile?> pickUploadFile() async {
    final pickedFile = await FilePicker.pickFile();
    if (pickedFile == null) return null;

    final existingPath = pickedFile.path;
    if (existingPath != null && existingPath.isNotEmpty) {
      return TerminalUploadFile(name: pickedFile.name, path: existingPath);
    }

    final bytes = await pickedFile.readAsBytes();
    final file = await _materializeTempFile(pickedFile.name, bytes);
    return TerminalUploadFile(name: pickedFile.name, path: file.path);
  }

  @override
  Future<void> saveDownload(TerminalDownloadedFile downloaded) async {
    // The name comes from the server's Content-Disposition header, so it must
    // not be able to steer the save location with separators or traversal.
    await FilePicker.saveFile(
      fileName: _safeFileName(downloaded.fileName),
      bytes: downloaded.bytes,
    );
  }

  @override
  bool get previewSharesAppStore => !terminalPreviewKeepsOwnStore();

  @override
  Future<bool> openComputerPort(TerminalComputerPort port) {
    final show = showComputerPort;
    if (show == null || !isWebViewSupported) return Future.value(false);
    return show(port);
  }

  @override
  Future<bool> openPort(TerminalPortPreview preview) {
    final show = showPreview;
    if (show != null && isWebViewSupported) return show(preview);
    // Without the app's own preview only the port proxy can show it, and
    // only where the preview allows it.
    final navigator = preview.proxyNavigator();
    if (navigator == null) return Future.value(false);
    final uri = navigator.pageUri(preview.startUri);
    final token = preview.bearerToken?.trim();
    return launchUrl(
      uri,
      mode: token == null || token.isEmpty
          ? LaunchMode.inAppBrowserView
          : LaunchMode.inAppWebView,
      browserConfiguration: const BrowserConfiguration(showTitle: true),
      webViewConfiguration: WebViewConfiguration(
        headers: token == null || token.isEmpty
            ? const <String, String>{}
            : <String, String>{'Authorization': 'Bearer $token'},
      ),
    );
  }

  @visibleForTesting
  static String safeFileName(String fileName) => _safeFileName(fileName);

  static String _safeFileName(String fileName) =>
      safeTerminalFileName(fileName);

  Future<File> _materializeTempFile(String fileName, List<int> bytes) async {
    final tempDir = await getTemporaryDirectory();
    final safeName = _safeFileName(fileName);
    final file = File(p.join(tempDir.path, safeName));
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }
}
