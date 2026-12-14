@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:test/test.dart';

import '../tool/src/protocol_source.dart';
import '../tool/src/protocol_version.dart';

/// A protocol small enough to read, with one of each thing the wire carries.
const String _schema = r'''
const String kConduitProtocolVersion = 'wire-000000000000';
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
  test('kConduitProtocolVersion is what the wire schema gives', () {
    expect(
      kConduitProtocolVersion,
      protocolVersionOf(ProtocolSource.read(Directory('lib/src'))),
      reason:
          'lib/src/protocol_version.dart is stale. It is never edited by '
          'hand, and neither side of a merge conflict on it is right: run '
          '`dart run tool/dump_goldens.dart`, '
          '`dart run tool/generate_rust.dart` and '
          '`dart run tool/generate_swift.dart`, which write it.',
    );
  });

  group('the protocol version', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('protocol_version'));
    tearDown(() => dir.deleteSync(recursive: true));

    String versionOf(String schema) {
      File('${dir.path}/schema.dart').writeAsStringSync(schema);
      return protocolVersionOf(ProtocolSource.read(dir));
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
      'the version itself': ('wire-000000000000', 'wire-111111111111'),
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

  test('the version is written over the old one and nothing else', () {
    const file =
        '/// Docs.\n'
        "const String kConduitProtocolVersion = '1.136.0';\n"
        '\n'
        "const String kConduitSubprotocol = 'conduit.v1';\n";
    expect(
      withProtocolVersion(file, 'wire-0123456789ab'),
      file.replaceFirst('1.136.0', 'wire-0123456789ab'),
    );
    expect(
      () => withProtocolVersion('const int other = 1;\n', 'wire-0123456789ab'),
      throwsA(isA<GeneratorError>()),
    );
  });
}
