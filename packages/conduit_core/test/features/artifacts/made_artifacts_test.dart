import 'package:checks/checks.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/artifacts/made_item.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:test/test.dart';

import 'dart:convert';

const _card = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
const _list = '1c7a3d2f-7b64-4a1f-9a66-4d2a7a2a8a21';

var _calls = 0;

/// A call of the tool as Open WebUI 0.14.3 stores it, with its result.
List<Map<String, dynamic>> _call(
  String method,
  Object? result, {
  String toolId = 'builtin:manage_artifact',
  String name = 'manage_artifact',
}) {
  final id = 'call-${_calls++}';
  return [
    {
      'type': 'function_call',
      'call_id': id,
      'name': name,
      'tool_id': toolId,
      'tool_type': 'builtin',
      'arguments': jsonEncode({'method': method, 'title': 'As asked'}),
      'status': 'completed',
    },
    if (result != null)
      {
        'type': 'function_call_output',
        'call_id': id,
        'output': [
          {
            'type': 'input_text',
            'text': result is String ? result : jsonEncode(result),
          },
        ],
      },
  ];
}

Map<String, dynamic> _made(String id, [String title = 'Gift card']) => {
  'status': 'success',
  'id': id,
  'title': title,
  'files': [
    {'path': 'index.html', 'size': 12},
  ],
  'tools': [],
};

void main() {
  const card = MadeArtifact(id: _card, title: 'Gift card');
  const list = MadeArtifact(id: _list, title: 'Packing');

  for (final (what, output, shown) in <(String, List<Object?>, List<Object>)>[
    ('one made', _call('create', _made(_card)), [card]),
    (
      'the last of each, where it was changed last',
      [
        ..._call('create', _made(_card, 'Draft')),
        ..._call('create', _made(_list, 'Packing')),
        ..._call('update', _made(_card)),
      ],
      [list, card],
    ),
    (
      'none that was deleted after',
      [
        ..._call('create', _made(_card)),
        ..._call('create', _made(_list, 'Packing')),
        ..._call('delete', {'status': 'success', 'id': _card}),
      ],
      [list],
    ),
    (
      'one whose delete failed',
      [
        ..._call('create', _made(_card)),
        ..._call('delete', {'error': 'Only the owner can delete an artifact'}),
      ],
      [card],
    ),
    ('none that was only viewed', _call('view', _made(_card)), []),
    ('none that failed', _call('create', {'error': 'title is required'}), []),
    ('none still running', _call('create', null), []),
    ('none of a result that is no JSON', _call('create', 'made it'), []),
    (
      "none of another tool's of the same name",
      _call('create', _made(_card), toolId: 'server:mcp:shed'),
      [],
    ),
    (
      'none of another tool of the server',
      _call('create', _made(_card), name: 'manage_note'),
      [],
    ),
    ('none whose id is no id', _call('create', _made('../users')), []),
    (
      'its title on one line, as written',
      _call('create', _made(_card, ' **Gift**\n<b>card</b> ')),
      [const MadeArtifact(id: _card, title: '**Gift** <b>card</b>')],
    ),
  ]) {
    test('an answer shows $what', () {
      check(madeArtifacts(output)).deepEquals(shown);
    });
  }

  test(
    'notes and canvases by the same rule, each where it was changed last',
    () {
      List<Map<String, dynamic>> note(String method, Object? result) => _call(
        method,
        result,
        toolId: 'builtin:manage_note',
        name: 'manage_note',
      );
      List<Map<String, dynamic>> canvas(String method, Object? result) => _call(
        method,
        result,
        toolId: 'builtin:manage_canvas',
        name: 'manage_canvas',
      );
      final output = [
        ...note('create', _made(_card, 'Tides')),
        ...canvas('create', _made(_list, 'Harbour')),
        ..._call('create', _made(_card)),
        ...note('view', _made(_list)),
        ...note('update', _made(_card, 'Tide\ntimes')),
      ];
      const harbour = MadeItem(
        kind: MadeItemKind.canvas,
        id: _list,
        title: 'Harbour',
      );
      const tides = MadeItem(
        kind: MadeItemKind.note,
        id: _card,
        title: 'Tide times',
      );
      check(madeItems(output)).deepEquals([harbour, tides]);
      check(madeArtifacts(output)).deepEquals([card]);
      // A note under the id of a deleted canvas stays.
      check(
        madeItems([
          ...output,
          ...note('create', _made(_list, 'Moorings')),
          ...canvas('delete', {'status': 'success', 'id': _list}),
        ]).map((item) => item.title),
      ).deepEquals(['Tide times', 'Moorings']);
      check(
        madeItems(
          _call(
            'create',
            _made(_card),
            toolId: 'server:mcp:shed',
            name: 'manage_note',
          ),
        ),
      ).isEmpty();
    },
  );

  test('an answer without output shows none', () {
    check(madeArtifacts(null)).isEmpty();
  });
}
