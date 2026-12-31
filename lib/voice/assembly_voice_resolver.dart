/// Local, pure provider-reply language detection for AssemblyAI TTS.
///
/// The provider (Muse Ember) can answer in the user's language. AssemblyAI's
/// HTTP TTS API accepts a `language` (a full English language name) and an
/// optional `voice_id`. A mismatched `voice_id` + `language` can be refused or
/// sound worse, so when this resolver detects a supported non-English reply it
/// returns the language and *no* voice id: AssemblyAI then picks that
/// language's default voice. Everything else (English, ambiguous, unsupported,
/// manual mode, blank text) keeps the user's configured `assemblyVoiceId`.
///
/// This file is deliberately dependency-free and never logs, prints or stores
/// the reply text.
library;

/// Voice mode constants for [resolveAssemblyVoice]'s `voiceMode` argument.
///
/// Mirrors `VoiceSettings.assemblyVoiceAutoLanguage` /
/// `VoiceSettings.assemblyVoiceManual` without importing Flutter here.
const String kAssemblyVoiceModeAutoLanguage = 'auto_language';

/// Manual mode constant, mirrored from `VoiceSettings.assemblyVoiceManual`.
const String kAssemblyVoiceModeManual = 'manual';

/// Whether [voiceMode] selects manual (fixed voice id) behaviour. Accepts the
/// aliases `VoiceSettings.normalizeAssemblyVoiceMode` maps onto `manual`.
bool _isManualMode(String voiceMode) {
  final text = voiceMode.trim().toLowerCase();
  return text == kAssemblyVoiceModeManual ||
      text == 'fixed' ||
      text == 'fixed_voice' ||
      text == 'voice_id' ||
      text == 'voiceid' ||
      text == 'static';
}

/// Fixed-vocabulary reasons returned in [AssemblyVoiceSelection.reason].
///
/// These strings are safe to surface in diagnostics: they never contain reply
/// text, API keys or any other user data.
const String kAssemblyVoiceReasonManualMode = 'manual_mode';
const String kAssemblyVoiceReasonBlankText = 'blank_text';
const String kAssemblyVoiceReasonScriptDetection = 'script_detection';
const String kAssemblyVoiceReasonLatinDetection = 'latin_detection';
const String kAssemblyVoiceReasonUnsupportedScript = 'unsupported_script';
const String kAssemblyVoiceReasonLowConfidence = 'low_confidence';
const String kAssemblyVoiceReasonDefaultVoice = 'default_voice';

/// Result of resolving which AssemblyAI voice/language to use for a reply.
///
/// At most one of [language] / [voiceId] is set:
/// - `language != null` (and `voiceId == null`): let AssemblyAI choose the
///   default voice for that language.
/// - `voiceId != null` (and `language == null`): use the configured voice id.
class AssemblyVoiceSelection {
  const AssemblyVoiceSelection({
    required this.language,
    required this.voiceId,
    required this.autoSelected,
    required this.reason,
  });

  /// Full AssemblyAI language name (e.g. `Japanese`), or `null` when the
  /// configured voice should be used as-is.
  final String? language;

  /// Configured voice id to send, or `null` when AssemblyAI should pick the
  /// default voice for [language].
  final String? voiceId;

  /// True when this resolver chose a language instead of the configured voice.
  final bool autoSelected;

  /// Fixed-vocabulary reason (one of the `kAssemblyVoiceReason*` constants).
  final String reason;

  /// Diagnostics-safe description: reason + chosen language, never reply text.
  @override
  String toString() =>
      'AssemblyVoiceSelection(reason: $reason, language: $language, '
      'autoSelected: $autoSelected)';
}

/// Languages supported by the default `assemblyai-tts-1-1` model that this
/// resolver can produce. (AssemblyAI supports 25; only the ones we can detect
/// with reasonable confidence are listed.)
const String _japanese = 'Japanese';
const String _chineseMandarin = 'Chinese (Mandarin)';
const String _korean = 'Korean';
const String _arabic = 'Arabic';
const String _hebrew = 'Hebrew';
const String _hindi = 'Hindi';
const String _russian = 'Russian';

