// The licence texts of the native libraries that packages bring along.
//
//   dart tool/native_licenses.dart                        writes the files again
//   dart tool/native_licenses.dart --check play LIST.txt  or foss
//
// The files are the licence page's (lib/core/services/bundled_licenses.dart).
// Each library stands above its text with its version, so a newer one shows as
// a difference. What the release has comes from Gradle's list for each Android
// build, from Package.resolved, and from what a package's own hook or
// Package.swift downloads.
//
// --check compares what `./gradlew :app:dependencies --configuration
// releaseRuntimeClasspath` prints with the files, and needs no network.
// test/tool/native_licenses_test.dart does the same for iOS.
//
// Writing needs the network, and one build of the play app before it: Google's
// texts are only inside its libraries, in Gradle's cache. It reads .pom and
// licence files as data, in a new folder, and runs nothing of them.
import 'dart:convert';
import 'dart:io';

/// What both phones have.
const sharedNotices = 'native/THIRD_PARTY_NOTICES.md';

/// The rest of what the play or the foss build has.
String androidNotices(String build) =>
    'android/app/src/$build/assets/flutter_assets/android/licenses.md';

/// The rest of what the iPhone and the iPad have.
const iosNotices = 'ios/THIRD_PARTY_NOTICES.md';
const packageResolved =
    'ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved';

/// Downloaded by a package's own build, so neither list has them.
const _byHand = {'PDFium', 'WebRTC'};

/// A Maven library's name is `group:artifact`, a Swift one's its identity.
typedef Library = ({String name, String version});

typedef _Section = ({String title, Set<Library> libraries, String text});

Future<void> main(List<String> args) async {
  if (args case ['--check', final build && ('play' || 'foss'), final list]) {
    final problems = androidDifferences(
      gradleLibraries(File(list).readAsStringSync()),
      shared: File(sharedNotices).readAsStringSync(),
      own: File(androidNotices(build)).readAsStringSync(),
    );
    problems.forEach(stderr.writeln);
    if (problems.isEmpty) return;
    stderr.writeln(
      'Run `dart tool/native_licenses.dart` and commit the files.',
    );
    exitCode = 1;
  } else if (args.isEmpty) {
    await _write();
  } else {
    stderr.writeln('usage: native_licenses.dart [--check play|foss LIST.txt]');
    exitCode = 64;
  }
}

/// The libraries in what Gradle prints, at the versions it settled on.
/// Flutter's own engine is left out: the page has its texts.
Set<Library> gradleLibraries(String output) => {
  for (final m in RegExp(
    r'[+\\]--- ([\w.\-]+):([\w.\-]+)(?::(?:\{strictly )?([\w.\-+]+)\}?)?'
    r'(?: -> (?:([\w.\-]+):([\w.\-]+):)?([\w.\-+]+))?(.*)$',
    multiLine: true,
  ).allMatches(output))
    // (c) is a constraint, which brings nothing by itself.
    if (!m[7]!.contains('(c)') && m[1] != 'io.flutter')
      if (m[6] ?? m[3] case final version?)
        (name: '${m[4] ?? m[1]}:${m[5] ?? m[2]}', version: version),
};

/// The libraries [notices] lists, between each section's title and its text.
Set<Library> listedLibraries(String notices) => {
  for (final section in notices.split('\n## ').skip(1))
    for (final line
        in section.split('\n').skip(2).takeWhile((l) => l.startsWith('- ')))
      if (line.split(' ') case [_, final name, final version])
        (name: name, version: version),
};

List<String> androidDifferences(
  Set<Library> built, {
  required String shared,
  required String own,
}) => _differences(built, {
  ...listedLibraries(shared).where((l) => l.name.contains(':')),
  ...listedLibraries(own),
});

List<String> iosDifferences(
  String resolved, {
  required String shared,
  required String own,
}) => _differences(
  {for (final pin in _pins(resolved)) (name: pin.name, version: pin.version)},
  {
    ...listedLibraries(shared)
        .where((l) => !l.name.contains(':') && !_byHand.contains(l.name)),
    ...listedLibraries(own),
  },
);

List<String> _differences(Set<Library> built, Set<Library> listed) => [
  for (final (:name, :version) in built.difference(listed))
    '$name $version is in the app, but not in its notices.',
  for (final (:name, :version) in listed.difference(built))
    '$name $version is in the notices, but not in the app.',
]..sort();

