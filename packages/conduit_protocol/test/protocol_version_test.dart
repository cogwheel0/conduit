@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/src/generated/wire_entries.dart';
import 'package:conduit_protocol/src/protocol_version.dart';
import 'package:test/test.dart';

import '../tool/src/protocol_source.dart';
import '../tool/src/wire_entries.dart';

/// A protocol small enough to read, with one of each thing the wire carries.
const String _schema = r'''
const int kPageSize = 20;
const int kNotFound = -404;

abstract final class ConduitMethods {
  static const String notesList = 'notes.list';
}

abstract final class ConduitEvents {
  static const String noteChanged = 'note.changed';
}

abstract final class ConduitHttpRoutes {
  static const String upload = '/upload';
  static const String export = '/export';
  static String file(String id) => '/files/$id';
}

@JsonEnum(fieldRename: FieldRename.none)
enum NoteKind {
  plain,
  @JsonValue('check-list')
  checklist,
}

/// A note.
@freezed
abstract class Note with _$Note {
  const factory Note({
    /// Its id.
    required String id,
    String? title,
    @Default(NoteKind.plain) NoteKind kind,
    @JsonKey(name: 'tag_list') @Default(<String>[]) List<String> tags,
  }) = _Note;

  factory Note.fromJson(Map<String, dynamic> json) => _$NoteFromJson(json);
}

@freezed
abstract class NoteQuery with _$NoteQuery {
  const factory NoteQuery({
    @Default('') String text,
    @Default(kPageSize) int limit,
  }) = _NoteQuery;

  factory NoteQuery.fromJson(Map<String, dynamic> json) =>
      _$NoteQueryFromJson(json);
}

abstract final class ConduitMethodSpecs {
  static const notesList = ConduitMethodSpec<NoteQuery, Note>(
    ConduitMethods.notesList,
    params: NoteQuery.fromJson,
    result: Note.fromJson,
  );

  static const List<ConduitMethodSpec<Object?, Object?>> all = [notesList];
}

abstract final class ConduitEventSpecs {
  static const noteChanged = ConduitEventSpec<Note>(
    ConduitEvents.noteChanged,
    payload: Note.fromJson,
    scoped: true,
  );

  static const List<ConduitEventSpec<Object?>> all = [noteChanged];
}
''';

