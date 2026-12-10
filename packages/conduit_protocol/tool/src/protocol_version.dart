// `kConduitProtocolVersion`, worked out from the wire schema.
//
// It is read from the source (tool/src/protocol_source.dart) rather than
// from the goldens: the goldens show only the shapes a fixture happens to
// exercise, and they are one tool's output, so the other two tools would
// depend on it having run first. Every tool here reads the same source, so
// each one writes the same value, in any order.
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:crypto/crypto.dart';

import 'protocol_source.dart';

const String _constant = 'kConduitProtocolVersion';

/// What the schema cannot show: how the generators and `build.yaml` turn it
/// into bytes, and the transport written by hand (the subprotocol token, the
/// error envelope). Raise it in a change to one of those that an older peer
/// would misread, so the two refuse each other.
const int _encodingRevision = 1;

/// The version [source] gives: `wire-` and twelve hex digits of a hash of
/// everything in it that reaches the wire. A field of the model that changes
/// what a peer reads or writes belongs in [_schema].
String protocolVersionOf(ProtocolSource source) {
  final hash = sha256.convert(utf8.encode(jsonEncode(_schema(source))));
  return 'wire-${hash.toString().substring(0, 12)}';
}

/// The wire schema as JSON, sorted wherever the wire has no order, so moving
/// a declaration or a field changes nothing.
Map<String, Object?> _schema(ProtocolSource source) {
  Map<String, Object?> sorted(Map<String, Object?> map) =>
      SplayTreeMap<String, Object?>.of(map);
  return sorted(<String, Object?>{
    'encoding': _encodingRevision,
    'constants': sorted(<String, Object?>{
      for (final MapEntry(key: name, :value) in source.topConsts.entries)
        if (name != _constant) name: _constantValue(source.resolve(value)),
    }),
    // Method and event names, error codes, feature tokens, fixed routes.
    'names': sorted(<String, Object?>{
      for (final MapEntry(key: owner, value: consts)
          in source.namedConsts.entries)
        owner: sorted(<String, Object?>{
          for (final constant in consts) constant.field: constant.value,
        }),
    }),
    'routes': sorted(source.stringBuilders),
    'enums': sorted(<String, Object?>{
      for (final def in source.enums)
        def.name: <String>[for (final value in def.values) value.wire]..sort(),
    }),
    'dtos': sorted(<String, Object?>{
      for (final dto in source.dtos)
        dto.name: sorted(<String, Object?>{
          for (final field in dto.fields)
            field.jsonName: <String, Object?>{
              'type': '${field.type}',
              if (field.includeIfNull) 'null': 'written',
              if (field.defaultValue case final value?)
                'default': _value(source, value),
            },
        }),
    }),
    'methods': sorted(<String, Object?>{
      for (final method in source.methods)
        method.name: <String?>[method.params, method.result],
    }),
    'events': sorted(<String, Object?>{
      for (final event in source.events)
        event.name: <Object?>[event.payload, event.scoped],
    }),
  });
}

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

/// [file], the source of `lib/src/protocol_version.dart`, with [version] as
/// the constant's value.
String withProtocolVersion(String file, String version) {
  final declaration = RegExp("(const String $_constant =\\s*)'[^']*';");
  if (declaration.allMatches(file).length != 1) {
    throw GeneratorError('expected one `const String $_constant = \'...\';`');
  }
  return file.replaceFirstMapped(declaration, (m) => "${m[1]}'$version';");
}

/// Makes [package]'s constant say [version]. With [check] it writes nothing.
/// Whether the constant says it afterwards.
bool syncProtocolVersion(
  Directory package,
  String version, {
  required bool check,
}) {
  final file = File.fromUri(
    package.uri.resolve('lib/src/protocol_version.dart'),
  );
  final current = file.readAsStringSync();
  final wanted = withProtocolVersion(current, version);
  if (wanted == current) return true;
  if (check) {
    stderr.writeln(
      '${file.path} is stale: the wire schema gives $version. Run '
      '`dart run tool/dump_goldens.dart`, `dart run tool/generate_rust.dart` '
      'and `dart run tool/generate_swift.dart` in packages/conduit_protocol.',
    );
    return false;
  }
  file.writeAsStringSync(wanted);
  stdout.writeln('Wrote $_constant = $version to ${file.path}');
  return true;
}
