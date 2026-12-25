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
    Map<String, dynamic> chat = const {},
    Map<String, dynamic>? account = const {},
    String? ofModel,
    String? version = '0.14.2',
    Set<String> able = const {'can'},
  }) => comparisonFeatures(
    [model('can', ofModel), model('cannot', ofModel)],
    searches: (model) => able.contains(model.id),
    draws: (_) => false,
    chatParams: chat,
    globalParams: account,
    serverVersion: version,
  ).webSearch;

  const legacy = {'function_calling': 'legacy'};
  const native = {'function_calling': 'native'};
  const leftToModel = {'function_calling': null};
  const nobody = <String>[];

  test('the one that searches is named where the server leaves the other '
      'out', () {
    for (final (why, names, expected) in [
      ('Native by default', named(), ['can']),
      ('the chat says Legacy', named(chat: legacy), nobody),
      ('the account does', named(account: legacy), nobody),
      ('the model does', named(ofModel: 'legacy'), nobody),
      (
        'the chat before the account and the model',
        named(chat: native, account: legacy, ofModel: 'legacy'),
        ['can'],
      ),
      (
        'the account before the model',
        named(account: native, ofModel: 'legacy'),
        ['can'],
      ),
      (
        'left to the model by the chat, whatever the account says',
        named(chat: leftToModel, account: legacy),
        ['can'],
      ),
      (
        'left to a Legacy model by the chat',
        named(chat: leftToModel, account: native, ofModel: 'legacy'),
        nobody,
      ),
      ('the account not read', named(account: null), nobody),
      (
        'the account not read, but the chat says Native',
        named(account: null, chat: native),
        ['can'],
      ),
      (
        'the account not read, but the chat leaves it to the model',
        named(account: null, chat: leftToModel),
        ['can'],
      ),
      (
        "a server that doesn't tell what its models say",
        named(version: '0.13.5'),
        nobody,
      ),
      (
        'there too, once the account says Native',
        named(version: '0.13.5', account: native),
        ['can'],
      ),
      ('Legacy by default', named(version: '0.9.6'), nobody),
      ('Native there too', named(version: '0.9.6', chat: native), ['can']),
      ('a version not known', named(version: null), nobody),
      (
        'a version not known, but the chat says Native',
        named(version: null, chat: native),
        ['can'],
      ),
      ('both can', named(able: {'can', 'cannot'}), nobody),
      ('none can', named(able: {}), nobody),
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
