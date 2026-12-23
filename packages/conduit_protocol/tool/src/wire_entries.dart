// The wire entries `kConduitProtocolVersion` adds up, worked out from the
// wire schema, and the three tables of them: Dart's, Rust's and Swift's.
//
// They are read from the source (tool/src/protocol_source.dart) rather than
// from the goldens: the goldens show only the shapes a fixture happens to
// exercise, and they are one tool's output, so the other two tools would
// depend on it having run first. Every tool here reads the same source, so
// each one writes the same tables, in any order.
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:crypto/crypto.dart';

import 'protocol_source.dart';

/// What the schema cannot show: how the generators and `build.yaml` turn it
/// into bytes, and the transport written by hand (the subprotocol token, the
/// error envelope). Raise it in a change to one of those that an older peer
/// would misread, so the two refuse each other.
const int _encodingRevision = 1;

/// A number for everything in [source] that reaches the wire, by name and in
/// that order: 48 bits of a hash of the name and what it stands for. A field
/// of the model that changes what a peer reads or writes belongs in
/// [_schema].
Map<String, int> wireEntriesOf(ProtocolSource source) =>
    SplayTreeMap<String, int>.of(<String, int>{
      for (final MapEntry(key: name, :value) in _schema(source).entries)
        name: int.parse(
          sha256
              .convert(utf8.encode(jsonEncode(<Object?>[name, value])))
              .toString()
              .substring(0, 12),
          radix: 16,
        ),
    });

/// The wire schema, each entry sorted wherever the wire has no order, so
/// moving a declaration or a field changes nothing.
Map<String, Object?> _schema(ProtocolSource source) => <String, Object?>{
  'encoding': _encodingRevision,
  for (final MapEntry(key: name, :value) in source.topConsts.entries)
    'constant $name': _constantValue(source.resolve(value)),
  // Method and event names, error codes, feature tokens, fixed routes.
  for (final MapEntry(key: owner, value: consts) in source.namedConsts.entries)
    for (final constant in consts)
      'name $owner.${constant.field}': constant.value,
  for (final MapEntry(key: name, :value) in source.stringBuilders.entries)
    'route $name': value,
  for (final def in source.enums)
    'enum ${def.name}': <String>[for (final value in def.values) value.wire]
      ..sort(),
  for (final dto in source.dtos)
    'dto ${dto.name}': SplayTreeMap<String, Object?>.of(<String, Object?>{
      for (final field in dto.fields)
        field.jsonName: <String, Object?>{
          'type': '${field.type}',
          if (field.includeIfNull) 'null': 'written',
          if (field.defaultValue case final value?)
            'default': _value(source, value),
        },
    }),
  for (final method in source.methods)
    'method ${method.name}': <String?>[method.params, method.result],
  for (final event in source.events)
    'event ${event.name}': <Object?>[event.payload, event.scoped],
};

Object? _literal(Expression node) => switch (node) {
  BooleanLiteral(:final value) => value,
  IntegerLiteral(:final value) => value,
  DoubleLiteral(:final value) => value,
  StringLiteral(:final stringValue) => stringValue,
  PrefixExpression(:final operator, :final operand)
      when operator.type == TokenType.MINUS =>
    switch (_literal(operand)) {
      final num number => -number,
      _ => null,
    },
  _ => null,
};

/// A top-level constant: its value, or its own source where it is no plain
/// literal, so none is left out.
Object? _constantValue(Expression node) => _literal(node) ?? node.toSource();

/// A default as what it stands for on the wire, where the source says so
/// plainly: an enum value by its wire value, a DTO by its JSON keys. Anything
/// else stands as its own source, which has no comments or layout in it.
Object? _value(ProtocolSource source, Expression node) {
  final value = source.resolve(node);
  if (value is NullLiteral) return null;
  if (_literal(value) case final literal?) return literal;
  if (value is ListLiteral && value.elements.every((e) => e is Expression)) {
    return <Object?>[
      for (final element in value.elements)
        _value(source, element as Expression),
    ];
  }
  if (value is SetOrMapLiteral && value.elements.isEmpty) {
    return const <String, Object?>{};
  }
  if (value is PrefixedIdentifier) {
    final wire = source
        .enumDef(value.prefix.name)
        ?.values
        .where((v) => v.name == value.identifier.name)
        .firstOrNull
        ?.wire;
    if (wire != null) return wire;
  }
  final dto = switch (constructedType(value)) {
    final type? => source.dto(type),
    null => null,
  };
  final arguments = constructorArguments(value);
  if (dto != null &&
      arguments != null &&
      arguments.every((a) => a is NamedArgument)) {
    return <String, Object?>{
      'new': dto.name,
      'with': SplayTreeMap<String, Object?>.of(<String, Object?>{
        for (final argument in arguments.cast<NamedArgument>())
          dto.fields
                  .where((f) => f.name == argument.name.lexeme)
                  .firstOrNull
                  ?.jsonName ??
              argument.name.lexeme: _value(
            source,
            argument.argumentExpression,
          ),
      }),
    };
  }
  return value.toSource();
}

/// The commands that write the tables and everything beside them. The
/// goldens' comes last: it compiles the Dart table, which a merge can break.
const String regenerateCommands =
    '`dart tool/generate_rust.dart`, `dart tool/generate_swift.dart` and '
    '`dart tool/dump_goldens.dart` in packages/conduit_protocol';

const String _header =
    '// Written by the tools of packages/conduit_protocol from its lib/src: '
    'never edit it, run them.\n';

/// The three tables of [entries], by path in the repository.
Map<String, String> wireEntryTables(Map<String, int> entries) {
  String hex(int entry) => '0x${entry.toRadixString(16).padLeft(12, '0')}';
  String numbers(String indent) => <String>[
    for (final MapEntry(key: name, value: entry) in entries.entries)
      '$indent${hex(entry)}, // $name\n',
  ].join();
  return <String, String>{
    'packages/conduit_protocol/lib/src/generated/wire_entries.dart':
        '$_header\n'
        '/// What `kConduitProtocolVersion` adds up.\n'
        'const Map<String, int> wireEntries = <String, int>{\n'
        '${<String>[for (final MapEntry(key: name, value: entry) in entries.entries) "  '$name': ${hex(entry)},\n"].join()}'
        '};\n',
    'desktop/crates/protocol/src/wire_entries.rs':
        '$_header\n'
        '/// What `PROTOCOL_VERSION` adds up.\n'
        'pub(crate) const WIRE_ENTRIES: &[u64] = &[\n'
        '${numbers('    ')}'
        '];\n',
    'ios/ConduitProtocol/Sources/ConduitProtocol/WireEntries.swift':
        '$_header\n'
        '/// What `protocolVersion` adds up.\n'
        'let wireEntries: [UInt64] = [\n'
        '${numbers('  ')}'
        ']\n',
  };
}

/// Makes the three tables under [repo] say what [source] gives. With [check]
/// it writes nothing. Whether they say it afterwards.
bool syncWireEntries(
  Directory repo,
  ProtocolSource source, {
  required bool check,
}) {
  var current = true;
  for (final MapEntry(key: path, value: table)
      in wireEntryTables(wireEntriesOf(source)).entries) {
    final file = File('${repo.path}/$path');
    if (file.existsSync() && file.readAsStringSync() == table) continue;
    if (check) {
      stderr.writeln('$path is stale: run $regenerateCommands.');
      current = false;
      continue;
    }
    file.parent.createSync();
    file.writeAsStringSync(table);
    stdout.writeln('Wrote $path');
  }
  return current;
}
