import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/terminal/widgets/terminal_port_preview_page.dart';
import 'package:conduit/shared/widgets/held_web_view.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// The bundle lets every web view on an iPhone load plain http, for the sign-in to a
/// server without https. All others are kept from it by their rules.
void main() {
  /// Web views that go where a sign-in leads, and how many each file builds.
  const signIn = {
    'lib/features/auth/views/openwebui_web_sign_in_page.dart': 1,
    'lib/features/auth/views/proxy_auth_page.dart': 1,
    'lib/features/auth/views/sso_auth_page.dart': 1,
    'lib/features/hermes/views/hermes_dashboard_auth_page.dart': 1,
    // The dashboard signed in to, out of sight: its requests only.
    'lib/features/hermes/services/hermes_dashboard_rest_bridge.dart': 1,
    'lib/features/librechat/views/librechat_sso_page.dart': 1,
    'lib/features/tools/tool_sign_in_page.dart': 1,
    'ios/Runner/NativeSheetBridge.swift': 1,
  };

  /// What a web view has that is no sign-in's.
  final rules = RegExp(
    r'contentBlockers: |directMcpAppWebViewSettings\(|'
    r'terminalPreviewWebViewSettings\(|PlainHttp\.shut\(|'
    // Every load but its own.
    r'encodedContentRuleList: Self\.rules',
  );

  test('a web view that is no sign-in\'s has rules against plain http', () {
    final built = RegExp(
      r'\b(Headless)?InAppWebView\(|\bWKWebView\(|\bInAppBrowser\(|'
      r'\bWebViewWidget\(',
    );
    final without = <String>[];
    final found = <String, int>{};
    for (final root in ['lib', 'ios/Runner', 'ios/ConduitScreens/Sources']) {
      for (final file in Directory(root).listSync(recursive: true)) {
        if (file is! File) continue;
        if (!file.path.endsWith('.dart') && !file.path.endsWith('.swift')) {
          continue;
        }
        final code = file.readAsStringSync().replaceAll(
          RegExp(r'^\s*//.*$', multiLine: true),
          '',
        );
        // A window a page asks for never loads, and has its page's rules.
        final views =
            built.allMatches(code).length -
            'windowId: createWindowAction.windowId'.allMatches(code).length;
        if (views <= 0) continue;
        found[file.path] = views;
        if (signIn[file.path] == views) continue;
        if (rules.allMatches(code).length < views) without.add(file.path);
      }
    }
    check(found.length).isGreaterThan(10);
    check(found.keys).unorderedEquals({...signIn.keys, ...found.keys});
    check(without).isEmpty();
  });

  test('the rules are on an iPhone\'s web views alone', () {
    for (final (platform, held) in [
      (TargetPlatform.iOS, true),
      (TargetPlatform.android, false),
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      final given = [
        shutContentBlockers(),
        heldContentBlockers(),
        ?terminalPreviewWebViewSettings().contentBlockers,
      ];
      debugDefaultTargetPlatformOverride = null;
      check(given.map((rules) => rules.isNotEmpty)).every((it) => it.equals(held));
      if (held) {
        check([for (final rule in given.first) rule.trigger.urlFilter])
            .deepEquals([
          for (final rule in plainHttpRules()) rule['trigger']!['url-filter'],
        ]);
      }
    }
  });

  test('the key is the app\'s, for its web views, and no extension\'s', () {
    final with_ = [
      for (final file in Directory('ios').listSync(recursive: true))
        if (file is File &&
            file.path.endsWith('.plist') &&
            !file.path.contains('/Pods/') &&
            !file.path.contains('/.build/') &&
            file.readAsStringSync().contains(
              'NSAllowsArbitraryLoadsInWebContent',
            ))
          file.path,
    ];
    check(with_).deepEquals(['ios/Runner/Info.plist']);
  });
}
