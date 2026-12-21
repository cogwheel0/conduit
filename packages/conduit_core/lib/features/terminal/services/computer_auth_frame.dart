/// Whether [text] is a frame Open WebUI could read as an auth message: JSON
/// Dart's decoder refuses (Python's may take it, `NaN` say), or an object
/// whose last top-level `type` member is the string `auth`.
///
/// It answers as `jsonDecode` would, in one pass that builds nothing, keeps
/// no more than the open brackets, and recurses nowhere: a viewer's frame is
/// untrusted, and a large one must not cost a tree on a live socket.
bool readsAsAuthFrame(String text) {
  try {
    return _TopLevelType(text).isAuth();
  } on FormatException {
    return true;
  }
}

final class _TopLevelType {
  _TopLevelType(this._text);

  final String _text;
  var _i = 0;

  static const _bad = FormatException();

  int get _at => _i < _text.length ? _text.codeUnitAt(_i) : -1;

  bool isAuth() {
    // true for an object, false for an array, innermost last.
    final open = <bool>[];
    var auth = false;
    _space();
    final topObject = _at == 0x7B;
    var typeValue = false;
    while (true) {
      // A value.
      final c = _at;
      if (typeValue) auth = false;
      if (c == 0x7B || c == 0x5B) {
        _i++;
        _space();
        final close = c == 0x7B ? 0x7D : 0x5D;
        if (_at == close) {
          _i++;
        } else {
          open.add(c == 0x7B);
          typeValue = c == 0x7B && _key(open.length == 1 && topObject);
          continue;
        }
      } else if (c == 0x22) {
        final isAuth = _string(typeValue ? 'auth' : null);
        if (typeValue) auth = isAuth;
      } else if (c == 0x2D || (c >= 0x30 && c <= 0x39)) {
        _number();
      } else {
        _literal();
      }
      typeValue = false;
      // What follows it.
      while (true) {
        _space();
        if (open.isEmpty) {
          if (_i != _text.length) throw _bad;
          return topObject && auth;
        }
        final inObject = open.last;
        final c = _at;
        _i++;
        if (c == 0x2C) {
          _space();
          if (inObject) typeValue = _key(open.length == 1 && topObject);
          break;
        }
        if (c != (inObject ? 0x7D : 0x5D)) throw _bad;
        open.removeLast();
      }
    }
  }

  /// Reads `"key" :` and the space after it; whether the key is `type` in
  /// the top-level object.
  bool _key(bool topLevel) {
    if (_at != 0x22) throw _bad;
    final isType = _string(topLevel ? 'type' : null);
    _space();
    if (_at != 0x3A) throw _bad;
    _i++;
    _space();
    return isType;
  }

  /// Reads a string; whether it decodes to [target].
  bool _string(String? target) {
    _i++;
    var length = 0;
    var same = target != null;
    final want = target ?? '';
    while (true) {
      if (_i >= _text.length) throw _bad;
      var unit = _text.codeUnitAt(_i++);
      if (unit == 0x22) break;
      if (unit < 0x20) throw _bad;
      if (unit == 0x5C) unit = _escape();
      if (same) {
        same = length < want.length && want.codeUnitAt(length) == unit;
      }
      length++;
    }
    return same && length == want.length;
  }

  int _escape() {
    if (_i >= _text.length) throw _bad;
    final e = _text.codeUnitAt(_i++);
    switch (e) {
      case 0x22 || 0x5C || 0x2F:
        return e;
      case 0x62:
        return 0x08;
      case 0x66:
        return 0x0C;
      case 0x6E:
        return 0x0A;
      case 0x72:
        return 0x0D;
      case 0x74:
        return 0x09;
      case 0x75:
        if (_i + 4 > _text.length) throw _bad;
        var unit = 0;
        for (var k = 0; k < 4; k++) {
          final h = _text.codeUnitAt(_i++);
          final digit = h >= 0x30 && h <= 0x39
              ? h - 0x30
              : (h | 0x20) >= 0x61 && (h | 0x20) <= 0x66
              ? (h | 0x20) - 0x57
              : throw _bad;
          unit = unit * 16 + digit;
        }
        return unit;
    }
    throw _bad;
  }

  void _number() {
    if (_at == 0x2D) _i++;
    if (_at == 0x30) {
      _i++;
    } else {
      _digits();
    }
    if (_at == 0x2E) {
      _i++;
      _digits();
    }
    if (_at == 0x65 || _at == 0x45) {
      _i++;
      if (_at == 0x2B || _at == 0x2D) _i++;
      _digits();
    }
  }

  void _digits() {
    final start = _i;
    while (_at >= 0x30 && _at <= 0x39) {
      _i++;
    }
    if (_i == start) throw _bad;
  }

  void _literal() {
    for (final word in const ['true', 'false', 'null']) {
      if (_text.startsWith(word, _i)) {
        _i += word.length;
        return;
      }
    }
    throw _bad;
  }

  void _space() {
    while (_i < _text.length) {
      final c = _text.codeUnitAt(_i);
      if (c != 0x20 && c != 0x09 && c != 0x0A && c != 0x0D) return;
      _i++;
    }
  }
}
