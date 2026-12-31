import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VoiceSettings wake-word defaults', () {
    test('exposes the documented defaults', () {
      const settings = VoiceSettings();
      expect(settings.wakeWordEnabled, isTrue);
      expect(settings.wakeWord, 'gerald');
      expect(settings.proceedWord, 'proceed');
      expect(settings.wakeThreshold, 0.15);
      expect(VoiceSettings.defaultWakeWord, 'gerald');
      expect(VoiceSettings.defaultProceedWord, 'proceed');
      expect(VoiceSettings.defaultWakeThreshold, 0.15);
      expect(VoiceSettings.minWakeThreshold, 0.05);
      expect(VoiceSettings.maxWakeThreshold, 0.9);
    });

    test('keeps the existing API/model defaults untouched', () {
      const settings = VoiceSettings();
      expect(settings.metaModel, 'muse-ember-1.1');
      expect(settings.assemblyVoiceId, 'aai-montgomery');
      expect(settings.reasoningEffort, 'minimal');
      expect(settings.assemblyAiApiKey, '');
      expect(settings.metaApiKey, '');
      expect(settings.isConfigured, isFalse);
    });

    test('normalizedProceedWord is lowercase and falls back when blank', () {
      expect(const VoiceSettings(proceedWord: '  DisPatch ').normalizedProceedWord, 'dispatch');
      expect(const VoiceSettings(proceedWord: 'go ahead').normalizedProceedWord, 'go ahead');
      expect(const VoiceSettings(proceedWord: '').normalizedProceedWord, 'proceed');
      expect(const VoiceSettings(proceedWord: '   ').normalizedProceedWord, 'proceed');
    });
  });

  group('VoiceSettings.copyWith', () {
    test('overrides only the named fields', () {
      const base = VoiceSettings(
        assemblyAiApiKey: 'assembly',
        metaApiKey: 'meta',
        wakeWord: 'hey gerald',
        proceedWord: 'dispatch',
        wakeThreshold: 0.4,
      );
      final disabled = base.copyWith(wakeWordEnabled: false);
      expect(disabled.wakeWordEnabled, isFalse);
      expect(disabled.wakeWord, 'hey gerald');
      expect(disabled.proceedWord, 'dispatch');
      expect(disabled.wakeThreshold, 0.4);
      expect(disabled.assemblyAiApiKey, 'assembly');
      expect(disabled.metaApiKey, 'meta');
      expect(disabled.isConfigured, isTrue);

      final updated = base.copyWith(
        wakeWord: 'gerald',
        proceedWord: 'proceed',
        wakeThreshold: 0.15,
      );
      expect(updated.wakeWord, 'gerald');
      expect(updated.proceedWord, 'proceed');
      expect(updated.wakeThreshold, 0.15);
      expect(updated.wakeWordEnabled, isTrue);
    });

    test('copyWith with no arguments preserves every field', () {
      const base = VoiceSettings(
        assemblyAiApiKey: 'a',
        metaApiKey: 'm',
        metaModel: 'custom-model',
        assemblyVoiceId: 'custom-voice',
        reasoningEffort: 'high',
        wakeWordEnabled: false,
        wakeWord: 'hey gerald',
        proceedWord: 'send it',
        wakeThreshold: 0.6,
      );
      final copy = base.copyWith();
      expect(copy.assemblyAiApiKey, 'a');
      expect(copy.metaApiKey, 'm');
      expect(copy.metaModel, 'custom-model');
      expect(copy.assemblyVoiceId, 'custom-voice');
      expect(copy.reasoningEffort, 'high');
      expect(copy.wakeWordEnabled, isFalse);
      expect(copy.wakeWord, 'hey gerald');
      expect(copy.proceedWord, 'send it');
      expect(copy.wakeThreshold, 0.6);
    });

    test('re-enabling the wake word only flips the flag', () {
      const disabled = VoiceSettings(wakeWordEnabled: false);
      expect(disabled.copyWith(wakeWordEnabled: true).wakeWordEnabled, isTrue);
    });

    test('alwaysAllowTools defaults false and copyWith flips it alone', () {
      const base = VoiceSettings(wakeWord: 'hey gerald', proceedWord: 'send it');
      expect(base.alwaysAllowTools, isFalse);

      final allowed = base.copyWith(alwaysAllowTools: true);
      expect(allowed.alwaysAllowTools, isTrue);
      expect(allowed.wakeWord, 'hey gerald');
      expect(allowed.proceedWord, 'send it');
      expect(allowed.wakeWordEnabled, isTrue);

      final copy = allowed.copyWith();
      expect(copy.alwaysAllowTools, isTrue);
      expect(allowed.copyWith(alwaysAllowTools: false).alwaysAllowTools, isFalse);
    });
  });

  group('VoiceSettings.parseWakeThreshold', () {
    test('parses valid numbers', () {
      expect(VoiceSettings.parseWakeThreshold('0.5'), 0.5);
      expect(VoiceSettings.parseWakeThreshold(' 0.25 '), 0.25);
      expect(VoiceSettings.parseWakeThreshold('0.9'), 0.9);
      expect(VoiceSettings.parseWakeThreshold('0.05'), 0.05);
    });

    test('falls back to the default for missing or garbage values', () {
      expect(VoiceSettings.parseWakeThreshold(null), VoiceSettings.defaultWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold(''), VoiceSettings.defaultWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('   '), VoiceSettings.defaultWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('loud'), VoiceSettings.defaultWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('0.25x'), VoiceSettings.defaultWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('NaN'), VoiceSettings.defaultWakeThreshold);
    });

    test('clamps out-of-range numbers to the bounds', () {
      expect(VoiceSettings.parseWakeThreshold('0'), VoiceSettings.minWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('-3'), VoiceSettings.minWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('0.049'), VoiceSettings.minWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('1'), VoiceSettings.maxWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('42.5'), VoiceSettings.maxWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('Infinity'), VoiceSettings.maxWakeThreshold);
      expect(VoiceSettings.parseWakeThreshold('-Infinity'), VoiceSettings.minWakeThreshold);
    });
  });

  group('VoiceSettings.assemblyVoiceMode', () {
    test('defaults to auto_language', () {
      const settings = VoiceSettings();
      expect(settings.assemblyVoiceMode, 'auto_language');
      expect(settings.assemblyVoiceMode, VoiceSettings.assemblyVoiceAutoLanguage);
      expect(settings.assemblyVoiceMode, VoiceSettings.defaultAssemblyVoiceMode);
      expect(settings.isAssemblyVoiceAuto, isTrue);
      expect(VoiceSettings.assemblyVoiceManual, 'manual');
    });

    test('normalizes aliases and garbage', () {
      expect(VoiceSettings.normalizeAssemblyVoiceMode('auto_language'), 'auto_language');
      expect(VoiceSettings.normalizeAssemblyVoiceMode(' AUTO '), 'auto_language');
      expect(VoiceSettings.normalizeAssemblyVoiceMode('language'), 'auto_language');
      expect(VoiceSettings.normalizeAssemblyVoiceMode('manual'), 'manual');
      expect(VoiceSettings.normalizeAssemblyVoiceMode(' Fixed '), 'manual');
      expect(VoiceSettings.normalizeAssemblyVoiceMode('voice_id'), 'manual');
      expect(VoiceSettings.normalizeAssemblyVoiceMode(null), 'auto_language');
      expect(VoiceSettings.normalizeAssemblyVoiceMode(''), 'auto_language');
      expect(VoiceSettings.normalizeAssemblyVoiceMode('nonsense'), 'auto_language');
    });

    test('copyWith sets and preserves the mode', () {
      const base = VoiceSettings(assemblyVoiceId: 'custom-voice');
      expect(base.copyWith().assemblyVoiceMode, 'auto_language');
      final manual = base.copyWith(assemblyVoiceMode: 'manual');
      expect(manual.assemblyVoiceMode, 'manual');
      expect(manual.isAssemblyVoiceAuto, isFalse);
      expect(manual.assemblyVoiceId, 'custom-voice');
      expect(manual.copyWith(wakeWord: 'hey gerald').assemblyVoiceMode, 'manual');
      // Garbage is normalized on the way in.
      expect(base.copyWith(assemblyVoiceMode: 'garbage').assemblyVoiceMode, 'auto_language');
      expect(base.copyWith(assemblyVoiceMode: 'fixed').assemblyVoiceMode, 'manual');
    });

    test('secure store round-trips under gerald.assemblyai.voice_mode', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();

      // Missing key falls back to the default.
      expect((await store.load()).assemblyVoiceMode, 'auto_language');

      await store.save(const VoiceSettings(assemblyVoiceMode: 'manual'));
      expect(raw['gerald.assemblyai.voice_mode'], 'manual');
      expect((await store.load()).assemblyVoiceMode, 'manual');

      await store.save(const VoiceSettings(assemblyVoiceMode: 'auto_language'));
      expect(raw['gerald.assemblyai.voice_mode'], 'auto_language');
      expect((await store.load()).assemblyVoiceMode, 'auto_language');
    });

    test('a garbage persisted mode falls back to auto_language', () async {
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'gerald.assemblyai.voice_mode': 'maybe',
      });
      expect((await SecureVoiceSettingsStore().load()).assemblyVoiceMode, 'auto_language');
    });

    test('saving the mode leaves the voice id key untouched', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();
      await store.save(
        const VoiceSettings(assemblyVoiceId: 'aai-montgomery', assemblyVoiceMode: 'manual'),
      );
      expect(raw['gerald.assemblyai.voice_id'], 'aai-montgomery');
      expect(raw['gerald.assemblyai.voice_mode'], 'manual');
    });
  });

  group('VoiceSettings STT provider', () {
    test('defaults keep AssemblyAI cloud and the bundled pack', () {
      const settings = VoiceSettings();
      expect(settings.sttProvider, 'assemblyai');
      expect(settings.sttProvider, VoiceSettings.defaultSttProvider);
      expect(settings.sttProvider, VoiceSettings.sttProviderAssemblyAi);
      expect(settings.usesTinyAsr, isFalse);
      expect(settings.tinyAsrModelPack, 'en-es-it-pt');
      expect(settings.tinyAsrLanguage, 'auto');
      expect(settings.tinyAsrModelDir, '');
      expect(VoiceSettings.defaultTinyAsrModelPack, 'en-es-it-pt');
      expect(VoiceSettings.defaultTinyAsrLanguage, 'auto');
      expect(VoiceSettings.tinyAsrLanguages, ['en', 'es', 'it', 'pt']);
    });

    test('normalizes providers and aliases', () {
      expect(VoiceSettings.normalizeSttProvider('assemblyai'), 'assemblyai');
      expect(VoiceSettings.normalizeSttProvider('cloud'), 'assemblyai');
      expect(VoiceSettings.normalizeSttProvider('tinyasr_local'), 'tinyasr_local');
      expect(VoiceSettings.normalizeSttProvider(' Local '), 'tinyasr_local');
      expect(VoiceSettings.normalizeSttProvider('tinyasr'), 'tinyasr_local');
      expect(VoiceSettings.normalizeSttProvider(null), 'assemblyai');
      expect(VoiceSettings.normalizeSttProvider(''), 'assemblyai');
      expect(VoiceSettings.normalizeSttProvider('nonsense'), 'assemblyai');
    });

    test('normalizes languages onto auto/en/es/it/pt', () {
      expect(VoiceSettings.normalizeTinyAsrLanguage('auto'), 'auto');
      expect(VoiceSettings.normalizeTinyAsrLanguage(' EN '), 'en');
      expect(VoiceSettings.normalizeTinyAsrLanguage('Spanish'), 'es');
      expect(VoiceSettings.normalizeTinyAsrLanguage('italian'), 'it');
      expect(VoiceSettings.normalizeTinyAsrLanguage('pt'), 'pt');
      expect(VoiceSettings.normalizeTinyAsrLanguage(null), 'auto');
      expect(VoiceSettings.normalizeTinyAsrLanguage('ja'), 'auto');
      expect(VoiceSettings.normalizeTinyAsrLanguage('nonsense'), 'auto');
    });

    test('copyWith sets and preserves the four fields', () {
      const base = VoiceSettings(metaApiKey: 'm');
      final local = base.copyWith(
        sttProvider: 'tinyasr_local',
        tinyAsrLanguage: 'es',
        tinyAsrModelDir: r'C:\models',
      );
      expect(local.sttProvider, 'tinyasr_local');
      expect(local.usesTinyAsr, isTrue);
      expect(local.tinyAsrLanguage, 'es');
      expect(local.tinyAsrModelDir, r'C:\models');
      expect(local.tinyAsrModelPack, 'en-es-it-pt');
      expect(local.metaApiKey, 'm');
      final copy = local.copyWith();
      expect(copy.sttProvider, 'tinyasr_local');
      expect(copy.tinyAsrLanguage, 'es');
      expect(copy.tinyAsrModelDir, r'C:\models');
      // Garbage is normalized on the way in.
      expect(base.copyWith(sttProvider: 'garbage').sttProvider, 'assemblyai');
      expect(base.copyWith(tinyAsrLanguage: 'garbage').tinyAsrLanguage, 'auto');
    });

    test('secure store round-trips under the gerald.stt/tinyasr keys', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();

      // Missing keys fall back to the defaults.
      final defaults = await store.load();
      expect(defaults.sttProvider, 'assemblyai');
      expect(defaults.tinyAsrModelPack, 'en-es-it-pt');
      expect(defaults.tinyAsrLanguage, 'auto');
      expect(defaults.tinyAsrModelDir, '');

      await store.save(
        const VoiceSettings(
          sttProvider: 'tinyasr_local',
          tinyAsrModelPack: 'en-es-it-pt',
          tinyAsrLanguage: 'it',
          tinyAsrModelDir: r'D:\tiny',
        ),
      );
      expect(raw['gerald.stt.provider'], 'tinyasr_local');
      expect(raw['gerald.tinyasr.model_pack'], 'en-es-it-pt');
      expect(raw['gerald.tinyasr.language'], 'it');
      expect(raw['gerald.tinyasr.model_dir'], r'D:\tiny');
      final loaded = await store.load();
      expect(loaded.sttProvider, 'tinyasr_local');
      expect(loaded.usesTinyAsr, isTrue);
      expect(loaded.tinyAsrLanguage, 'it');
      expect(loaded.tinyAsrModelDir, r'D:\tiny');
    });

    test('garbage persisted provider/language fall back to defaults', () async {
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'gerald.stt.provider': 'maybe',
        'gerald.tinyasr.language': 'klingon',
      });
      final loaded = await SecureVoiceSettingsStore().load();
      expect(loaded.sttProvider, 'assemblyai');
      expect(loaded.tinyAsrLanguage, 'auto');
    });

    test('saving STT fields leaves existing keys untouched', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();
      await store.save(
        const VoiceSettings(
          assemblyAiApiKey: 'assembly',
          metaApiKey: 'meta',
          sttProvider: 'tinyasr_local',
          tinyAsrLanguage: 'en',
          tinyAsrModelDir: '',
        ),
      );
      expect(raw['gerald.assemblyai.api_key'], 'assembly');
      expect(raw['gerald.meta.api_key'], 'meta');
      expect(raw['gerald.stt.provider'], 'tinyasr_local');
      expect(raw['gerald.tinyasr.language'], 'en');
      // The optional dir is stored as a delete when blank.
      expect(raw['gerald.tinyasr.model_dir'], isNull);
    });
  });

  group('MemoryVoiceSettingsStore', () {
    test('round-trips every wake-word field', () async {
      final store = MemoryVoiceSettingsStore();
      expect((await store.load()).wakeWordEnabled, isTrue);

      final saved = const VoiceSettings(
        assemblyAiApiKey: 'assembly',
        metaApiKey: 'meta',
        wakeWordEnabled: false,
        wakeWord: 'hey gerald',
        proceedWord: 'dispatch',
        wakeThreshold: 0.6,
      );
      await store.save(saved);
      final loaded = await store.load();
      expect(loaded.assemblyAiApiKey, 'assembly');
      expect(loaded.metaApiKey, 'meta');
      expect(loaded.wakeWordEnabled, isFalse);
      expect(loaded.wakeWord, 'hey gerald');
      expect(loaded.proceedWord, 'dispatch');
      expect(loaded.wakeThreshold, 0.6);
      expect(loaded.isConfigured, isTrue);
    });
  });

  group('SecureVoiceSettingsStore wake-word keys', () {
    test('missing keys fall back to defaults', () async {
      FlutterSecureStorage.setMockInitialValues(<String, String>{});
      final settings = await SecureVoiceSettingsStore().load();
      expect(settings.wakeWordEnabled, isTrue);
      expect(settings.wakeWord, 'gerald');
      expect(settings.proceedWord, 'proceed');
      expect(settings.wakeThreshold, VoiceSettings.defaultWakeThreshold);
      expect(settings.assemblyAiApiKey, '');
      expect(settings.isConfigured, isFalse);
    });

    test('save writes the documented keys and load reads them back', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();
      await store.save(
        const VoiceSettings(
          assemblyAiApiKey: 'assembly',
          metaApiKey: 'meta',
          wakeWordEnabled: false,
          wakeWord: 'hey gerald',
          proceedWord: 'dispatch',
          wakeThreshold: 0.6,
        ),
      );
      expect(raw['gerald.wakeword.enabled'], 'false');
      expect(raw['gerald.wakeword.word'], 'hey gerald');
      expect(raw['gerald.wakeword.proceed_word'], 'dispatch');
      expect(raw['gerald.wakeword.threshold'], '0.600');
      // API keys keep their existing keys.
      expect(raw['gerald.assemblyai.api_key'], 'assembly');
      expect(raw['gerald.meta.api_key'], 'meta');

      final loaded = await store.load();
      expect(loaded.wakeWordEnabled, isFalse);
      expect(loaded.wakeWord, 'hey gerald');
      expect(loaded.proceedWord, 'dispatch');
      expect(loaded.wakeThreshold, 0.6);
      expect(loaded.isConfigured, isTrue);
    });

    test('enabled is stored as true/false text', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();
      await store.save(const VoiceSettings());
      expect(raw['gerald.wakeword.enabled'], 'true');
      expect((await store.load()).wakeWordEnabled, isTrue);
    });

    test('blank labels fall back to defaults and threshold is clamped on load', () async {
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'gerald.wakeword.enabled': 'false',
        'gerald.wakeword.word': '   ',
        'gerald.wakeword.proceed_word': '',
        'gerald.wakeword.threshold': '5',
      });
      final loaded = await SecureVoiceSettingsStore().load();
      expect(loaded.wakeWordEnabled, isFalse);
      expect(loaded.wakeWord, VoiceSettings.defaultWakeWord);
      expect(loaded.proceedWord, VoiceSettings.defaultProceedWord);
      expect(loaded.wakeThreshold, VoiceSettings.maxWakeThreshold);
    });

    test('garbage threshold or enabled value falls back to the default', () async {
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'gerald.wakeword.enabled': 'maybe',
        'gerald.wakeword.threshold': 'not-a-number',
      });
      final loaded = await SecureVoiceSettingsStore().load();
      expect(loaded.wakeWordEnabled, isTrue);
      expect(loaded.wakeThreshold, VoiceSettings.defaultWakeThreshold);
    });

    test('a persisted 0.05 sensitivity is clamped up to the 0.15 floor', () async {
      // Repro: 0.05 -> effective 0.755 on the hey_gerald head, inside the
      // 0.70-0.80 media-bleed band, so videos self-activated the wake word.
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'gerald.wakeword.threshold': '0.050',
      });
      final loaded = await SecureVoiceSettingsStore().load();
      expect(loaded.wakeThreshold, 0.15);
      expect(
        loaded.wakeThreshold,
        VoiceSettings.minPersistedWakeThreshold,
      );
      // Anything above the floor is kept verbatim.
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'gerald.wakeword.threshold': '0.400',
      });
      expect((await SecureVoiceSettingsStore().load()).wakeThreshold, 0.4);
      // A missing key still yields the fresh-install default.
      FlutterSecureStorage.setMockInitialValues(<String, String>{});
      expect(
        (await SecureVoiceSettingsStore().load()).wakeThreshold,
        VoiceSettings.defaultWakeThreshold,
      );
    });

    test('save clamps an out-of-range threshold before writing', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      await SecureVoiceSettingsStore().save(
        const VoiceSettings(wakeThreshold: 7),
      );
      expect(raw['gerald.wakeword.threshold'], '0.900');
    });

    test('alwaysAllowTools round-trips under its own key', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();

      // Default when the key is missing.
      expect((await store.load()).alwaysAllowTools, isFalse);

      await store.save(const VoiceSettings(alwaysAllowTools: true));
      expect(raw['gerald.tools.always_allow'], 'true');
      expect((await store.load()).alwaysAllowTools, isTrue);

      await store.save(const VoiceSettings(alwaysAllowTools: false));
      expect(raw['gerald.tools.always_allow'], 'false');
      expect((await store.load()).alwaysAllowTools, isFalse);
    });

    test('a garbage alwaysAllowTools value falls back to false', () async {
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'gerald.tools.always_allow': 'maybe',
      });
      expect((await SecureVoiceSettingsStore().load()).alwaysAllowTools, isFalse);
    });

    test('the always-allow toggle leaves the wake-word keys untouched', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();
      await store.save(
        const VoiceSettings(
          wakeWordEnabled: false,
          wakeWord: 'hey gerald',
          proceedWord: 'dispatch',
          wakeThreshold: 0.6,
        ),
      );
      // Simulate the Ctrl+1 panel: re-save a copy that only flips the toggle.
      final loaded = await store.load();
      await store.save(loaded.copyWith(alwaysAllowTools: true));

      expect(raw['gerald.tools.always_allow'], 'true');
      expect(raw['gerald.wakeword.enabled'], 'false');
      expect(raw['gerald.wakeword.word'], 'hey gerald');
      expect(raw['gerald.wakeword.proceed_word'], 'dispatch');
      expect(raw['gerald.wakeword.threshold'], '0.600');
    });

    test('wake-word values are never stored under API-key keys', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      await SecureVoiceSettingsStore().save(
        const VoiceSettings(
          wakeWord: 'gerald',
          proceedWord: 'proceed',
        ),
      );
      expect(raw['gerald.assemblyai.api_key'], isNull);
      expect(raw['gerald.meta.api_key'], isNull);
      expect(raw['gerald.wakeword.word'], 'gerald');
      expect(raw['gerald.wakeword.proceed_word'], 'proceed');
    });
  });
}