void main() {
  const dartTable = 'lib/src/generated/wire_entries.dart';
  const rustTypes = 'desktop/crates/protocol/src/generated.rs';
  const swiftTypes =
      'ios/ConduitProtocol/Sources/ConduitProtocol/Generated.swift';

  test('the wire entries are what the wire schema gives, in every language', () {
    final entries = wireEntriesOf(ProtocolSource.read(Directory('lib/src')));
    for (final (path, table) in [
      (dartTable, dartWireEntries(entries)),
      ('../../$rustTypes', rustWireEntries(entries)),
      ('../../$swiftTypes', swiftWireEntries(entries)),
    ]) {
      expect(
        File(path).readAsStringSync().contains(table),
        isTrue,
        reason: '$path is stale: run $regenerateCommands.',
      );
    }
  });

  // A client whose types are old must not have the version of the new ones,
  // or the handshake would let it in.
  // Both generators are compiled from source, which a busy machine takes long
  // over.
  test('a run that fails or stops half way leaves old types their old '
      'version', timeout: const Timeout(Duration(minutes: 3)), () async {
    final repo = Directory.systemTemp.createTempSync('protocol_half_run');
    addTearDown(() => repo.deleteSync(recursive: true));
    final package = '${repo.path}/packages/conduit_protocol';
    for (final folder in ['tool', 'tool/src', 'lib/src']) {
      Directory('$package/$folder').createSync(recursive: true);
      for (final file in Directory(folder).listSync().whereType<File>()) {
        file.copySync('$package/${file.path}');
      }
    }
    for (final path in [rustTypes, swiftTypes]) {
      File('${repo.path}/$path').parent.createSync(recursive: true);
      File('../../$path').copySync('${repo.path}/$path');
    }
    final added = File('$package/lib/src/half_run.dart')
      ..writeAsStringSync(
        '@freezed\nabstract class HalfRun with _\$HalfRun {\n'
        '  const factory HalfRun({required String id}) = _HalfRun;\n}\n',
      );
    final entries = wireEntriesOf(ProtocolSource.read(added.parent));
    Future<int> run(String tool) async {
      // No PATH, so no rustfmt.
      final result = await Process.run(
        Platform.resolvedExecutable,
        ['--packages=../../.dart_tool/package_config.json', '$package/$tool'],
        environment: {'PATH': ''},
      );
      return result.exitCode;
    }

    String of(String path) => File('${repo.path}/$path').readAsStringSync();

    expect(await run('tool/generate_rust.dart'), isNot(0));
    expect(
      of('packages/conduit_protocol/$dartTable') == dartWireEntries(entries),
      isTrue,
    );
    for (final path in [rustTypes, swiftTypes]) {
      expect(of(path) == File('../../$path').readAsStringSync(), isTrue);
    }

    expect(await run('tool/generate_swift.dart'), 0);
    expect(of(swiftTypes), contains('struct HalfRun'));
    expect(of(swiftTypes).contains(swiftWireEntries(entries)), isTrue);
    expect(of(rustTypes).contains(rustWireEntries(entries)), isFalse);
  });

  // The same sums as in Rust's version.rs and Swift's ProtocolVersionTests.
  test('entries add up to the low 48 bits, as twelve hex digits', () {
    expect(protocolVersionOf([]), 'wire-000000000000');
    expect(protocolVersionOf([0xffffffffffff, 0xabc]), 'wire-000000000abb');
    expect(protocolVersionOf([0x0123456789ab, 1]), 'wire-0123456789ac');
  });

  test('one changed entry changes the version', () {
    final entries = wireEntries.values.toList();
    expect(protocolVersionOf(entries), kConduitProtocolVersion);
    entries[0] ^= 1;
    expect(protocolVersionOf(entries), isNot(kConduitProtocolVersion));
  });

  test('two changes to different entries move the version independently', () {
    int sum(Map<String, int> entries) => entries.values.fold(0, (a, b) => a + b);
    Map<String, int> of(String schema) {
      final dir = Directory.systemTemp.createTempSync('protocol_version');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/schema.dart').writeAsStringSync(schema);
      return wireEntriesOf(ProtocolSource.read(dir));
    }

    String one(String s) => s.replaceFirst('String? title', 'int? title');
    String two(String s) => s.replaceFirst('kPageSize) int', '50) int');
    final base = of(_schema);
    final changed = <String>{
      for (final MapEntry(:key, :value) in of(two(one(_schema))).entries)
        if (base[key] != value) key,
    };
    expect(changed, <String>{'dto Note', 'dto NoteQuery'});
    expect(
      sum(of(two(one(_schema)))) - sum(of(one(_schema))),
      sum(of(two(_schema))) - sum(base),
    );
  });

  group('the protocol version', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('protocol_version'));
    tearDown(() => dir.deleteSync(recursive: true));

    String versionOf(String schema) {
      File('${dir.path}/schema.dart').writeAsStringSync(schema);
      return protocolVersionOf(
        wireEntriesOf(ProtocolSource.read(dir)).values,
      );
    }

    String edited(String from, String to) {
      expect(_schema, contains(from), reason: 'the edit must apply');
      return _schema.replaceAll(from, to);
    }

    test('is a short token that is no ordered version', () {
      expect(versionOf(_schema), matches(RegExp(r'^wire-[0-9a-f]{12}$')));
    });

    const moves = <String, (String, String)>{
      'a JSON key': ('required String id', 'required String uid'),
      'a key renamed on the wire': ("name: 'tag_list'", "name: 'tags'"),
      'a field type': ('String? title', 'int? title'),
      'a field that may be absent': ('required String id', 'String? id'),
      'a new field': ('String? title,', 'String? title, String? body,'),
      'a null that is written': (
        'String? title',
        '@JsonKey(includeIfNull: true) String? title',
      ),
      'a default': ("@Default('') String text", "@Default('all') String text"),
      'a default that is an enum value': (
        '@Default(NoteKind.plain)',
        '@Default(NoteKind.checklist)',
      ),
      'a constant a default names': ('kPageSize = 20', 'kPageSize = 50'),
      'a negative constant': ('kNotFound = -404', 'kNotFound = -410'),
      'two fixed routes that trade places': (
        "upload = '/upload';\n  static const String export = '/export';",
        "upload = '/export';\n  static const String export = '/upload';",
      ),
      'an enum wire value': ("@JsonValue('check-list')", "@JsonValue('list')"),
      'a new enum value': ('plain,', 'plain, voice,'),
      'a type name': ('NoteQuery', 'NoteFilter'),
      'a method name': ("'notes.list'", "'notes.all'"),
      'a method result': (
        'ConduitMethodSpec<NoteQuery, Note>(\n'
            '    ConduitMethods.notesList,\n'
            '    params: NoteQuery.fromJson,\n'
            '    result: Note.fromJson,',
        'ConduitMethodSpec<NoteQuery, NoteQuery>(\n'
            '    ConduitMethods.notesList,\n'
            '    params: NoteQuery.fromJson,\n'
            '    result: NoteQuery.fromJson,',
      ),
      'an event name': ("'note.changed'", "'note.edited'"),
      'an event scope': ('scoped: true', 'scoped: false'),
      'an HTTP route': (r"'/files/$id'", r"'/file/$id'"),
    };
    for (final MapEntry(key: what, value: (from, to)) in moves.entries) {
      test('moves with $what', () {
        expect(versionOf(edited(from, to)), isNot(versionOf(_schema)));
      });
    }

    const holds = <String, (String, String)>{
      'a doc comment': ('/// Its id.', '/// The id the server gave it.'),
      'a new doc comment': (
        'String? title',
        '/// Its title.\n    String? title',
      ),
      'a line comment': ('enum NoteKind {', 'enum NoteKind { // two kinds'),
      'formatting': (
        "    @Default('') String text,\n    @Default(kPageSize) int limit,\n",
        "@Default( '' )\n\n String text  ,@Default(kPageSize)int limit",
      ),
      'the order of fields': (
        "    @Default('') String text,\n    @Default(kPageSize) int limit,\n",
        "    @Default(kPageSize) int limit,\n    @Default('') String text,\n",
      ),
      'the order of enum values': (
        "  plain,\n  @JsonValue('check-list')\n  checklist,\n",
        "  @JsonValue('check-list')\n  checklist,\n  plain,\n",
      ),
      'a Dart name the wire renames': (
        'List<String> tags',
        'List<String> labels',
      ),
      'a Dart enum name the wire renames': ('checklist,', 'checkList,'),
      'a route argument name': (
        r"file(String id) => '/files/$id'",
        r"file(String fileId) => '/files/$fileId'",
      ),
      'a route argument named as a path segment': (
        r"file(String id) => '/files/$id'",
        r"file(String files) => '/files/$files'",
      ),
    };
    test('moves with a route written as a block', () {
      String block(String path) => edited(
        r"static String file(String id) => '/files/$id';",
        "static String file(String id) {\n    return '$path/\$id';\n  }",
      );
      expect(versionOf(block('/files')), isNot(versionOf(block('/file'))));
    });

    for (final MapEntry(key: what, value: (from, to)) in holds.entries) {
      test('holds through $what', () {
        expect(versionOf(edited(from, to)), versionOf(_schema));
      });
    }
  });
}