/// Minimum share of letters that must belong to one non-Latin script before
/// that script owns the reply. Mixed English + a little CJK (e.g. a quoted name)
/// stays with the configured voice.
const double _minScriptLetterShare = 0.20;

/// Minimum score for a Latin-script language to win, and how far ahead of the
/// runner-up it must be.
const int _minLatinScore = 2;
const double _latinDominanceRatio = 1.6;

/// Minimum weight of a single signal for it to count as distinctive.
const double _minStrongWeight = 1.5;

/// Resolves the AssemblyAI voice/language for a provider reply [text].
///
/// [configuredVoiceId] is the user's `assemblyVoiceId` and is returned
/// unchanged for English, ambiguous, unsupported and blank replies, and always
/// in [kAssemblyVoiceModeManual] mode.
AssemblyVoiceSelection resolveAssemblyVoice(
  String text,
  String configuredVoiceId,
  String voiceMode,
) {
  final voiceId = configuredVoiceId.trim();

  if (_isManualMode(voiceMode)) {
    return AssemblyVoiceSelection(
      language: null,
      voiceId: voiceId,
      autoSelected: false,
      reason: kAssemblyVoiceReasonManualMode,
    );
  }

  if (text.trim().isEmpty) {
    return AssemblyVoiceSelection(
      language: null,
      voiceId: voiceId,
      autoSelected: false,
      reason: kAssemblyVoiceReasonBlankText,
    );
  }

  // 1) Non-Latin scripts own the reply when they dominate its letters.
  final script = _dominantScript(text);
  if (script != null) {
    if (script.language == null) {
      return AssemblyVoiceSelection(
        language: null,
        voiceId: voiceId,
        autoSelected: false,
        reason: kAssemblyVoiceReasonUnsupportedScript,
      );
    }
    return AssemblyVoiceSelection(
      language: script.language,
      voiceId: null,
      autoSelected: true,
      reason: kAssemblyVoiceReasonScriptDetection,
    );
  }

  // 2) Latin script: conservative stopword + strong-diacritic scoring.
  final latin = _detectLatinLanguage(text);
  if (latin != null) {
    return AssemblyVoiceSelection(
      language: latin,
      voiceId: null,
      autoSelected: true,
      reason: kAssemblyVoiceReasonLatinDetection,
    );
  }

  // 3) English, neutral or low-confidence: keep the configured voice.
  return AssemblyVoiceSelection(
    language: null,
    voiceId: voiceId,
    autoSelected: false,
    reason: kAssemblyVoiceReasonLowConfidence,
  );
}

class _ScriptGuess {
  const _ScriptGuess(this.language);
  final String? language;
}

/// Returns the non-Latin script that owns [text], `null` when Latin letters
/// dominate (or there are no letters), or an unsupported-script guess with a
/// `null` language.
_ScriptGuess? _dominantScript(String text) {
  var latin = 0;
  var kana = 0;
  var han = 0;
  var hangul = 0;
  var arabic = 0;
  var hebrew = 0;
  var devanagari = 0;
  var cyrillic = 0;
  var otherLetters = 0;

  for (final rune in text.runes) {
    if (_isLatinLetter(rune)) {
      latin++;
    } else if (_isHiragana(rune) || _isKatakana(rune)) {
      kana++;
    } else if (_isHan(rune)) {
      han++;
    } else if (_isHangul(rune)) {
      hangul++;
    } else if (_isArabic(rune)) {
      arabic++;
    } else if (_isHebrew(rune)) {
      hebrew++;
    } else if (_isDevanagari(rune)) {
      devanagari++;
    } else if (_isCyrillic(rune)) {
      cyrillic++;
    } else if (_isOtherLetter(rune)) {
      otherLetters++;
    }
  }

  final total = latin + kana + han + hangul + arabic + hebrew + devanagari +
      cyrillic + otherLetters;
  if (total == 0) return null;

  // Japanese is mixed kana + kanji: count them together so kanji-heavy
  // Japanese sentences still resolve to Japanese (kana is checked first).
  final japaneseTotal = kana + han;
  final candidates = <String, int>{
    _japanese: japaneseTotal,
    _korean: hangul,
    _arabic: arabic,
    _hebrew: hebrew,
    _hindi: devanagari,
    _russian: cyrillic,
  };

  var bestLanguage = '';
  var bestCount = 0;
  candidates.forEach((language, count) {
    if (count > bestCount) {
      bestCount = count;
      bestLanguage = language;
    }
  });

  // Han without any kana means Mandarin Chinese, not Japanese.
  if (kana == 0 && han > 0 && han >= bestCount) {
    bestLanguage = _chineseMandarin;
    bestCount = han;
  }

  if (bestCount == 0) {
    // Letters exist but none are in a script we can name (e.g. Thai, Greek).
    if (otherLetters / total >= _minScriptLetterShare) {
      return const _ScriptGuess(null);
    }
    return null;
  }

  final share = bestCount / total;
  if (share < _minScriptLetterShare) return null;

  return _ScriptGuess(bestLanguage);
}

