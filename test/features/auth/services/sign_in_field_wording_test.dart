import 'package:checks/checks.dart';
import 'package:conduit/features/auth/services/sign_in_field_wording.dart';
import 'package:conduit/l10n/app_localizations_de.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final de = AppLocalizationsDe();

  test('sign-in fields say what is wrong in the language of the app', () {
    check(requiredFieldError(' ', de)).equals('Dieses Feld ist erforderlich');
    check(requiredFieldError('x', de)).isNull();
  });

  test('a server address says what is wrong in the language of the app', () {
    const cases = <String, String?>{
      ' ': 'Dieses Feld ist erforderlich',
      'http://':
          'Serveradresse erforderlich (z. B. 192.168.1.10 oder example.com).',
      'example.com:99999': 'Port muss zwischen 1 und 65535 liegen.',
      '999.1.1.1': 'Ungültiges IP-Format. Beispiel: 192.168.1.10.',
      'http://exa mple:x': 'Ungültiges URL-Format. Bitte Eingabe prüfen.',
      'chat.example.com': null,
      'https://192.168.1.10:3000/': null,
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      check(because: key, serverAddressFieldError(key, de)).equals(value);
    }
  });
}
