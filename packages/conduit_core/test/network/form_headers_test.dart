import 'package:conduit_core/network/form_headers.dart';
import 'package:test/test.dart';

void main() {
  test('only headers typed in the form go to another server', () {
    final headers = FormHeaders({'X-Gate': 'saved', 'X-Tenant': 'ada'});
    void expectHeaders(
      Map<String, String> toSend,
      List<String> notSent, {
      required bool anotherServer,
    }) {
      expect(headers.toSend(anotherServer: anotherServer), toSend);
      expect(headers.notSent(anotherServer: anotherServer), notSent);
    }

    expectHeaders(
      {'X-Gate': 'saved', 'X-Tenant': 'ada'},
      [],
      anotherServer: false,
    );
    expectHeaders({}, ['X-Gate', 'X-Tenant'], anotherServer: true);

    // The same value, added again on purpose, is not the saved one.
    headers.add('x-gate', 'saved', anotherServer: true);
    expectHeaders({'x-gate': 'saved'}, ['X-Tenant'], anotherServer: true);

    // Typed for another server, a new value does not reach the saved one.
    headers.add('X-Gate', 'typed', anotherServer: true);
    expectHeaders({'X-Gate': 'typed'}, ['X-Tenant'], anotherServer: true);
    expectHeaders(
      {'X-Gate': 'saved', 'X-Tenant': 'ada'},
      [],
      anotherServer: false,
    );

    headers.remove('X-Gate', anotherServer: true);
    expectHeaders({}, ['X-Gate', 'X-Tenant'], anotherServer: true);

    headers.add('X-Gate', 'replaced', anotherServer: false);
    headers.remove('X-Tenant', anotherServer: false);
    expectHeaders({'X-Gate': 'replaced'}, [], anotherServer: false);
    expectHeaders({'X-Gate': 'replaced'}, [], anotherServer: true);

    // Signing out removes the saved ones, and leaves what was typed.
    final signedOut = FormHeaders({'X-Gate': 'saved'})
      ..add('X-Tenant', 'typed', anotherServer: false)
      ..replaceSaved(const {});
    expect(signedOut.toSend(anotherServer: false), {'X-Tenant': 'typed'});
    expect(signedOut.notSent(anotherServer: true), isEmpty);
  });
}