bool _isLatinLetter(int rune) {
  return (rune >= 0x41 && rune <= 0x5A) ||
      (rune >= 0x61 && rune <= 0x7A) ||
      // Latin-1 Supplement letters (0xD7 / 0xF7 are math symbols).
      (rune >= 0x00C0 && rune <= 0x00FF && !_isLatinExtendedOther(rune)) ||
      // Latin Extended-A.
      (rune >= 0x0100 && rune <= 0x017F) ||
      // Vietnamese Latin Extended Additional.
      (rune >= 0x1EA0 && rune <= 0x1EFF);
}

/// Greek/Cyrillic-adjacent code points that are not Latin, kept explicit so the
/// Latin counter never swallows them.
bool _isLatinExtendedOther(int rune) {
  // 0x00D7 (×) and 0x00F7 (÷) are math symbols, not letters.
  return rune == 0x00D7 || rune == 0x00F7;
}

bool _isHiragana(int rune) => rune >= 0x3040 && rune <= 0x309F;
bool _isKatakana(int rune) =>
    (rune >= 0x30A0 && rune <= 0x30FF) ||
    (rune >= 0x31F0 && rune <= 0x31FF) ||
    (rune >= 0xFF66 && rune <= 0xFF9D);
bool _isHan(int rune) =>
    (rune >= 0x4E00 && rune <= 0x9FFF) ||
    (rune >= 0x3400 && rune <= 0x4DBF) ||
    (rune >= 0xF900 && rune <= 0xFAFF);
bool _isHangul(int rune) =>
    (rune >= 0xAC00 && rune <= 0xD7AF) ||
    (rune >= 0x1100 && rune <= 0x11FF) ||
    (rune >= 0x3130 && rune <= 0x318F);
bool _isArabic(int rune) =>
    (rune >= 0x0600 && rune <= 0x06FF) ||
    (rune >= 0x0750 && rune <= 0x077F) ||
    (rune >= 0x08A0 && rune <= 0x08FF) ||
    (rune >= 0xFB50 && rune <= 0xFDFF) ||
    (rune >= 0xFE70 && rune <= 0xFEFF);
bool _isHebrew(int rune) => rune >= 0x0590 && rune <= 0x05FF;
bool _isDevanagari(int rune) => rune >= 0x0900 && rune <= 0x097F;
bool _isCyrillic(int rune) =>
    (rune >= 0x0400 && rune <= 0x04FF) ||
    (rune >= 0x0500 && rune <= 0x052F);