typedef _Pin = ({String name, String version, String repo, String revision});

List<_Pin> _pins(String resolved) => [
  for (final pin in (jsonDecode(resolved) as Map)['pins'] as List)
    (
      name: (pin as Map)['identity'] as String,
      version: (pin['state'] as Map)['version'] as String,
      repo: Uri.parse(pin['location'] as String).path
          .substring(1)
          .replaceFirst(RegExp(r'\.git$'), ''),
      revision: (pin['state'] as Map)['revision'] as String,
    ),
];

// Writing.

/// The Maven repositories android/build.gradle.kts names, and the one a
/// package adds for its own library.
const _maven = [
  'https://dl.google.com/dl/android/maven2',
  'https://repo.maven.apache.org/maven2',
  'https://jitpack.io',
];

/// What an Apache licensed project asks to pass on beside the license.
String? _noticeOf(Library library) => switch (library.name.split(':')) {
  ['com.fasterxml.jackson.core', final artifact && != 'jackson-annotations'] =>
    _github(
      'FasterXML/$artifact',
      '$artifact-${library.version}',
      'src/main/resources/META-INF/NOTICE',
    ),
  ['commons-io', _] => _github(
    'apache/commons-io',
    'rel/commons-io-${library.version}',
    'NOTICE.txt',
  ),
  _ => null,
};

/// What a library says its name is on the page.
String _projectOf(Library library) {
  final group = library.name.split(':').first;
  return switch (group) {
    'com.fasterxml.jackson.core' => 'Jackson',
    'com.getkeepsafe.relinker' => 'ReLinker',
    'com.github.davidliu' => 'AudioSwitch',
    'com.google.android.datatransport' => 'Google Data Transport',
    'com.google.code.findbugs' => 'JSR 305',
    'com.google.code.gson' => 'Gson',
    'com.google.crypto.tink' => 'Tink',
    'com.google.errorprone' => 'Error Prone annotations',
    'com.google.firebase' => 'Firebase',
    'com.google.guava' => 'Guava',
    'com.google.j2objc' => 'J2ObjC annotations',
    'com.squareup.okhttp3' => 'OkHttp',
    'com.squareup.okio' => 'Okio',
    'commons-io' => 'Commons IO',
    'de.hdodenhof' => 'CircleImageView',
    'io.coil-kt' => 'Coil',
    'javax.inject' => 'javax.inject',
    'org.jetbrains' => 'JetBrains annotations',
    'org.jetbrains.kotlin' => 'Kotlin',
    'org.jetbrains.kotlinx' => 'kotlinx',
    'org.jspecify' => 'JSpecify',
    'org.unifiedpush.android' => 'UnifiedPush connector',
    _ when group.startsWith('androidx.') => 'AndroidX',
    _ => library.name,
  };
}

String _github(String repo, String ref, String path) =>
    'https://raw.githubusercontent.com/$repo/$ref/$path';

/// The build of the same WebRTC whose list of what is inside is published.
const _webRtc = (
  version: '150.7871',
  url:
      'https://github.com/shiguredo-webrtc-build/webrtc-build/releases/download/'
      'm150.7871.3.5/webrtc.android_sdk.tar.gz',
);

Future<void> _write() async {
  final folder = Directory.systemTemp.createTempSync('native-licenses-');
  final client = HttpClient();
  try {
    await _writeWith(folder, client);
  } finally {
    client.close(force: true);
    folder.deleteSync(recursive: true);
  }
}

