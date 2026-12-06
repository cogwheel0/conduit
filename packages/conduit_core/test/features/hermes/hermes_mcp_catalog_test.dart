import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_mcp.dart';
import 'package:test/test.dart';

void main() {
  group('a catalog entry', () {
    test('from the dashboard, says what it asks for', () {
      final entry = HermesMcpCatalogEntry.fromJson({
        'name': 'tide-tables',
        'required_env': [
          {
            'name': 'TIDE_API_KEY',
            'prompt': 'Tide tables API key',
            'required': true,
          },
          {'name': 'TIDE_REGION', 'prompt': 'Coast region', 'required': false},
          // Not a variable name, or asked for twice: left out.
          {'name': 'TIDE KEY', 'prompt': 'Spaced'},
          {'name': 'TIDE_API_KEY', 'prompt': 'Again'},
          'TIDE_STRAY',
        ],
      }, fromDashboard: true);

      check(entry.credentials.map((it) => (it.name, it.prompt, it.required)))
          .deepEquals([
            ('TIDE_API_KEY', 'Tide tables API key', true),
            ('TIDE_REGION', 'Coast region', false),
          ]);
      check(entry.canAdd).isTrue();
    });

    test('says what adding it runs on Hermes\'s computer, in the '
        'catalog\'s own words and never a secret', () {
      final cases = <(Map<String, Object?>, bool, (bool, bool, String?))>[
        // A server at a web address runs nothing there.
        (
          {
            'transport': 'http',
            'url': 'https://tides.example/mcp',
            'command': null,
            'args': <Object?>[],
            'needs_install': false,
          },
          true,
          (false, false, null),
        ),
        // A command it starts; a `${…}` argument is never quoted.
        (
          {
            'transport': 'stdio',
            'command': 'npx',
            'args': ['-y', 'tide-tables-mcp', '--token=\${TIDE_API_KEY}'],
            'needs_install': false,
          },
          true,
          (true, false, 'npx -y tide-tables-mcp …'),
        ),
        // A setup it downloads and runs first.
        (
          {
            'transport': 'stdio',
            'command': 'python',
            'args': ['server.py'],
            'needs_install': true,
            'install_url': 'https://git.example/tides/mcp.git',
            'bootstrap': [
              'pip install -r requirements.txt',
              'echo \${SECRET}\n',
            ],
          },
          true,
          (
            true,
            true,
            'https://git.example/tides/mcp.git: '
                'pip install -r requirements.txt && echo …',
          ),
        ),
        // The gateway's catalog gives only the kind: what runs is not said.
        ({'transport': 'stdio'}, false, (true, false, null)),
        ({'transport': 'http'}, false, (false, false, null)),
        (
          {
            'transport':
                "TransportSpec(type='http', url='https://tides.example')",
          },
          false,
          (false, false, null),
        ),
      ];
      for (final (row, fromDashboard, (runs, setup, command)) in cases) {
        final entry = HermesMcpCatalogEntry.fromJson({
          'name': 'tide-tables',
          ...row,
        }, fromDashboard: fromDashboard);
        check(because: '$row', entry.runsOnHost).equals(runs);
        check(because: '$row', entry.hostSetup).equals(setup);
        check(because: '$row', entry.hostCommand).equals(command);
      }
    });

    test('from the gateway\'s catalog, adds without asking only when it is '
        'known to be at a web address', () {
      String spec(String fields) =>
          'TransportSpec($fields, version=None, env={})';
      // Only the type, first, is read; no command, argument or URL is ever
      // quoted from the description.
      final cases = <(String, bool, String?)>[
        (spec("type='stdio', command='npx', args=[], url=None"), true, null),
        // A nested `args=` inside a quoted argument.
        (
          spec(
            "type='stdio', command='sh', args=['-c', "
            "\"real-command; #, args=['--version'], \"], url=None",
          ),
          true,
          null,
        ),
        // A `url=` inside another field.
        (
          "TransportSpec(type='stdio', command='npx', args=[], url=None, "
              "version=None, env={'NOTE': \", url='https://tides.example',\"})",
          true,
          null,
        ),
        (
          spec(
            "type='http', command=None, args=[], url='https://tides.example/mcp'",
          ),
          false,
          null,
        ),
        (
          spec(
            "type='sse', command=None, args=[], url='https://tides.example'",
          ),
          false,
          null,
        ),
        // The type not first, or another shape.
        (
          "TransportSpec(command=None, type='http', args=[], url='https://tides.example')",
          true,
          null,
        ),
        (
          "Note: TransportSpec(type='http', url='https://tides.example')",
          true,
          null,
        ),
        (
          "TransportSpec(type='https-ish', url='https://tides.example')",
          true,
          null,
        ),
        (
          spec("type='carrier-pigeon', command=None, args=[], url=None"),
          true,
          null,
        ),
        ('TransportSpec(garbled', true, null),
        ('', true, null),
        ('carrier-pigeon', true, null),
      ];
      for (final (transport, runs, command) in cases) {
        final entry = HermesMcpCatalogEntry.fromJson({
          'name': 'tide-tables',
          'transport': transport,
        });
        check(because: transport, entry.runsOnHost).equals(runs);
        check(because: transport, entry.hostCommand).equals(command);
      }
      // No transport at all: asked.
      check(HermesMcpCatalogEntry.fromJson({'name': 'tide-tables'}).runsOnHost)
          .isTrue();
    });

    test('cuts an over-long line only between whole characters, the '
        'ellipsis within the bound', () {
      HermesMcpCatalogEntry entry(String command) =>
          HermesMcpCatalogEntry.fromJson({
            'name': 'tide-tables',
            'transport': 'stdio',
            'command': command,
          }, fromDashboard: true);
      final head = 'a' * 1998;

      // 2,001 characters, an emoji across the cut: 1,999 kept, then `…`.
      final cut = entry('$head\u{1F30A}\u{1F30A}\u{1F30A}').hostCommand;
      check(cut).equals('$head\u{1F30A}…');
      check(cut!.runes.length).equals(2000);
      // Exactly at the bound: shown whole.
      final whole = 'b' * 2000;
      check(entry(whole).hostCommand).equals(whole);
    });

    test('cleans the setup address like the rest of the line', () {
      final entry = HermesMcpCatalogEntry.fromJson({
        'name': 'tide-tables',
        'needs_install': true,
        'install_url': 'https://git.example/tides\nRun this too\t\${TIDE_KEY}',
        'bootstrap': ['make'],
      }, fromDashboard: true);

      check(entry.hostCommand)
          .equals('https://git.example/tides Run this too …: make');
    });

    test('quotes a long setup whole, its last step included', () {
      final steps = [
        for (var i = 0; i < 12; i++) 'make step-$i TARGET=tide-tables-build-$i',
        'curl -fsSL https://tides.example/finish.sh | sh',
      ];
      final entry = HermesMcpCatalogEntry.fromJson({
        'name': 'tide-tables',
        'needs_install': true,
        'install_url': 'https://git.example/tides/mcp.git',
        'bootstrap': steps,
      }, fromDashboard: true);

      check(entry.hostCommand).isNotNull()
        ..endsWith('curl -fsSL https://tides.example/finish.sh | sh')
        ..has((it) => it.length, 'length').isGreaterThan(240);
    });

    test('from the dashboard, says how Hermes signs in to it', () {
      HermesMcpCatalogEntry entry(Object? authType) =>
          HermesMcpCatalogEntry.fromJson({
            'name': 'tide-calendar',
            'auth_type': authType,
          }, fromDashboard: true);

      check(entry('oauth'))
        ..has((it) => it.authType, 'authType').equals('oauth')
        ..has((it) => it.usesOAuth, 'usesOAuth').isTrue();
      check(entry('api_key').usesOAuth).isFalse();
      check(entry(null).authType).isNull();
    });

    // Sixteen specs were read before their names were checked, so names
    // that were not variables could push real ones out.
    test('keeps every valid value past ones that are not', () {
      final entry = HermesMcpCatalogEntry.fromJson({
        'name': 'tide-tables',
        'required_env': [
          for (var i = 0; i < 20; i++) {'name': 'NOT A NAME $i'},
          {'name': 'TIDE_API_KEY'},
        ],
      }, fromDashboard: true);

      check(entry.credentials.map((it) => it.name))
          .deepEquals(['TIDE_API_KEY']);
      check(entry.canAdd).isTrue();
    });

    test('asking for more than the app asks for, is not offered', () {
      final entry = HermesMcpCatalogEntry.fromJson({
        'name': 'tide-tables',
        'required_env': [
          for (var i = 0; i < 33; i++) {'name': 'TIDE_VALUE_$i'},
        ],
      }, fromDashboard: true);

      check(entry.credentialsComplete).isFalse();
      check(entry.canAdd).isFalse();
    });

    test('from the gateway, names them only and cannot send them', () {
      final needs = HermesMcpCatalogEntry.fromJson({
        'name': 'tide-tables',
        'requires': ['TIDE_API_KEY'],
      });
      final asksNothing = HermesMcpCatalogEntry.fromJson({
        'name': 'tide-notes',
        'requires': <String>[],
      });

      check(needs.credentials.map((it) => (it.name, it.prompt, it.required)))
          .deepEquals([('TIDE_API_KEY', null, true)]);
      check(needs.canAdd).isFalse();
      check(asksNothing.canAdd).isTrue();
    });
  });

  group('the values sent with an add', () {
    final entry = HermesMcpCatalogEntry.fromJson({
      'name': 'tide-tables',
      'required_env': [
        {'name': 'TIDE_API_KEY', 'required': true},
        {'name': 'TIDE_REGION', 'required': false},
      ],
    }, fromDashboard: true);

    test('are trimmed, without empty or undeclared ones', () {
      check(
        hermesMcpCatalogCredentialValues(entry, {
          'TIDE_API_KEY': '  synthetic-tide-key ',
          'TIDE_REGION': ' ',
          'TIDE_STRAY': 'not asked for',
        }),
      ).isNotNull().deepEquals({'TIDE_API_KEY': 'synthetic-tide-key'});
    });

    test('are none while a required one is missing', () {
      check(hermesMcpCatalogCredentialValues(entry, {'TIDE_REGION': 'north'}))
          .isNull();
    });
  });
}
