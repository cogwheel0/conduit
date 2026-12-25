import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/comparison_features.dart';
import 'package:conduit_core/models/model.dart';
import 'package:test/test.dart';

void main() {
  Model model(String id, [String? toolCalling]) => Model(
    id: id,
    name: id,
    metadata: {
      'info': {
        'params': {'function_calling': ?toolCalling},
      },
    },
  );

  /// Of 'can' and 'cannot', which search the web.
  List<String> named({
    String? chat,
    String? account,
    String? ofModel,
    String? version = '0.14.2',
    Set<String> able = const {'can'},
  }) => comparisonFeatures(
    [model('can', ofModel), model('cannot', ofModel)],
    searches: (model) => able.contains(model.id),
    draws: (_) => false,
    chatParams: {'function_calling': ?chat},
    globalParams: account == null ? null : {'function_calling': account},
    serverVersion: version,
  ).webSearch;

  test('the one that searches is named where the server leaves the other '
      'out', () {
    for (final (why, names, expected) in [
      ('Native by default', named(), ['can']),
      ('the chat says Legacy', named(chat: 'legacy'), const <String>[]),
      ('the account does', named(account: 'legacy'), const <String>[]),
      ('the model does', named(ofModel: 'legacy'), const <String>[]),
      (
        'the chat before the account and the model',
        named(chat: 'native', account: 'legacy', ofModel: 'legacy'),
        ['can'],
      ),
      (
        'the account before the model',
        named(account: 'native', ofModel: 'legacy'),
        ['can'],
      ),
      ('Legacy by default', named(version: '0.9.6'), const <String>[]),
      ('Native there too', named(version: '0.9.6', chat: 'native'), ['can']),
      ('a version not known', named(version: null), const <String>[]),
      ('both can', named(able: {'can', 'cannot'}), const <String>[]),
      ('none can', named(able: {}), const <String>[]),
    ]) {
      check(because: why, names).deepEquals(expected);
    }
  });

  test('a model that is Legacy by itself searches too', () {
    check(
      comparisonFeatures(
        [model('can'), model('cannot'), model('legacy', 'legacy')],
        searches: (model) => model.id == 'can',
        draws: (model) => model.id == 'cannot',
        chatParams: const {},
        globalParams: const {},
        serverVersion: '0.14.2',
      ),
    ).has((it) => it.webSearch, 'webSearch').deepEquals(['can', 'legacy']);
  });
}
