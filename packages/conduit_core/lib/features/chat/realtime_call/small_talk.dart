/// Greetings, thanks and goodbyes, in the languages of the app.
library;

/// The words of [text] alone, to compare what was said with what was written.
String spokenWords(String text) => text
    .toLowerCase()
    .replaceAll(RegExp("['’‘]"), '')
    .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true), ' ')
    .trim();

/// Whether [said] is nothing but greetings, thanks and goodbyes. "Yes" and
/// "okay" are none: they can be the go-ahead for work. So is "good night", which
/// can ask for the lights. A word missing here is only taken for a request.
bool isSmallTalk(String said) {
  final parts = said
      .split(RegExp(r'[.!?…,。！？，、؟\n]'))
      .map(spokenWords)
      .where((words) => words.isNotEmpty);
  return parts.isNotEmpty && parts.every(_phrases.contains);
}

final _phrases = {
  for (final phrases in _byLanguage.values) ...phrases.map(spokenWords),
};

const _byLanguage = {
  'cs': [
    'ahoj', 'čau', 'dobrý den', 'dobré ráno', 'dobrý večer', //
    'díky', 'děkuji', 'děkuju', 'děkuji moc', 'na shledanou', 'nashledanou',
  ],
  'de': [
    'hallo', 'guten Morgen', 'guten Tag', 'guten Abend', //
    'danke', 'danke schön', 'dankeschön', 'danke dir', 'vielen Dank',
    'tschüss', 'auf Wiedersehen', 'bis später', 'bis bald',
  ],
  'en': [
    'hi', 'hello', 'hey', 'hi there', 'hello there', 'hey there', //
    'good morning', 'good afternoon', 'good evening',
    'thanks', 'thank you', 'thanks a lot', 'thank you so much',
    'thank you very much', 'many thanks',
    'bye', 'goodbye', 'bye bye', 'see you', 'see you later',
  ],
  'es': [
    'hola', 'buenos días', 'buenas tardes', //
    'gracias', 'muchas gracias', 'adiós', 'hasta luego', 'chao',
  ],
  'fr': [
    'bonjour', 'salut', 'bonsoir', 'merci', 'merci beaucoup', //
    'au revoir', 'à bientôt', 'à plus tard',
  ],
  'it': [
    'ciao', 'buongiorno', 'buonasera', 'salve', //
    'grazie', 'grazie mille', 'molte grazie', 'arrivederci', 'a presto',
  ],
  'ja': [
    'こんにちは', 'おはよう', 'おはようございます', 'こんばんは', //
    'ありがとう', 'ありがとうございます', 'どうもありがとう',
    'さようなら', 'じゃあね', 'またね',
  ],
  'ko': [
    '안녕', '안녕하세요', '고마워', '고마워요', '감사합니다', '고맙습니다', //
    '안녕히 계세요', '잘 가',
  ],
  'nl': [
    'hallo', 'hoi', 'goedemorgen', 'goedemiddag', 'goedenavond', //
    'dank je', 'dank je wel', 'dankjewel', 'dank u', 'dank u wel', 'bedankt',
    'doei', 'tot ziens', 'tot later',
  ],
  'pl': [
    'cześć', 'hej', 'dzień dobry', 'dobry wieczór', //
    'dzięki', 'dziękuję', 'dziękuję bardzo', 'do widzenia', 'pa',
  ],
  'ru': [
    'привет', 'здравствуйте', 'доброе утро', 'добрый день', 'добрый вечер', //
    'спасибо', 'большое спасибо', 'спасибо большое', 'пока', 'до свидания',
  ],
  'sk': [
    'ahoj', 'čau', 'dobrý deň', 'dobré ráno', 'dobrý večer', //
    'vďaka', 'ďakujem', 'ďakujem pekne', 'dovidenia', 'do videnia',
  ],
  'zh': [
    '你好', '您好', '早上好', '下午好', '晚上好', //
    '谢谢', '谢谢你', '多谢', '再见', '拜拜',
  ],
  'zh_Hant': ['你好', '您好', '早安', '午安', '謝謝', '謝謝你', '多謝', '再見', '掰掰'],
};
