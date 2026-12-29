import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:crypto/crypto.dart';

import 'account_scope.dart';

/// The pictures that chats hold themselves, told by name
/// ([ChatFileDto.inChat]) for a window to read when it shows one
/// ([ConduitHttpRoutes.chatPictures]). Inside the chat's own answer they would
/// make it as large as all of them, each time it is read.
///
/// The texts of the chat answered last are kept, in memory alone: its pictures
/// are asked for next, and reading it again gives them the names they have.
class ChatPictures {
  /// A text no longer than this goes with its message: a picture so small is
  /// there sooner than it could be asked for.
  static const int longestInline = 64 << 10;

  /// The most characters kept of chats other than the one answered last.
  static const int _mostOfOthers = 64 << 20;

  final Map<String, _Chat> _chats = {};

  /// The chats that [named] works on now, each with whether it was forgotten
  /// since.
  final Set<_Naming> _naming = {};

  /// The chats that pictures are kept of now, for tests.
  Iterable<String> get kept => _chats.keys;

  /// Pictures whose name was worked out, for tests: some 10 ms for each MB. One
  /// that is kept is known again by comparing it, some 0.05 ms for each MB.
  int worked = 0;

  /// [messages], all that the window has of chat [chatId]. Nothing is kept once
  /// [account] is no longer in charge.
  ///
  /// A picture that an answer brought is kept too until a read has it: it may
  /// not be stored yet, but a window was told of it.
  Future<List<ChatMessageDto>> named(
    String chatId,
    List<ChatMessageDto> messages, {
    required AccountScope account,
  }) async {
    final texts = <String>[];
    String note(String text) {
      // An answer has its message's files as well.
      if (!texts.contains(text)) texts.add(text);
      return '';
    }

    for (final message in messages) {
      _message(message, note);
    }
    final before = _of(chatId);
    if (texts.isEmpty && (before?.brought.isEmpty ?? true)) {
      _chats.remove(chatId);
      return messages;
    }
    final names = <String, String>{};
    final unknown = <String>[];
    var forgotten = false;
    for (final text in texts) {
      final name = before?.nameOf(text);
      name == null ? unknown.add(text) : names[name] = text;
    }
    if (unknown.isNotEmpty) {
      // Beside whatever else is being answered. An isolate shares the texts.
      worked += unknown.length;
      final naming = _Naming(chatId);
      _naming.add(naming);
      try {
        final hashed = await Isolate.run(
          () => [for (final text in unknown) _nameOf(text)],
        );
        for (final (i, name) in hashed.indexed) {
          names[name] = unknown[i];
        }
      } finally {
        _naming.remove(naming);
      }
      forgotten = naming.forgotten;
      chatId = naming.chatId;
    }
    // As it is by now: an answer can have brought more meanwhile.
    final now = _of(chatId);
    final chat = _Chat(account, {
      for (final name in {...?now?.brought}) name: ?now?.texts[name],
      ...names,
    });
    chat.brought.addAll({...?now?.brought}.difference(names.keys.toSet()));
    if (account.isCurrent && !forgotten) _keep(chatId, chat);
    return [
      for (final message in messages) _message(message, chat.nameOf) ?? message,
    ];
  }

  /// [blocks] of an answer that is being written in [chatId].
  List<MessageBlockDto> namedInAnswer(
    String chatId,
    List<MessageBlockDto> blocks, {
    required AccountScope Function() account,
  }) {
    if (!blocks.any((b) => b.files?.any(_isLarge) ?? false)) return blocks;
    final chat = _of(chatId) ?? _Chat(account(), {});
    final named = [
      for (final block in blocks)
        _block(block, (text) {
              return chat.nameOf(text) ??
                  () {
                    final name = _nameOf(text);
                    worked++;
                    chat.texts[name] = text;
                    chat.brought.add(name);
                    return name;
                  }();
            }) ??
            block,
    ];
    _keep(chatId, chat);
    return named;
  }

  /// The picture of [chatId] called [name], if it is kept: null too where its
  /// bytes are no picture of the kind its text says.
  Future<({String type, Uint8List bytes})?> read(
    String chatId,
    String name,
  ) async {
    final chat = _of(chatId);
    final text = chat?.texts[name];
    if (chat == null || text == null) return null;
    final picture = await Isolate.run(() => _decode(text));
    return chat.account.isCurrent ? picture : null;
  }

  /// Whether [chatId]'s picture [name] is kept.
  bool has(String chatId, String name) =>
      _of(chatId)?.texts.containsKey(name) ?? false;

  /// Also what is being worked out for it.
  void forget(String chatId) {
    _chats.remove(chatId);
    for (final naming in _naming) {
      if (naming.chatId == chatId) naming.forgotten = true;
    }
  }

  /// Lets go of what belongs to an account that is no longer in charge.
  void forgetOthers() =>
      _chats.removeWhere((_, chat) => !chat.account.isCurrent);

  /// The chat [chatId] goes on as [next], and so do its pictures: a window was
  /// told of one that may not be stored yet.
  void goesOnAs(String chatId, String next) {
    for (final naming in _naming) {
      if (naming.chatId == chatId) naming.chatId = next;
    }
    final chat = _of(chatId);
    if (chat == null) return;
    _chats.remove(chatId);
    if (_chats[next] case final read?) {
      // Read by its new id already: what that read has is no longer waited for.
      chat.brought.removeAll(read.texts.keys.toSet().difference(read.brought));
      chat.brought.addAll(read.brought);
      chat.texts.addAll(read.texts);
    }
    _keep(next, chat);
  }