/// Any other Unicode letter (Thai, Greek, Georgian, …) that we cannot name.
bool _isOtherLetter(int rune) {
  if (rune < 0x0370) return false;
  if (_isHiragana(rune) ||
      _isKatakana(rune) ||
      _isHan(rune) ||
      _isHangul(rune) ||
      _isArabic(rune) ||
      _isHebrew(rune) ||
      _isDevanagari(rune) ||
      _isCyrillic(rune)) {
    return false;
  }
  // Basic Greek, Thai, Georgian, Armenian blocks are letters we skip.
  final greek = rune >= 0x0370 && rune <= 0x03FF;
  final thai = rune >= 0x0E00 && rune <= 0x0E7F;
  final georgian = rune >= 0x10A0 && rune <= 0x10FF;
  final armenian = rune >= 0x0530 && rune <= 0x058F;
  return greek || thai || georgian || armenian;
}

/// Conservative Latin-script language scoring.
///
/// Two signals, both cheap and dependency-free:
/// 1. strong diacritics that belong to essentially one language
///    (`ß`, `ñ`, `¿`, `ă`, `ơ`, `ı`, `ș`, …);
/// 2. distinctive stopwords (weighted 1, plus a few high-signal ones).
///
/// Requires `top >= 2` and `top >= 1.6 * second` (or `second == 0`) so
/// ambiguous / English text always falls back to the configured voice.
String? _detectLatinLanguage(String text) {
  final lower = text.toLowerCase();
  final words = lower
      .split(RegExp(r'[^a-zà-öø-ÿăâîșțğışçñáéíóúýãõêôàèìòùäëïöüßœ]+'))
      .where((w) => w.isNotEmpty)
      .toList(growable: false);
  if (words.isEmpty) return null;

  final scores = <String, double>{};
  // A language only counts when at least one *distinctive* signal (weight
  // >= 1.5: a language-specific diacritic or a high-signal stopword) supports
  // it. Weak generic words alone (`die`, `was`, `on`, …) that happen to be
  // English words too must never move an English reply off the configured
  // voice.
  final strong = <String>{};
  void add(String language, double points) {
    scores[language] = (scores[language] ?? 0) + points;
    if (points >= _minStrongWeight) strong.add(language);
  }

  // --- strong diacritics / orthographic markers -----------------------------
  if (lower.contains('ß')) add('German', 2);
  if (lower.contains('ñ') || lower.contains('¿') || lower.contains('¡')) {
    add('Spanish', 2);
  }
  if (lower.contains('ă') ||
      lower.contains('ș') ||
      lower.contains('ț') ||
      lower.contains('ş') ||
      lower.contains('ţ')) {
    add('Romanian', 2);
  }
  if (lower.contains('ơ') ||
      lower.contains('ư') ||
      lower.contains('đ') ||
      lower.contains('ạ') ||
      lower.contains('ả') ||
      lower.contains('ấ') ||
      lower.contains('ầ') ||
      lower.contains('ẩ') ||
      lower.contains('ẫ') ||
      lower.contains('ậ') ||
      lower.contains('ế') ||
      lower.contains('ề') ||
      lower.contains('ổ') ||
      lower.contains('ộ') ||
      lower.contains('ớ') ||
      lower.contains('ờ') ||
      lower.contains('ợ') ||
      lower.contains('ứ') ||
      lower.contains('ừ') ||
      lower.contains('ử') ||
      lower.contains('ự')) {
    add('Vietnamese', 3);
  }
  if (lower.contains('ı') ||
      lower.contains('ğ') ||
      lower.contains('ş') ||
      (lower.contains('ç') && words.contains('bir'))) {
    add('Turkish', 2);
  }
  if (lower.contains('ç') && !words.contains('bir')) add('Portuguese', 1);
  if (lower.contains('ã') || lower.contains('õ')) add('Portuguese', 2);
  if (lower.contains('ø') || lower.contains('æ')) add('Norwegian', 1);
  if (lower.contains('å')) add('Swedish', 1);
  if (lower.contains('œ')) add('French', 2);
  if (lower.contains('ä') || lower.contains('ö')) {
    // Shared by German / Swedish / Finnish: contributes to German only with a
    // supporting German stopword so it stays conservative.
    if (words.any(_germanWords.contains)) add('German', 1);
  }
  if (lower.contains('ü')) {
    if (words.any(_germanWords.contains)) add('German', 1);
    if (words.any(_turkishWords.contains)) add('Turkish', 1);
  }

  // --- stopword scoring -----------------------------------------------------
  for (final word in words) {
    for (final entry in _latinStopwords.entries) {
      final weight = entry.value[word];
      if (weight != null) add(entry.key, weight);
    }
  }

  if (scores.isEmpty) return null;
  // Drop languages that only accumulated weak, ambiguous evidence.
  scores.removeWhere((language, _) => !strong.contains(language));
  if (scores.isEmpty) return null;
  final ranked = scores.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final top = ranked.first;
  final second = ranked.length > 1 ? ranked[1].value : 0.0;
  if (top.value < _minLatinScore) return null;
  if (second > 0 && top.value < second * _latinDominanceRatio) return null;
  return top.key;
}