Future<void> _writeWith(Directory folder, HttpClient client) async {
  Future<List<int>?> find(String url) async {
    final response = await (await client.getUrl(Uri.parse(url))).close();
    final bytes = await response.fold(
      <int>[],
      (all, part) => all..addAll(part),
    );
    return response.statusCode == 200 ? bytes : null;
  }

  Future<String> text(String url) async =>
      _decoded(await find(url) ?? (throw StateError('Nothing at $url')));

  /// The files at [member], a folder or a file, of the archive at [url], by name.
  /// No name out of the archive is handed to a command, and no link in it is
  /// followed.
  Future<Map<String, String>> inside(String url, String member) async {
    final into = folder.createTempSync('archive-');
    final archive = File('${into.path}/archive.tar.gz')
      ..writeAsBytesSync(
        await find(url) ?? (throw StateError('Nothing at $url')),
      );
    final out = Directory('${into.path}/out')..createSync();
    _run('tar', ['-xzf', archive.path, '-C', out.path, '--', member]);
    return {
      for (final file in out.listSync(recursive: true, followLinks: false))
        if (file is File)
          file.path.substring(out.path.length + 1): _decoded(
            file.readAsBytesSync(),
          ),
    };
  }

  /// What the .pom of [library], or of its parent, says its license is.
  Future<List<String>> declared(Library library) async {
    var [group, artifact] = library.name.split(':');
    var version = library.version;
    for (var depth = 0; depth < 5; depth++) {
      final path =
          '${group.replaceAll('.', '/')}/$artifact/$version/'
          '$artifact-$version.pom';
      String? pom;
      for (final repository in _maven) {
        if (await find('$repository/$path') case final bytes?) {
          pom = utf8
              .decode(bytes)
              .replaceAll(RegExp('<!--.*?-->', dotAll: true), '');
          break;
        }
      }
      if (pom == null) return const [];
      final licenses = [
        for (final m in RegExp(
          '<license>(.*?)</license>',
          dotAll: true,
        ).allMatches(pom))
          '${_tag(m[1]!, 'name')} (${_tag(m[1]!, 'url')})',
      ];
      if (licenses.isNotEmpty) return licenses;
      final parent = RegExp(
        '<parent>(.*?)</parent>',
        dotAll: true,
      ).firstMatch(pom);
      if (parent == null) return const [];
      (group, artifact, version) = (
        _tag(parent[1]!, 'groupId')!,
        _tag(parent[1]!, 'artifactId')!,
        _tag(parent[1]!, 'version')!,
      );
    }
    return const [];
  }

  // What both phones have.
  final gradle = {
    for (final build in const ['play', 'foss'])
      build: gradleLibraries(
        _run('./gradlew', [
          '-q',
          ':app:dependencies',
          '--configuration',
          'releaseRuntimeClasspath',
          '-PconduitPushVariant=$build',
        ], folder: 'android'),
      ),
  };
  final pins = _pins(File(packageResolved).readAsStringSync());
  Set<Library> android(String name) => {
    for (final build in gradle.values) ...build.where((l) => l.name == name),
  };
  final onnx = android('com.microsoft.onnxruntime:onnxruntime-android');
  final onnxPin = pins.singleWhere(
    (p) => p.name == 'onnxruntime-swift-package-manager',
  );
  final onnxTexts = {
    for (final version in {...onnx.map((l) => l.version), onnxPin.version})
      '${await text(_github('microsoft/onnxruntime', 'v$version', 'LICENSE'))}\n'
          '${await text(_github('microsoft/onnxruntime', 'v$version', 'ThirdPartyNotices.txt'))}',
  };
  final webRtc = android('io.github.webrtc-sdk:android');
  final webRtcSwift = _downloaded(
    'flutter_webrtc',
    RegExp(r'download/([\d.]+)/WebRTC\.xcframework'),
  );
  for (final version in {...webRtc.map((l) => l.version), webRtcSwift}) {
    if (!version.startsWith('${_webRtc.version}.')) {
      throw StateError('WebRTC $version needs another build in _webRtc');
    }
  }
  final pdfium = _downloaded(
    'pdfium_dart',
    RegExp("_pdfiumRelease = 'chromium%2F([^']+)'"),
    file: 'hook/build.dart',
  );
  final pdfiumTexts = await inside(
    'https://github.com/bblanchon/pdfium-binaries/releases/download/'
        'chromium%2F$pdfium/pdfium-android-arm64.tgz',
    'licenses',
  );
  _save(sharedNotices, [
    (
      title: 'ONNX Runtime',
      libraries: {...onnx, (name: onnxPin.name, version: onnxPin.version)},
      text: onnxTexts.join('\n'),
    ),
    (
      title: 'PDFium',
      libraries: {(name: 'PDFium', version: pdfium)},
      text: [
        for (final name in pdfiumTexts.keys.toList()..sort())
          '${name.split('/').last}\n\n${pdfiumTexts[name]!.trim()}\n',
      ].join('\n'),
    ),
    (
      title: 'WebRTC',
      libraries: {...webRtc, (name: 'WebRTC', version: webRtcSwift)},
      text:
          'The list of a build of the same WebRTC, which another project '
          'publishes:\n${_webRtc.url}\n\n'
          '${_fromHtml((await inside(_webRtc.url, 'webrtc/NOTICE')).values.single)}',
    ),
  ]);
  final shared = listedLibraries(File(sharedNotices).readAsStringSync());

  // Android.
  final licenses = {
    for (final library in {
      for (final build in gradle.values) ...build,
    }.difference(shared))
      library: await declared(library),
  };
  final apache = await text('https://www.apache.org/licenses/LICENSE-2.0.txt');
  for (final MapEntry(key: build, value: libraries) in gradle.entries) {
    final own = libraries.difference(shared);
    final isApache = {
      for (final library in own)
        if (licenses[library]!.any(
          (l) => l.contains('Apache') || l.contains('apache.org'),
        ))
          library,
    };
    final notices = <String>{
      for (final library in isApache)
        if (_noticeOf(library) case final url?) (await text(url)).trim(),
    };
    final protobuf = {
      for (final library in own)
        if (library.name.endsWith('-external-protobuf')) library,
    };
    final google = {
      for (final library in own)
        if (licenses[library]!.any(
          (l) => l.contains('Software Development Kit') || l.contains('ML Kit'),
        ))
          library,
    };
    final checker = own
        .where((l) => l.name == 'org.checkerframework:checker-qual')
        .toSet();
    final reactive = own
        .where((l) => l.name == 'org.reactivestreams:reactive-streams')
        .toSet();
    final without = own
        .difference(isApache)
        .difference(protobuf)
        .difference(google)
        .difference(checker)
        .difference(reactive);
    _save(androidNotices(build), [
      (
        title: ({
          for (final l in isApache) _projectOf(l),
        }.toList()..sort()).join(', '),
        libraries: isApache,
        text: [...notices, apache].join('\n\n'),
      ),
      if (protobuf.isNotEmpty)
        (
          title: 'Protocol Buffers',
          libraries: protobuf,
          text: {
            for (final library in protobuf)
              for (final aar in _artifacts(library))
                _run('unzip', ['-p', aar, 'META-INF/*/LICENSE.txt']).trim(),
          }.join('\n\n'),
        ),
      if (checker.isNotEmpty)
        (
          title: 'Checker Framework',
          libraries: checker,
          text: await text(
            _github(
              'typetools/checker-framework',
              'checker-framework-${checker.single.version}',
              'checker-qual/LICENSE.txt',
            ),
          ),
        ),
      if (reactive.isNotEmpty)
        (
          title: 'Reactive Streams',
          libraries: reactive,
          text: await text(
            _github(
              'reactive-streams/reactive-streams-jvm',
              'v${reactive.single.version}',
              'LICENSE',
            ),
          ),
        ),
      if (google.isNotEmpty)
        (
          title: 'Google Play services, ML Kit',
          libraries: google,
          text: [
            'Their packages name as their license:',
            ...{for (final library in google) ...licenses[library]!},
            '',
            'What they say is inside them:',
            '',
            _insideGoogles(libraries),
          ].join('\n'),
        ),
      if (without.isNotEmpty)
        (
          title: 'Other libraries',
          libraries: without,
          text: 'No text found for these.',
        ),
    ]);
    for (final library in without) {
      stdout.writeln('No text: ${library.name} ${licenses[library]}');
    }
  }

  // iOS.
  _save(iosNotices, [
    for (final pin in pins)
      if (pin.name != onnxPin.name)
        (
          title: pin.repo.split('/').last,
          libraries: {(name: pin.name, version: pin.version)},
          text: await () async {
            final found = <String>[];
            for (final name in const [
              'LICENSE',
              'LICENSE.txt',
              'LICENSE.md',
              'NOTICE.txt',
            ]) {
              if (await find(_github(pin.repo, pin.revision, name))
                  case final bytes?) {
                found.add(_decoded(bytes).trim());
              }
            }
            return found.isEmpty ? 'No text found.' : found.join('\n\n');
          }(),
        ),
  ]);
}

