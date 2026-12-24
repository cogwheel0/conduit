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
    expectHeaders(
      {'X-Tenant': 'ada', 'x-gate': 'saved'},
      [],
      anotherServer: false,
    );

    headers.remove('x-gate');
    expectHeaders({}, ['X-Tenant'], anotherServer: true);
  });
}