/// High-signal words that mark a language with little overlap with the others.
const Map<String, Map<String, double>> _latinStopwords = {
  'Spanish': {
    'que': 1, 'de': 1, 'el': 1, 'la': 1, 'los': 1, 'las': 1, 'un': 1,
    'una': 1, 'por': 1, 'para': 1, 'con': 1, 'está': 1.5, 'están': 1.5,
    'pero': 1.5, 'también': 1.5, 'puedo': 1.5, 'puedes': 1.5, 'tienes': 1.5,
    'ahora': 1.5, 'muy': 1, 'más': 1.5, 'aquí': 1.5, 'hola': 1.5, 'gracias': 1.5,
    'porque': 1.5, 'cuando': 1.5, 'donde': 1.5, 'nada': 1, 'todo': 1, 'eso': 1,
  },
  'French': {
    'le': 1, 'les': 1, 'des': 1, 'du': 1, 'une': 1, 'est': 1, 'et': 1,
    'vous': 1.5, 'je': 1.5, 'nous': 1.5, 'pas': 1.5, 'avec': 1, 'pour': 1,
    'dans': 1, 'sur': 1, 'ce': 1, 'qui': 1, 'que': 1, 'mais': 1.5, 'aussi': 1.5,
    'merci': 1.5, 'bonjour': 1.5, 'très': 1.5, 'être': 1, 'suis': 1.5, 'peut': 1,
    'fait': 1, 'votre': 1.5, 'c\'est': 1.5, 'sont': 1,
  },
  'German': {
    'der': 1, 'die': 1, 'das': 1, 'und': 1, 'ich': 1, 'du': 1, 'nicht': 1.5,
    'ist': 1, 'mit': 1, 'ein': 1, 'eine': 1, 'auf': 1, 'für': 1.5, 'sie': 1,
    'wir': 1, 'ihre': 1.5, 'kann': 1.5, 'haben': 1, 'sind': 1, 'aber': 1.5,
    'auch': 1.5, 'sehr': 1.5, 'danke': 1.5, 'hallo': 1.5, 'bitte': 1.5,
    'jetzt': 1.5, 'noch': 1, 'wie': 1, 'was': 1,
  },
  'Italian': {
    'il': 1, 'lo': 1, 'gli': 1, 'le': 1, 'di': 1, 'che': 1, 'non': 1,
    'sono': 1, 'hai': 1, 'ciao': 1.5, 'grazie': 1.5, 'come': 1.5, 'adesso': 1.5,
    'molto': 1.5, 'anche': 1.5, 'perché': 1.5, 'però': 1.5, 'questo': 1.5,
    'questa': 1.5, 'essere': 1, 'puoi': 1.5, 'ecco': 1.5, 'bene': 1.5,
  },
  'Portuguese': {
    'não': 1.5, 'você': 1.5, 'vocês': 1.5, 'obrigado': 1.5, 'obrigada': 1.5,
    'olá': 1.5, 'então': 1.5, 'muito': 1, 'isso': 1.5, 'isto': 1.5, 'são': 1,
    'está': 1, 'também': 1, 'agora': 1.5, 'pode': 1, 'fazer': 1.5, 'estou': 1.5,
    'com': 1, 'uma': 1, 'para': 1, 'por': 1, 'mas': 1,
  },
  'Dutch': {
    'de': 0.5, 'het': 1, 'een': 1, 'zijn': 1.5, 'is': 1, 'niet': 1.5,
    'ik': 1.5, 'je': 1.5, 'we': 1, 'maar': 1.5, 'met': 1, 'van': 1, 'voor': 1,
    'dank': 1.5, 'hallo': 1.5, 'kan': 1, 'nederlands': 1.5, 'ook': 1.5,
    'nog': 1.5, 'wat': 1, 'hoe': 1,
  },
  'Swedish': {
    'och': 1.5, 'jag': 1.5, 'att': 1, 'det': 1, 'är': 1.5, 'inte': 1.5,
    'med': 1, 'för': 1, 'ett': 1, 'tack': 1.5, 'hej': 1.5, 'kan': 1,
    'svenska': 1.5, 'mycket': 1.5, 'också': 1.5, 'hur': 1.5, 'men': 1,
  },
  'Norwegian': {
    'og': 1, 'jeg': 1.5, 'ikke': 1.5, 'det': 1, 'er': 1, 'til': 1, 'på': 1,
    'med': 1, 'for': 1, 'takk': 1.5, 'hei': 1.5, 'kan': 1, 'norsk': 1.5,
    'veldig': 1.5, 'også': 1.5, 'hvordan': 1.5, 'hva': 1.5,
  },
  'Danish': {
    'og': 1, 'jeg': 1.5, 'ikke': 1.5, 'det': 1, 'er': 1, 'til': 1, 'på': 1,
    'med': 1, 'for': 1, 'tak': 1.5, 'hej': 1.5, 'kan': 1, 'dansk': 1.5,
    'meget': 1.5, 'også': 1.5, 'hvordan': 1.5, 'hvad': 1.5,
  },
  'Finnish': {
    'ja': 1, 'minä': 1.5, 'en': 1.5, 'on': 1, 'ei': 1.5, 'kiitos': 1.5,
    'hei': 1.5, 'suomi': 1.5, 'suomea': 1.5, 'paljon': 1.5, 'myös': 1.5,
    'miten': 1.5, 'nyt': 1.5, 'mutta': 1.5, 'voit': 1.5,
  },
  'Romanian': {
    'și': 1.5, 'sunt': 1.5, 'este': 1, 'nu': 1.5, 'dar': 1.5, 'pentru': 1.5,
    'mulțumesc': 1.5, 'bună': 1.5, 'română': 1.5, 'cum': 1.5, 'pot': 1.5,
    'acum': 1.5, 'foarte': 1.5, 'mai': 1, 'din': 1,
  },
  'Turkish': {
    've': 1, 'bir': 1, 'için': 1.5, 'bu': 1, 'değil': 1.5, 'çok': 1.5,
    'merhaba': 1.5, 'teşekkür': 1.5, 'teşekkürler': 1.5, 'nasıl': 1.5,
    'türkçe': 1.5, 'şimdi': 1.5, 'ama': 1.5, 'ben': 1.5, 'sen': 1.5,
  },
  'Vietnamese': {
    'và': 1.5, 'là': 1.5, 'của': 1.5, 'không': 1.5, 'có': 1, 'xin': 1.5,
    'chào': 1.5, 'cảm': 1.5, 'ơn': 1.5, 'tiếng': 1.5, 'việt': 1.5,
    'này': 1.5, 'nhưng': 1.5, 'tôi': 1.5, 'bạn': 1.5,
  },
};

const Set<String> _germanWords = {
  'der', 'die', 'das', 'und', 'ich', 'nicht', 'ist', 'mit', 'ein', 'eine',
  'auf', 'für', 'sie', 'wir', 'kann', 'haben', 'sind', 'aber', 'auch', 'sehr',
};

const Set<String> _turkishWords = {
  've', 'bir', 'için', 'bu', 'değil', 'çok', 'merhaba', 'nasıl', 'şimdi',
  'ama', 'ben', 'sen',
};