  _Chat? _of(String chatId) {
    forgetOthers();
    return _chats[chatId];
  }

  void _keep(String chatId, _Chat chat) {
    _chats
      ..remove(chatId)
      ..[chatId] = chat;
    var others = 0;
    for (final id in _chats.keys.toList().reversed.skip(1)) {
      others += _chats[id]!.length;
      if (others > _mostOfOthers) _chats.remove(id);
    }
  }

  static bool _isLarge(ChatFileDto file) =>
      file.image &&
      (file.dataUrl?.length ?? 0) > longestInline &&
      _typeOf(file.dataUrl!) != null;

  /// [message] with the pictures that [name] names, or null where it has none.
  static ChatMessageDto? _message(
    ChatMessageDto message,
    String? Function(String text) name,
  ) {
    final files = _files(message.files, name);
    final blocks = _blocks(message.blocks, name);
    var changed = files != null || blocks != null;
    final versions = [
      for (final version in message.versions)
        switch (_blocks(version.blocks, name)) {
          null => version,
          final blocks => () {
            changed = true;
            return version.copyWith(blocks: blocks);
          }(),
        },
    ];
    return changed
        ? message.copyWith(
            files: files ?? message.files,
            blocks: blocks ?? message.blocks,
            versions: versions,
          )
        : null;
  }

  static List<MessageBlockDto>? _blocks(
    List<MessageBlockDto> blocks,
    String? Function(String text) name,
  ) {
    if (!blocks.any((b) => b.files?.any(_isLarge) ?? false)) return null;
    return [for (final block in blocks) _block(block, name) ?? block];
  }

  static MessageBlockDto? _block(
    MessageBlockDto block,
    String? Function(String text) name,
  ) => switch (_files(block.files ?? const [], name)) {
    null => null,
    final files => block.copyWith(files: files),
  };

  static List<ChatFileDto>? _files(
    List<ChatFileDto> files,
    String? Function(String text) name,
  ) {
    if (!files.any(_isLarge)) return null;
    return [
      for (final file in files)
        if (_isLarge(file))
          switch (name(file.dataUrl!)) {
            null => file,
            final name => file.copyWith(
              dataUrl: null,
              inChat: ChatPictureDto(name: name, size: _sizeOf(file.dataUrl!)),
            ),
          }
        else
          file,
    ];
  }
}

final class _Naming {
  _Naming(this.chatId);

  String chatId;
  bool forgotten = false;
}

final class _Chat {
  _Chat(this.account, this.texts);

  final AccountScope account;

  /// By name.
  final Map<String, String> texts;

  /// Those that an answer brought and no read of the chat had yet.
  final Set<String> brought = {};

  int get length => texts.values.fold(0, (sum, text) => sum + text.length);

  String? nameOf(String text) {
    for (final MapEntry(key: name, value: known) in texts.entries) {
      if (identical(known, text) || known == text) return name;
    }
    return null;
  }
}

/// A model or a server wrote [text]: with 128 bits of SHA-256, no other one that
/// they could write has its name.
String _nameOf(String text) =>
    '${text.length}-${sha256.convert(utf8.encode(text)).toString().substring(0, 32)}';

final _head = RegExp(
  r'^data:image/(png|jpe?g|gif|webp|bmp);base64,',
  caseSensitive: false,
);

/// The kind of picture [text] says it is, of those a window draws from bytes
/// alone. An SVG is none: a page could run what is in it.
String? _typeOf(String text) {
  final head = text.substring(0, text.length < 40 ? text.length : 40);
  final type = _head.firstMatch(head)?.group(1)?.toLowerCase();
  return type == 'jpg' ? 'jpeg' : type;
}

/// How many bytes [_decode] makes of [text].
int _sizeOf(String text) {
  text = text.trimRight();
  final start = text.indexOf(RegExp(r'\S'), text.indexOf(',') + 1);
  final padding = text.endsWith('==')
      ? 2
      : text.endsWith('=')
      ? 1
      : 0;
  return start < 0 ? 0 : (text.length - start) * 3 ~/ 4 - padding;
}

({String type, Uint8List bytes})? _decode(String text) {
  final type = _typeOf(text);
  if (type == null) return null;
  final Uint8List bytes;
  try {
    bytes = base64.decode(text.substring(text.indexOf(',') + 1).trim());
  } on FormatException {
    return null;
  }
  bool at(int start, List<int> expected) =>
      bytes.length >= start + expected.length &&
      [
        for (var i = 0; i < expected.length; i++)
          bytes[start + i] == expected[i],
      ].every((same) => same);
  final isOne = switch (type) {
    'png' => at(0, const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    'jpeg' => at(0, const [0xff, 0xd8, 0xff]),
    'gif' => at(0, ascii.encode('GIF8')),
    'webp' => at(0, ascii.encode('RIFF')) && at(8, ascii.encode('WEBP')),
    'bmp' => at(0, ascii.encode('BM')),
    _ => false,
  };
  return isOne ? (type: 'image/$type', bytes: bytes) : null;
}
