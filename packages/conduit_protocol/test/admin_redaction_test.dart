@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:test/test.dart';

import 'src/protocol_fixtures.dart';

/// The `admin.*` types hold other people's names, emails and groups (and
/// a search, which may be an email): none prints a field, in Dart or in
/// the Rust and Swift the generators write from the same marker.
void main() {
  test('every admin fixture prints its type and nothing else', () {
    final admin = protocolFixtures.entries.where(
      (e) => e.key.startsWith('admin'),
    );
    expect(admin, isNotEmpty);
    for (final MapEntry(:key, :value) in admin) {
      expect(
        '$value',
        matches(RegExp(r'^Admin\w+\(<redacted>\)$')),
        reason: key,
      );
    }
  });

  test('every admin type carries the marker the Rust and Swift generators '
      'read', () {
    final source = File('lib/src/admin.dart').readAsStringSync();
    final classes = RegExp(r'((?:@\w+\s*\n)+)abstract class (\w+)\s+with')
        .allMatches(source)
        .toList();
    expect(classes, isNotEmpty);
    for (final c in classes) {
      expect(c.group(1), contains('@redactedOutsideDart'), reason: c.group(2));
    }
    expect(classes.map((c) => c.group(2)), hasLength(48));
  });

  // A web sign-in's callback carries a live code and its state.
  test('a web sign-in callback prints neither its code nor its state, and '
      'carries the marker', () {
    const callback = WebSignInCallback(
      callbackUrl:
          'http://127.0.0.1:50123/?code=made-up-code&state=made-up-state',
    );
    expect('$callback', 'WebSignInCallback(<redacted>)');
    final source = File('lib/src/auth.dart').readAsStringSync();
    expect(
      source,
      contains('@redactedOutsideDart\nabstract class WebSignInCallback '),
    );
  });

  // A proxy's session, captured in a sign-in window.
  test('what a sign-in window captured prints no cookie and no token', () {
    const cookies = {'_gate': 'made-up-cookie'};
    expect(
      '${const WebSignInStart(account: 'a', proxyCookies: cookies)}',
      'WebSignInStart(<redacted>)',
    );
    const captured = ExternalAuthCompletion(
      origin: 'https://chat.example.com',
      cookies: cookies,
      token: 'made-up-token',
    );
    expect('$captured', 'ExternalAuthCompletion(<redacted>)');
    expect(
      '${const ServerAddressSaveRequest(checkId: 'c', proxy: captured)}',
      isNot(contains('made-up')),
    );
    final source = File('lib/src/auth.dart').readAsStringSync();
    for (final type in ['WebSignInStart', 'ExternalAuthCompletion']) {
      expect(source, contains('@redactedOutsideDart\nabstract class $type '));
    }
  });

  // An opened artifact holds the address it was opened at, and what it saved,
  // which its messages carry too.
  test("an opened artifact's page and messages and an HTML file print nothing, "
      'and carry the marker', () {
    final source = File('lib/src/embeds.dart').readAsStringSync();
    for (final (type, value) in [
      (
        'ArtifactDocument',
        const ArtifactDocument(
          html: '<base href="https://chat.example.com/made-up-opening/">',
          baseUrl: 'https://embed.example/',
          webAddress: 'https://chat.example.com/artifacts/made-up',
          pageId: 'p1',
        ),
      ),
      (
        'ArtifactPageMessage',
        const ArtifactPageMessage(pageId: 'p1', payload: 'made-up'),
      ),
      ('ArtifactPageAnswer', const ArtifactPageAnswer(deliver: ['made-up'])),
      ('HtmlFileQuery', const HtmlFileQuery(name: 'made-up', text: 'made-up')),
      ('HtmlFileDocument', const HtmlFileDocument(html: 'made-up')),
    ]) {
      expect('$value', '$type(<redacted>)');
      expect(source, contains('@redactedOutsideDart\nabstract class $type '));
    }
  });
}
