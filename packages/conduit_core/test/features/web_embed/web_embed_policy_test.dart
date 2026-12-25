import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_embed_policy.dart';
import 'package:test/test.dart';

/// Runs `test/fixtures/web_embed/navigation.json`, which every UI that shows
/// a web embed is held to.
void main() {
  final cases =
      ((jsonDecode(
                File('test/fixtures/web_embed/navigation.json')
                    .readAsStringSync(),
              ) as Map<String, dynamic>)['cases']
              as List<dynamic>)
          .cast<Map<String, dynamic>>();

  for (final testCase in cases) {
    final rule = testCase['rule'] as String;
    test('$rule: ${testCase['name']}', () {
      final input = testCase['input'] as Map<String, dynamic>;
      final decided = switch (rule) {
        'userActivation' => webEmbedHasUserActivationEvidence(
          hasGesture: input['hasGesture'] as bool?,
          linkActivated: input['linkActivated'] as bool,
        ),
        'automatic' => webEmbedShouldAllowAutomaticNavigation(
          input['targetUrl'] as String,
          network: input['network'] == 'blocked'
              ? WebEmbedNetwork.blocked
              : WebEmbedNetwork.allowed,
          isForMainFrame: input['isForMainFrame'] as bool? ?? false,
        ),
        'inlineFragment' => webEmbedShouldAllowInlineFragmentNavigation(
          input['targetUrl'] as String,
        ),
        'openExternally' => webEmbedShouldOpenNavigationExternally(
          targetUrl: input['targetUrl'] as String,
          currentUrl: input['currentUrl'] as String?,
          userActivated: input['userActivated'] as bool,
        ),
        'createWindow' => webEmbedShouldHandleCreateWindow(
          requestIsCurrent: input['requestIsCurrent'] as bool,
          targetUrl: input['targetUrl'] as String?,
        ),
        'surfaceLoadFailure' => webEmbedShouldSurfaceLoadFailure(
          isForMainFrame: input['isForMainFrame'] as bool,
          remoteEmbedUrls: (input['remoteEmbedUrls'] as List<dynamic>)
              .cast<String>(),
          requestUrl: input['requestUrl'] as String,
        ),
        _ => throw StateError('unknown rule $rule'),
      };
      check(decided).equals(testCase['expected'] as bool);
    });
  }

  test('a page held to its server is given at its own address alone', () {
    bool allowed(String target) => webEmbedShouldAllowAutomaticNavigation(
      target,
      network: WebEmbedNetwork.blocked,
      isForMainFrame: true,
      address: kWebEmbedHttpBaseUrl,
    );
    check(allowed(kWebEmbedHttpBaseUrl)).isTrue();
    check(allowed(kWebEmbedBaseUrl)).isFalse();
    check(allowed('http://chat.example.com/')).isFalse();
  });
}