/// WebRTC's build writes its list as for a page.
String _fromHtml(String text) => const {
  '&quot;': '"',
  '&#x27;': "'",
  '&lt;': '<',
  '&gt;': '>',
  // Last, or what it stood before would be read as one of the others.
  '&amp;': '&',
}.entries.fold(text, (text, e) => text.replaceAll(e.key, e.value));

String? _tag(String xml, String name) =>
    RegExp('<$name>(.*?)</$name>', dotAll: true).firstMatch(xml)?[1]?.trim();

String _run(String command, List<String> args, {String? folder}) {
  final result = Process.runSync(
    command,
    args,
    workingDirectory: folder,
    stdoutEncoding: null,
  );
  if (result.exitCode != 0) throw StateError('$command: ${result.stderr}');
  return _decoded(result.stdout as List<int>);
}

/// Old licence files are in Latin-1.
String _decoded(List<int> bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return latin1.decode(bytes);
  }
}

/// The version [package] downloads, by [version] in its [file].
String _downloaded(String package, RegExp version, {String? file}) {
  final config = jsonDecode(
    File('.dart_tool/package_config.json').readAsStringSync(),
  );
  final root = ((config as Map)['packages'] as List).cast<Map>().singleWhere(
    (p) => p['name'] == package,
  )['rootUri'];
  final folder = Directory.fromUri(Uri.parse(root as String));
  final files = file != null
      ? [File('${folder.path}/$file')]
      : folder
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('Package.swift'));
  for (final file in files) {
    if (version.firstMatch(file.readAsStringSync()) case final match?) {
      return match[1]!;
    }
  }
  throw StateError('No version of what $package downloads');
}

