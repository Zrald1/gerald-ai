import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/assembly_voice_resolver.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';

void main() {
  const configured = 'aai-montgomery';

  AssemblyVoiceSelection auto(String text) =>
      resolveAssemblyVoice(text, configured, VoiceSettings.assemblyVoiceAutoLanguage);

  void expectAutoLanguage(String text, String language) {
    final selection = auto(text);
    expect(selection.language, language, reason: 'text: $text');
    expect(selection.voiceId, isNull);
    expect(selection.autoSelected, isTrue);
    expect(selection.reason, isNotEmpty);
  }

  void expectConfiguredVoice(String text) {
    final selection = auto(text);
    expect(selection.language, isNull, reason: 'text: $text');
    expect(selection.voiceId, configured);
    expect(selection.autoSelected, isFalse);
  }

  group('resolveAssemblyVoice non-Latin scripts', () {
    test('Japanese kana text selects Japanese', () {
      expectAutoLanguage('こんにちは、元気ですか。', 'Japanese');
      expectAutoLanguage('テストを実行しました', 'Japanese');
    });

    test('Japanese with kanji and kana still selects Japanese', () {
      expectAutoLanguage('今日はいい天気ですね。', 'Japanese');
    });

    test('Han ideographs without kana select Chinese (Mandarin)', () {
      expectAutoLanguage('你好，今天天气很好。', 'Chinese (Mandarin)');
      expectAutoLanguage('我已经完成了任务', 'Chinese (Mandarin)');
    });

    test('Hangul selects Korean', () {
      expectAutoLanguage('안녕하세요, 오늘 날씨가 좋네요.', 'Korean');
    });

    test('Arabic script selects Arabic', () {
      expectAutoLanguage('مرحبا، كيف حالك اليوم؟', 'Arabic');
    });

    test('Hebrew script selects Hebrew', () {
      expectAutoLanguage('שלום, מה שלומך היום?', 'Hebrew');
    });

    test('Devanagari selects Hindi', () {
      expectAutoLanguage('नमस्ते, आप कैसे हैं?', 'Hindi');
    });

    test('Cyrillic selects Russian', () {
      expectAutoLanguage('Привет, как дела сегодня?', 'Russian');
    });

    test('a short non-Latin fragment inside English stays with the configured voice', () {
      // Below the 20% script share: do not switch languages.
      expectConfiguredVoice(
        'The Japanese word for hello is こんにちは and it is used every day by many people.',
      );
    });

    test('unsupported scripts fall back to the configured voice', () {
      expectConfiguredVoice('สวัสดีครับ วันนี้อากาศดีมาก');
      expect(auto('สวัสดีครับ วันนี้อากาศดีมาก').reason, 'unsupported_script');
    });
  });

  group('resolveAssemblyVoice Latin languages', () {
    test('Spanish selects Spanish', () {
      expectAutoLanguage(
        'Hola, ¿cómo estás? Ahora puedo ayudarte con eso, pero necesito más detalles.',
        'Spanish',
      );
    });

    test('French selects French', () {
      expectAutoLanguage(
        'Bonjour, je suis prêt. Merci beaucoup, mais je ne pas compris votre demande.',
        'French',
      );
    });

    test('German selects German', () {
      expectAutoLanguage(
        'Hallo, ich kann das für dich machen. Das ist sehr gut und ich habe Zeit.',
        'German',
      );
    });

    test('Italian selects Italian', () {
      expectAutoLanguage(
        'Ciao, come stai? Adesso posso aiutarti, ma questo è molto importante.',
        'Italian',
      );
    });

    test('Portuguese selects Portuguese', () {
      expectAutoLanguage(
        'Olá, você está bem? Muito obrigado, não posso fazer isso agora, mas então está certo.',
        'Portuguese',
      );
    });

    test('English replies keep the configured voice', () {
      expectConfiguredVoice('Hello, I can help you with that right now.');
      expectConfiguredVoice('The file was read and the command finished.');
    });

    test('ambiguous or short Latin text falls back', () {
      expectConfiguredVoice('ok');
      expectConfiguredVoice('Hello world');
      expectConfiguredVoice('Bonjour hello');
      expectConfiguredVoice('Hello, bonjour, hola, hallo, ciao.');
      final ambiguous = auto('Hello, bonjour, hola, hallo, ciao.');
      expect(ambiguous.reason, 'low_confidence');
    });

    test('blank text keeps the configured voice', () {
      expectConfiguredVoice('');
      expectConfiguredVoice('   ');
      expect(auto('   ').reason, 'blank_text');
    });
  });

  group('resolveAssemblyVoice manual mode and diagnostics', () {
    test('manual mode never sends a language', () {
      for (final text in [
        'こんにちは、元気ですか。',
        'Hola, ¿cómo estás?',
        '你好，今天天气很好。',
        '',
      ]) {
        final selection = resolveAssemblyVoice(
          text,
          configured,
          VoiceSettings.assemblyVoiceManual,
        );
        expect(selection.language, isNull);
        expect(selection.voiceId, configured);
        expect(selection.autoSelected, isFalse);
        expect(selection.reason, 'manual_mode');
      }
    });

    test('reason/toString never echo the reply text', () {
      const secretReply = 'Hola, mi clave secreta es sk-live-12345.';
      final selection = auto(secretReply);
      expect(selection.toString().contains('sk-live'), isFalse);
      expect(selection.toString().contains('clave'), isFalse);
      expect(selection.reason.contains('clave'), isFalse);
      // Fixed vocabulary only.
      expect(
        selection.reason,
        anyOf(
          'latin_detection',
          'script_detection',
          'low_confidence',
          'unsupported_script',
          'blank_text',
          'manual_mode',
        ),
      );
    });

    test('configured voice id is trimmed and passed through', () {
      final selection = resolveAssemblyVoice(
        'Hello there.',
        '  aai-montgomery  ',
        VoiceSettings.assemblyVoiceAutoLanguage,
      );
      expect(selection.voiceId, 'aai-montgomery');
    });
  });
}