/// [library]'s own files in Gradle's cache.
List<String> _artifacts(Library library) {
  final [group, artifact] = library.name.split(':');
  final home =
      Platform.environment['GRADLE_USER_HOME'] ??
      '${Platform.environment['HOME']}/.gradle';
  // Absolute, so none is read as an option.
  final folder = Directory(
    '$home/caches/modules-2/files-2.1/$group/$artifact/${library.version}',
  ).absolute;
  final found = [
    if (folder.existsSync())
      for (final file in folder.listSync(recursive: true))
        if (RegExp(r'(?<!-sources)\.[aj]ar$').hasMatch(file.path)) file.path,
  ];
  if (found.isEmpty) {
    throw StateError(
      '${library.name} is not in $home: build the play app once',
    );
  }
  return found;
}

/// The texts inside Google's libraries, each once below the names it is for.
String _insideGoogles(Set<Library> libraries) {
  final names = <String, Set<String>>{};
  for (final library in libraries) {
    if (!library.name.startsWith('com.google.')) continue;
    final group = library.name.split(':').first;
    if (!const {
      'com.google.android.gms',
      'com.google.firebase',
      'com.google.mlkit',
      'com.google.android.datatransport',
    }.contains(group)) {
      continue;
    }
    if (library.name.endsWith('-bom')) continue;
    for (final aar in _artifacts(library)) {
      final held = _run('unzip', ['-Z1', aar]).split('\n');
      if (!held.contains('third_party_licenses.json')) continue;
      final text =
          Process.runSync('unzip', [
                '-p',
                aar,
                'third_party_licenses.txt',
              ], stdoutEncoding: null).stdout
              as List<int>;
      final index = jsonDecode(
        _run('unzip', ['-p', aar, 'third_party_licenses.json']),
      ) as Map;
      for (final MapEntry(:key, :value) in index.entries) {
        final start = (value as Map)['start'] as int;
        final part = _decoded(
          text.sublist(start, start + (value['length'] as int)),
        );
        (names[part.trim()] ??= {}).add(key as String);
      }
    }
  }
  final sorted = names.entries.toList()
    ..sort((a, b) => a.value.first.compareTo(b.value.first));
  return [
    for (final MapEntry(key: text, value: owners) in sorted)
      '${(owners.toList()..sort()).join(', ')}\n\n$text\n',
  ].join('\n');
}

void _save(String path, List<_Section> sections) {
  final all = StringBuffer(
    '# Third-party notices\n\n'
    'Written by `dart tool/native_licenses.dart`. Do not change it by hand.\n',
  );
  for (final (:title, :libraries, :text) in sections) {
    final lines = [
      for (final (:name, :version) in libraries) '- $name $version',
    ]..sort();
    all
      ..write('\n## $title\n\n')
      ..writeln(lines.join('\n'))
      ..writeln()
      // A line that looks like the next title would end the section.
      ..writeln(
        text
            .replaceAll('\r', '')
            .replaceAll(RegExp(r'[ \t]+$', multiLine: true), '')
            .replaceAll(RegExp('^## ', multiLine: true), ' ## ')
            .trim(),
      );
  }
  File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync('$all');
  stdout.writeln('$path: ${File(path).lengthSync()} bytes');
}
