import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// User-configurable voice/AI settings.
///
/// Secrets live only in secure storage and are never written to logs or the
/// project tree. Model/voice values are editable because Meta and AssemblyAI
/// can add versions over time, but the defaults are the user's requested
/// production choices.
class VoiceSettings {
  const VoiceSettings({
    this.assemblyAiApiKey = '',
    this.metaApiKey = '',
    this.metaModel = defaultMetaModel,
    this.assemblyVoiceId = defaultAssemblyVoiceId,
    this.assemblyVoiceMode = defaultAssemblyVoiceMode,
    this.reasoningEffort = defaultReasoningEffort,
    this.wakeWordEnabled = true,
    this.wakeWord = defaultWakeWord,
    this.proceedWord = defaultProceedWord,
    this.wakeThreshold = defaultWakeThreshold,
    this.alwaysAllowTools = false,
    this.museRealtimeEnabled = false,
    this.museRealtimeBrain = defaultMuseRealtimeBrain,
    this.museRealtimeVoiceId = defaultMuseRealtimeVoiceId,
    this.museRealtimeBargeIn = true,
    this.sttProvider = defaultSttProvider,
    this.tinyAsrModelPack = defaultTinyAsrModelPack,
    this.tinyAsrLanguage = defaultTinyAsrLanguage,
    this.tinyAsrModelDir = '',
    this.subagentBaseUrl = '',
    this.subagentApiKey = '',
    this.subagentModel = '',
    this.mainProvider = defaultMainProvider,
    this.openAiApiKey = '',
    this.openAiModel = defaultOpenAiModel,
    this.anthropicApiKey = '',
    this.anthropicModel = defaultAnthropicModel,
    this.anthropicMaxTokens = defaultAnthropicMaxTokens,
    this.customProviderBaseUrl = '',
    this.customProviderApiKey = '',
    this.customProviderModel = '',
  });

  /// Main-agent provider ids. `meta` is the default and stays byte-identical
  /// to the original behaviour; the others are explicit opt-ins.
  static const String mainProviderMeta = 'meta';
  static const String mainProviderOpenAi = 'openai';
  static const String mainProviderAnthropic = 'anthropic';
  static const String mainProviderCustom = 'custom';

  /// Convenience preset over the OpenAI-compatible adapter: Nebius Token
  /// Factory. Same wire format as `custom`, with a preset base URL and model
  /// so the user only has to paste a key. Both fields stay editable.
  static const String mainProviderNebius = 'nebius';
  static const String defaultMainProvider = mainProviderMeta;

  /// Nebius Token Factory public endpoint (OpenAI-compatible Chat Completions).
  static const String nebiusDefaultBaseUrl =
      'https://api.tokenfactory.nebius.com/v1';

  /// Nebius DeepSeek public endpoint id, tool-calling capable.
  static const String nebiusDefaultModel =
      'deepseek-ai/DeepSeek-V4.1-Flash-1214-fast';

  /// Model defaults per provider. Editable because providers add versions.
  static const String defaultMetaModel = 'muse-ember-1.1';
  static const String defaultOpenAiModel = 'gpt-6.2-sol';
  static const String defaultAnthropicModel = 'claude-sonnet-5-6';

  /// Anthropic requires `max_tokens`. 4096 is a safe, always-positive default
  /// for a tool-calling agent turn; the UI can raise or lower it.
  static const int defaultAnthropicMaxTokens = 4096;
  static const int minAnthropicMaxTokens = 256;
  static const int maxAnthropicMaxTokens = 128000;

  /// Extra provider fields default to blank on purpose: blank means "resolve
  /// through `SubAgentProviderConfig.resolve`", i.e. the documented
  /// aimlapi/DeepSeek default endpoint+model and the Meta credential fallback.
  static const String defaultSubagentBaseUrl = '';
  static const String defaultSubagentModel = '';

  static const String defaultAssemblyVoiceId = 'aai-montgomery';
  static const String defaultReasoningEffort = 'minimal';

  /// Auto mode: detect the provider reply's language locally and, for a
  /// supported non-English reply, ask AssemblyAI for that language's default
  /// voice (no `voice_id`). English / uncertain replies keep
  /// [assemblyVoiceId].
  static const String assemblyVoiceAutoLanguage = 'auto_language';

  /// Manual mode: always send [assemblyVoiceId], exactly like before auto
  /// language selection existed.
  static const String assemblyVoiceManual = 'manual';

  static const String defaultAssemblyVoiceMode = assemblyVoiceAutoLanguage;

  /// Spoken wake word handled offline by the keyword spotter. It is a label,
  /// never a secret.
  /// Speech-to-text provider: AssemblyAI cloud (default, unchanged) or local
  /// TinyASR (`tinyasr_local`). Kept as plain strings so the settings file
  /// stays free of voice-client imports.
  static const String defaultSttProvider = 'assemblyai';
  static const String sttProviderAssemblyAi = 'assemblyai';
  static const String sttProviderTinyAsr = 'tinyasr_local';

  /// Bundled local model pack (English/Spanish/Italian/Portuguese).
  static const String defaultTinyAsrModelPack = 'en-es-it-pt';

  /// Local STT recognition language: `auto` (tinylid, English fallback) or a
  /// fixed code from [tinyAsrLanguages].
  static const String defaultTinyAsrLanguage = 'auto';

  /// Language codes the bundled TinyASR pack can recognize.
  static const List<String> tinyAsrLanguages = ['en', 'es', 'it', 'pt'];

  static const String defaultWakeWord = 'gerald';

  /// Spoken word that ends a listening turn and sends the transcript.
  static const String defaultProceedWord = 'proceed';

  /// Default wake-word *sensitivity*, centred at 0.25. This is NOT a raw
  /// Wakekit head score (trained heads are measured around 0.9-0.97): it is
  /// mapped onto each model's manifest threshold by `effectiveWakeThreshold`,
  /// so 0.25 uses the measured threshold as-is, lower is more eager (more
  /// false alarms) and higher is stricter.
  ///
  /// 0.15 (not 0.25) is the shipped default because the heads' measured
  /// thresholds were tuned on synthetic voices: real direct speech scores
  /// 0.94-0.97 on the `gerald` head (manifest 0.971) and media/speaker bleed
  /// picks up as high as 0.70-0.80 on the `hey_gerald` head (manifest 0.955).
  /// 0.15 lands the effective threshold at 0.871 (gerald) / 0.855 (hey_gerald)
  /// — still far above the bleed band, while accepting marginal real speech.
  /// Existing installs keep whatever they persisted (see
  /// [minPersistedWakeThreshold] for the one-time clamp of the old 0.05 floor).
  static const double defaultWakeThreshold = 0.15;

  /// Lowest persisted sensitivity accepted on load.
  ///
  /// The sensitivity field is a slider-like offset around
  /// [wakeSensitivityCenter] where LOWER means MORE eager, so a persisted
  /// 0.05 is almost certainly an inverted-slider accident. It is also actively
  /// harmful: `0.955 + 0.05 - 0.25 = 0.755` puts the `hey_gerald` head inside
  /// the media-bleed band (measured 0.70-0.80 while videos play), which made
  /// the wake word self-activate with nobody speaking. Values below this floor
  /// are clamped up to it on load; at 0.15 the effective threshold is 0.855 —
  /// above the bleed band, below real speech (0.94-0.97).
  static const double minPersistedWakeThreshold = 0.15;

  /// Inclusive bounds enforced for [wakeThreshold]. Values outside them are
  /// either clamped or replaced by [defaultWakeThreshold] by
  /// [parseWakeThreshold].
  static const double minWakeThreshold = 0.05;
  static const double maxWakeThreshold = 0.9;

  final String assemblyAiApiKey;
  final String metaApiKey;
  final String metaModel;
  final String assemblyVoiceId;

  /// AssemblyAI voice selection mode: [assemblyVoiceAutoLanguage] or
  /// [assemblyVoiceManual]. See [normalizeAssemblyVoiceMode].
  final String assemblyVoiceMode;

  final String reasoningEffort;

  /// Whether the always-on keyword listener is allowed to run. Disabling it
  /// leaves Caps Lock as the only trigger.
  final bool wakeWordEnabled;

  /// Configured wake word label, e.g. `gerald`.
  final String wakeWord;

  /// Configured stop/send word detected in the live transcript.
  final String proceedWord;

  /// Wake-word sensitivity, always within
  /// [minWakeThreshold]..[maxWakeThreshold]. An offset around the manifest's
  /// measured model threshold (see `effectiveWakeThreshold`), never a raw
  /// model score.
  final double wakeThreshold;

  /// Explicit user opt-in that high-risk tool calls run without an approval
  /// card. Defaults to `false`: prompting stays the safe default.
  final bool alwaysAllowTools;

  /// Opt-in speech-to-speech mode: Muse Realtime Voice handles STT and TTS
  /// (client-side delegation to the existing agent loop). Defaults to `false`
  /// so the AssemblyAI STT+TTS pipeline stays byte-identical unless the user
  /// explicitly turns this on. Requires the Meta API key.
  final bool museRealtimeEnabled;

  /// True when the realtime mode is switched on AND has the Meta key it needs
  /// to connect. The controller falls back to the AssemblyAI pipeline whenever
  /// this is false.
  bool get usesMuseRealtime => museRealtimeEnabled && hasMetaKey;

  /// Which provider runs DELEGATED work while Muse Realtime Voice is on.
  ///
  /// The realtime voice transport always uses the Meta key (it is a Meta
  /// service); this only picks the brain that executes the agent turn and its
  /// tools. See [normalizeMuseRealtimeBrain].
  final String museRealtimeBrain;

  /// `auto`: follow the configured main provider (Meta fallback), i.e. the
  /// same brain a normal voice turn would use.
  static const String museRealtimeBrainAuto = 'auto';

  /// `meta`: force Meta (Muse Ember 1.1) for delegated work.
  static const String museRealtimeBrainMeta = 'meta';

  /// `custom`: force the configured OpenAI-compatible slot (the Custom
  /// provider settings, which is where the Nebius preset writes its base URL
  /// and model).
  static const String museRealtimeBrainCustom = 'custom';

  static const String defaultMuseRealtimeBrain = museRealtimeBrainAuto;

  /// Realtime voice id (`session.audio.output.voice`). Fixed per session: the
  /// handshake is the only place it can be set, and an unknown id silently
  /// falls back to `jade`, so only ids from the documented voice table are
  /// offered. `anchor` is a deep, resolute masculine English (US) voice.
  final String museRealtimeVoiceId;

  /// Whether talking over Gerald's reply may interrupt it (energy-gated
  /// barge-in). `false` keeps the pure half-duplex behaviour: the microphone
  /// is silenced for the whole reply, so only Caps Lock can interrupt.
  final bool museRealtimeBargeIn;

  static const String defaultMuseRealtimeVoiceId = 'anchor';

  /// Curated voice ids offered in the panel, all present in the documented
  /// Muse Realtime Voice table (`Intermediate/.../muse_realtime_voice_spec.txt`
  /// lines ~1070-1470), with the tone column as the label hint.
  static const List<({String id, String label, String gender})>
  museRealtimeVoiceOptions = [
    (id: 'anchor', label: 'Deep, resolute', gender: 'M'),
    (id: 'banner', label: 'Deep, resolute', gender: 'M'),
    (id: 'basket', label: 'Low, calm', gender: 'M'),
    (id: 'almanac', label: 'Mid-low, wise', gender: 'M'),
    (id: 'autumn', label: 'Mid-range, warm', gender: 'M'),
    (id: 'birch', label: 'Mid-range, earnest', gender: 'M'),
    (id: 'amber', label: 'Nasal, warm', gender: 'M'),
    (id: 'jade', label: 'Rounded, smooth (default)', gender: 'F'),
    (id: 'river', label: 'Low, soothing', gender: 'F'),
    (id: 'ink', label: 'Low, professional', gender: 'F'),
  ];

  /// Normalizes a persisted realtime voice id: lowercased, alphanumerics only.
  /// Empty/garbage values fall back to [defaultMuseRealtimeVoiceId] so an
  /// untouched or hand-edited value can never request an unknown voice.
  static String normalizeMuseRealtimeVoiceId(String? value) {
    final cleaned = (value ?? '').trim().toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9]'),
      '',
    );
    if (cleaned.isEmpty) return defaultMuseRealtimeVoiceId;
    for (final option in museRealtimeVoiceOptions) {
      if (option.id == cleaned) return option.id;
    }
    return defaultMuseRealtimeVoiceId;
  }

  /// Normalizes a persisted [museRealtimeBrain] onto one of `auto`, `meta`,
  /// `custom`. Missing/unknown values keep the `auto` default so an untouched
  /// install follows the main provider exactly as before.
  static String normalizeMuseRealtimeBrain(String? value) {
    final text = value?.trim().toLowerCase() ?? '';
    if (text.isEmpty) return defaultMuseRealtimeBrain;
    const meta = <String>{'meta', 'ember', 'meta_ember', 'default'};
    const custom = <String>{
      'custom',
      'nebius',
      'openai_compatible',
      'openai-compatible',
      'compatible',
    };
    const auto = <String>{'auto', 'main', 'main_provider', 'same'};
    if (meta.contains(text)) return museRealtimeBrainMeta;
    if (custom.contains(text)) return museRealtimeBrainCustom;
    if (auto.contains(text)) return museRealtimeBrainAuto;
    return defaultMuseRealtimeBrain;
  }

  /// Speech-to-text provider id; see [normalizeSttProvider].
  final String sttProvider;

  /// Bundled TinyASR model pack name (default `en-es-it-pt`).
  final String tinyAsrModelPack;

  /// TinyASR recognition language; see [normalizeTinyAsrLanguage].
  final String tinyAsrLanguage;

  /// Optional advanced override for an already-uncompressed TinyASR model
  /// directory. Empty means use the default cache.
  final String tinyAsrModelDir;

  /// Base URL of the OpenAI-compatible endpoint the worker sub-agents run on
  /// ("the same architecture, a different AI provider"). Blank means the
  /// documented aimlapi/DeepSeek default in
  /// `SubAgentProviderConfig.resolve`. Never a secret, but never logged either.
  final String subagentBaseUrl;

  /// API key for the worker provider. A secret: secure storage only, never a
  /// log line, never a progress event, never a spoken or displayed string.
  final String subagentApiKey;

  /// Worker model name. Blank means the documented default worker model.
  final String subagentModel;

  /// Whether a dedicated worker API key is configured. When false the worker
  /// provider falls back to the main Meta credentials (and says so).
  bool get hasSubAgentKey => subagentApiKey.trim().isNotEmpty;

  /// Main-agent provider id; see [normalizeMainProvider]. Defaults to `meta`,
  /// which keeps the original Meta-only behaviour byte-identical.
  final String mainProvider;

  /// OpenAI API key. A secret: secure storage only, never logged.
  final String openAiApiKey;

  /// OpenAI model name (blank falls back to [defaultOpenAiModel]).
  final String openAiModel;

  /// Anthropic API key. A secret: secure storage only, never logged.
  final String anthropicApiKey;

  /// Anthropic model name (blank falls back to [defaultAnthropicModel]).
  final String anthropicModel;

  /// Anthropic `max_tokens`, always within
  /// [minAnthropicMaxTokens]..[maxAnthropicMaxTokens]. The Messages API
  /// requires the field.
  final int anthropicMaxTokens;

  /// Base URL of a custom OpenAI-compatible endpoint (OpenRouter, Groq,
  /// Together, local LM Studio/Ollama, …). Plain configuration, never a secret.
  final String customProviderBaseUrl;

  /// API key for the custom endpoint. A secret: secure storage only.
  final String customProviderApiKey;

  /// Model name for the custom endpoint (blank means "not configured yet").
  final String customProviderModel;

  bool get hasOpenAiKey => openAiApiKey.trim().isNotEmpty;
  bool get hasAnthropicKey => anthropicApiKey.trim().isNotEmpty;
  bool get hasCustomProviderKey => customProviderApiKey.trim().isNotEmpty;

  /// Normalizes a persisted [mainProvider] onto one of `meta`, `openai`,
  /// `anthropic`, `custom`. Missing/unknown values keep the Meta default so an
  /// untouched install never changes provider by accident; a few obvious
  /// aliases are mapped so a hand-edited value still means what it says.
  static String normalizeMainProvider(String? value) {
    final text = value?.trim().toLowerCase() ?? '';
    if (text.isEmpty) return defaultMainProvider;
    const openAi = <String>{'openai', 'open_ai', 'open-ai', 'gpt', 'oai'};
    const anthropic = <String>{
      'anthropic',
      'claude',
      'anthropic_messages',
      'messages',
    };
    const custom = <String>{
      'custom',
      'openai_compatible',
      'openai-compatible',
      'compatible',
      'compatible_custom',
      'other',
    };
    const nebius = <String>{'nebius', 'tokenfactory', 'token_factory'};
    const meta = <String>{'meta', 'meta_ai', 'default', 'llama'};
    if (openAi.contains(text)) return mainProviderOpenAi;
    if (anthropic.contains(text)) return mainProviderAnthropic;
    if (nebius.contains(text)) return mainProviderNebius;
    if (custom.contains(text)) return mainProviderCustom;
    if (meta.contains(text)) return mainProviderMeta;
    return defaultMainProvider;
  }

  /// Parses a persisted Anthropic `max_tokens`: garbage and missing values
  /// fall back to [defaultAnthropicMaxTokens], numbers are clamped to
  /// [minAnthropicMaxTokens]..[maxAnthropicMaxTokens].
  static int parseAnthropicMaxTokens(String? value) {
    final text = value?.trim() ?? '';
    if (text.isEmpty) return defaultAnthropicMaxTokens;
    final parsed = int.tryParse(text) ?? double.tryParse(text)?.round();
    if (parsed == null) return defaultAnthropicMaxTokens;
    return clampAnthropicMaxTokens(parsed);
  }

  /// Clamps [value] into the supported `max_tokens` range.
  static int clampAnthropicMaxTokens(int value) {
    if (value < minAnthropicMaxTokens) return minAnthropicMaxTokens;
    if (value > maxAnthropicMaxTokens) return maxAnthropicMaxTokens;
    return value;
  }

  /// Whether local TinyASR is the selected speech-to-text provider.
  bool get usesTinyAsr => sttProvider == sttProviderTinyAsr;

  bool get hasAssemblyAiKey => assemblyAiApiKey.trim().isNotEmpty;
  bool get hasMetaKey => metaApiKey.trim().isNotEmpty;
  bool get isConfigured => hasAssemblyAiKey && hasMetaKey;

  /// Whether replies should pick the AssemblyAI voice from the reply's
  /// language instead of always sending [assemblyVoiceId].
  bool get isAssemblyVoiceAuto =>
      assemblyVoiceMode == assemblyVoiceAutoLanguage;

  /// Normalizes a persisted [assemblyVoiceMode] onto one of
  /// [assemblyVoiceAutoLanguage] / [assemblyVoiceManual].
  ///
  /// Missing values and unknown strings fall back to
  /// [defaultAssemblyVoiceMode] so an untouched install keeps the documented
  /// default. A few obvious aliases (`auto`, `fixed`, `manual`, …) are mapped
  /// so a hand-edited or legacy value still means what it says.
  static String normalizeAssemblyVoiceMode(String? value) {
    final text = value?.trim().toLowerCase() ?? '';
    if (text.isEmpty) return defaultAssemblyVoiceMode;
    const auto = <String>{
      'auto_language',
      'auto_language_selection',
      'auto-language',
      'auto',
      'language',
      'language_auto',
    };
    const manual = <String>{
      'manual',
      'fixed',
      'fixed_voice',
      'voice_id',
      'voiceid',
      'static',
    };
    if (auto.contains(text)) return assemblyVoiceAutoLanguage;
    if (manual.contains(text)) return assemblyVoiceManual;
    return defaultAssemblyVoiceMode;
  }

  /// Normalizes a persisted [sttProvider] onto [sttProviderAssemblyAi] or
  /// [sttProviderTinyAsr]. Missing/unknown values keep the cloud default so an
  /// untouched install is unchanged; a few aliases are mapped so a hand-edited
  /// value still means what it says.
  static String normalizeSttProvider(String? value) {
    final text = value?.trim().toLowerCase() ?? '';
    if (text.isEmpty) return defaultSttProvider;
    const local = <String>{
      'tinyasr_local',
      'tinyasr',
      'tiny_asr',
      'tiny-asr',
      'local',
      'local_stt',
      'offline',
    };
    const cloud = <String>{
      'assemblyai',
      'assembly_ai',
      'assembly-ai',
      'cloud',
      'cloud_stt',
    };
    if (local.contains(text)) return sttProviderTinyAsr;
    if (cloud.contains(text)) return sttProviderAssemblyAi;
    return defaultSttProvider;
  }

  /// Normalizes a persisted [tinyAsrLanguage]: `auto` or one of the bundled
  /// pack's codes (`en`, `es`, `it`, `pt`). Full English names map to their
  /// code; missing/unknown values fall back to `auto`.
  static String normalizeTinyAsrLanguage(String? value) {
    final text = value?.trim().toLowerCase() ?? '';
    if (text.isEmpty) return defaultTinyAsrLanguage;
    const aliases = <String, String>{
      'english': 'en',
      'spanish': 'es',
      'español': 'es',
      'italian': 'it',
      'italiano': 'it',
      'portuguese': 'pt',
      'português': 'pt',
    };
    final mapped = aliases[text] ?? text;
    if (mapped == 'auto') return defaultTinyAsrLanguage;
    if (tinyAsrLanguages.contains(mapped)) return mapped;
    return defaultTinyAsrLanguage;
  }

  /// Lowercased [proceedWord] used for transcript matching. Falls back to
  /// [defaultProceedWord] when the configured value is blank.
  String get normalizedProceedWord {
    final value = proceedWord.trim().toLowerCase();
    return value.isEmpty ? defaultProceedWord : value;
  }

  /// Parses a persisted [wakeThreshold]. Missing or garbage values fall back to
  /// [defaultWakeThreshold]; numeric values are clamped to
  /// [minWakeThreshold]..[maxWakeThreshold], then raised to
  /// [minPersistedWakeThreshold] so a persisted inverted-slider value (0.05)
  /// can never keep the wake word firing on media bleed. See
  /// [minPersistedWakeThreshold] for the measured score evidence.
  static double parseWakeThreshold(String? value) {
    final text = value?.trim() ?? '';
    if (text.isEmpty) return defaultWakeThreshold;
    final parsed = double.tryParse(text);
    if (parsed == null) return defaultWakeThreshold;
    return clampWakeThreshold(parsed);
  }

  /// Clamps [value] into [minWakeThreshold]..[maxWakeThreshold]. `NaN` falls
  /// back to [defaultWakeThreshold]; infinities clamp to the matching bound.
  static double clampWakeThreshold(double value) {
    if (value.isNaN) return defaultWakeThreshold;
    if (value.isInfinite) {
      return value.isNegative ? minWakeThreshold : maxWakeThreshold;
    }
    return value.clamp(minWakeThreshold, maxWakeThreshold).toDouble();
  }

  /// Clamps a persisted [value] for the load path: the normal
  /// [clampWakeThreshold] bounds plus the [minPersistedWakeThreshold] floor
  /// that retires the old, false-trigger-prone 0.05 sensitivity.
  static double clampPersistedWakeThreshold(double value) {
    final clamped = clampWakeThreshold(value);
    return clamped < minPersistedWakeThreshold
        ? minPersistedWakeThreshold
        : clamped;
  }

  VoiceSettings copyWith({
    String? assemblyAiApiKey,
    String? metaApiKey,
    String? metaModel,
    String? assemblyVoiceId,
    String? assemblyVoiceMode,
    String? reasoningEffort,
    bool? wakeWordEnabled,
    String? wakeWord,
    String? proceedWord,
    double? wakeThreshold,
    bool? alwaysAllowTools,
    bool? museRealtimeEnabled,
    String? museRealtimeBrain,
    String? museRealtimeVoiceId,
    bool? museRealtimeBargeIn,
    String? sttProvider,
    String? tinyAsrModelPack,
    String? tinyAsrLanguage,
    String? tinyAsrModelDir,
    String? subagentBaseUrl,
    String? subagentApiKey,
    String? subagentModel,
    String? mainProvider,
    String? openAiApiKey,
    String? openAiModel,
    String? anthropicApiKey,
    String? anthropicModel,
    int? anthropicMaxTokens,
    String? customProviderBaseUrl,
    String? customProviderApiKey,
    String? customProviderModel,
  }) {
    return VoiceSettings(
      assemblyAiApiKey: assemblyAiApiKey ?? this.assemblyAiApiKey,
      metaApiKey: metaApiKey ?? this.metaApiKey,
      metaModel: metaModel ?? this.metaModel,
      assemblyVoiceId: assemblyVoiceId ?? this.assemblyVoiceId,
      assemblyVoiceMode: assemblyVoiceMode == null
          ? this.assemblyVoiceMode
          : normalizeAssemblyVoiceMode(assemblyVoiceMode),
      reasoningEffort: reasoningEffort ?? this.reasoningEffort,
      wakeWordEnabled: wakeWordEnabled ?? this.wakeWordEnabled,
      wakeWord: wakeWord ?? this.wakeWord,
      proceedWord: proceedWord ?? this.proceedWord,
      wakeThreshold: wakeThreshold ?? this.wakeThreshold,
      alwaysAllowTools: alwaysAllowTools ?? this.alwaysAllowTools,
      museRealtimeEnabled: museRealtimeEnabled ?? this.museRealtimeEnabled,
      museRealtimeBrain: museRealtimeBrain == null
          ? this.museRealtimeBrain
          : normalizeMuseRealtimeBrain(museRealtimeBrain),
      museRealtimeVoiceId: museRealtimeVoiceId == null
          ? this.museRealtimeVoiceId
          : normalizeMuseRealtimeVoiceId(museRealtimeVoiceId),
      museRealtimeBargeIn: museRealtimeBargeIn ?? this.museRealtimeBargeIn,
      sttProvider: sttProvider == null
          ? this.sttProvider
          : normalizeSttProvider(sttProvider),
      tinyAsrModelPack: tinyAsrModelPack ?? this.tinyAsrModelPack,
      tinyAsrLanguage: tinyAsrLanguage == null
          ? this.tinyAsrLanguage
          : normalizeTinyAsrLanguage(tinyAsrLanguage),
      tinyAsrModelDir: tinyAsrModelDir ?? this.tinyAsrModelDir,
      subagentBaseUrl: subagentBaseUrl ?? this.subagentBaseUrl,
      subagentApiKey: subagentApiKey ?? this.subagentApiKey,
      subagentModel: subagentModel ?? this.subagentModel,
      mainProvider: mainProvider == null
          ? this.mainProvider
          : normalizeMainProvider(mainProvider),
      openAiApiKey: openAiApiKey ?? this.openAiApiKey,
      openAiModel: openAiModel ?? this.openAiModel,
      anthropicApiKey: anthropicApiKey ?? this.anthropicApiKey,
      anthropicModel: anthropicModel ?? this.anthropicModel,
      anthropicMaxTokens: anthropicMaxTokens == null
          ? this.anthropicMaxTokens
          : clampAnthropicMaxTokens(anthropicMaxTokens),
      customProviderBaseUrl:
          customProviderBaseUrl ?? this.customProviderBaseUrl,
      customProviderApiKey:
          customProviderApiKey ?? this.customProviderApiKey,
      customProviderModel: customProviderModel ?? this.customProviderModel,
    );
  }
}

abstract class VoiceSettingsStore {
  Future<VoiceSettings> load();
  Future<void> save(VoiceSettings settings);
}

/// Secure-storage-backed settings repository.
///
/// On Windows the plugin stores encrypted data using the platform-specific
/// implementation. Keys are intentionally small strings and no key material is
/// ever exposed through debug output.
class SecureVoiceSettingsStore implements VoiceSettingsStore {
  SecureVoiceSettingsStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const String _assemblyKey = 'gerald.assemblyai.api_key';
  static const String _metaKey = 'gerald.meta.api_key';
  static const String _metaModelKey = 'gerald.meta.model';
  static const String _voiceIdKey = 'gerald.assemblyai.voice_id';
  // Voice-selection mode is a plain preference, never a secret.
  static const String _voiceModeKey = 'gerald.assemblyai.voice_mode';
  static const String _reasoningKey = 'gerald.meta.reasoning_effort';

  // Wake-word settings are plain preferences, never secrets.
  static const String _wakeEnabledKey = 'gerald.wakeword.enabled';
  static const String _wakeWordKey = 'gerald.wakeword.word';
  static const String _proceedWordKey = 'gerald.wakeword.proceed_word';
  static const String _wakeThresholdKey = 'gerald.wakeword.threshold';

  // Tool approval preference. A plain boolean, never a secret.
  static const String _alwaysAllowToolsKey = 'gerald.tools.always_allow';

  // Muse Realtime Voice opt-in. A plain boolean, never a secret.
  static const String _museRealtimeEnabledKey = 'gerald.muse.realtime_enabled';

  // Realtime delegation-brain selector (`auto`/`meta`/`custom`). A plain
  // preference, never a secret.
  static const String _museRealtimeBrainKey = 'gerald.muse.realtime_brain';

  // Realtime voice id and barge-in toggle. Plain preferences, never secrets.
  static const String _museRealtimeVoiceKey = 'gerald.muse.realtime_voice';
  static const String _museRealtimeBargeInKey = 'gerald.muse.realtime_barge_in';

  // Local STT provider preferences. Plain strings, never secrets.
  static const String _sttProviderKey = 'gerald.stt.provider';
  static const String _tinyAsrModelPackKey = 'gerald.tinyasr.model_pack';
  static const String _tinyAsrLanguageKey = 'gerald.tinyasr.language';
  static const String _tinyAsrModelDirKey = 'gerald.tinyasr.model_dir';

  // Worker sub-agent provider preferences. The API key is a secret and lives
  // in the same secure storage as the Meta key; nothing is ever logged.
  static const String _subagentBaseUrlKey = 'gerald.subagent.base_url';
  static const String _subagentApiKeyKey = 'gerald.subagent.api_key';
  static const String _subagentModelKey = 'gerald.subagent.model';

  // Main-agent provider selection. The provider id and model/URL fields are
  // plain preferences; the two provider keys are secrets and live only in
  // secure storage (same store as the Meta key), never logged.
  static const String _mainProviderKey = 'gerald.main.provider';
  static const String _openAiApiKeyKey = 'gerald.openai.api_key';
  static const String _openAiModelKey = 'gerald.openai.model';
  static const String _anthropicApiKeyKey = 'gerald.anthropic.api_key';
  static const String _anthropicModelKey = 'gerald.anthropic.model';
  static const String _anthropicMaxTokensKey = 'gerald.anthropic.max_tokens';
  static const String _customBaseUrlKey = 'gerald.custom.base_url';
  static const String _customApiKeyKey = 'gerald.custom.api_key';
  static const String _customModelKey = 'gerald.custom.model';

  final FlutterSecureStorage _storage;

  @override
  Future<VoiceSettings> load() async {
    final values = await Future.wait([
      _storage.read(key: _assemblyKey),
      _storage.read(key: _metaKey),
      _storage.read(key: _metaModelKey),
      _storage.read(key: _voiceIdKey),
      _storage.read(key: _voiceModeKey),
      _storage.read(key: _reasoningKey),
      _storage.read(key: _wakeEnabledKey),
      _storage.read(key: _wakeWordKey),
      _storage.read(key: _proceedWordKey),
      _storage.read(key: _wakeThresholdKey),
      _storage.read(key: _alwaysAllowToolsKey),
      _storage.read(key: _sttProviderKey),
      _storage.read(key: _tinyAsrModelPackKey),
      _storage.read(key: _tinyAsrLanguageKey),
      _storage.read(key: _tinyAsrModelDirKey),
      _storage.read(key: _subagentBaseUrlKey),
      _storage.read(key: _subagentApiKeyKey),
      _storage.read(key: _subagentModelKey),
      _storage.read(key: _mainProviderKey),
      _storage.read(key: _openAiApiKeyKey),
      _storage.read(key: _openAiModelKey),
      _storage.read(key: _anthropicApiKeyKey),
      _storage.read(key: _anthropicModelKey),
      _storage.read(key: _anthropicMaxTokensKey),
      _storage.read(key: _customBaseUrlKey),
      _storage.read(key: _customApiKeyKey),
      _storage.read(key: _customModelKey),
      // Appended last so the 0..26 indices above/below stay untouched.
      _storage.read(key: _museRealtimeEnabledKey),
      _storage.read(key: _museRealtimeBrainKey),
      _storage.read(key: _museRealtimeVoiceKey),
      _storage.read(key: _museRealtimeBargeInKey),
    ]);
    return VoiceSettings(
      assemblyAiApiKey: values[0] ?? '',
      metaApiKey: values[1] ?? '',
      metaModel: _nonEmptyOr(values[2], VoiceSettings.defaultMetaModel),
      assemblyVoiceId: _nonEmptyOr(values[3], VoiceSettings.defaultAssemblyVoiceId),
      assemblyVoiceMode: VoiceSettings.normalizeAssemblyVoiceMode(values[4]),
      reasoningEffort: _nonEmptyOr(values[5], VoiceSettings.defaultReasoningEffort),
      wakeWordEnabled: _parseBoolOr(values[6], true),
      wakeWord: _nonEmptyOr(values[7], VoiceSettings.defaultWakeWord),
      proceedWord: _nonEmptyOr(values[8], VoiceSettings.defaultProceedWord),
      wakeThreshold: VoiceSettings.clampPersistedWakeThreshold(
        VoiceSettings.parseWakeThreshold(values[9]),
      ),
      alwaysAllowTools: _parseBoolOr(values[10], false),
      sttProvider: VoiceSettings.normalizeSttProvider(values[11]),
      tinyAsrModelPack: _nonEmptyOr(
        values[12],
        VoiceSettings.defaultTinyAsrModelPack,
      ),
      tinyAsrLanguage: VoiceSettings.normalizeTinyAsrLanguage(values[13]),
      tinyAsrModelDir: values[14]?.trim() ?? '',
      // Blank stays blank: `SubAgentProviderConfig.resolve` owns the
      // documented default endpoint/model and the Meta credential fallback.
      subagentBaseUrl: values[15]?.trim() ?? '',
      subagentApiKey: values[16]?.trim() ?? '',
      subagentModel: values[17]?.trim() ?? '',
      mainProvider: VoiceSettings.normalizeMainProvider(values[18]),
      openAiApiKey: values[19]?.trim() ?? '',
      openAiModel: _nonEmptyOr(values[20], VoiceSettings.defaultOpenAiModel),
      anthropicApiKey: values[21]?.trim() ?? '',
      anthropicModel: _nonEmptyOr(
        values[22],
        VoiceSettings.defaultAnthropicModel,
      ),
      anthropicMaxTokens: VoiceSettings.parseAnthropicMaxTokens(values[23]),
      customProviderBaseUrl: values[24]?.trim() ?? '',
      customProviderApiKey: values[25]?.trim() ?? '',
      customProviderModel: values[26]?.trim() ?? '',
      museRealtimeEnabled: _parseBoolOr(values[27], false),
      museRealtimeBrain: VoiceSettings.normalizeMuseRealtimeBrain(values[28]),
      museRealtimeVoiceId: VoiceSettings.normalizeMuseRealtimeVoiceId(
        values[29],
      ),
      museRealtimeBargeIn: _parseBoolOr(values[30], true),
    );
  }

  @override
  Future<void> save(VoiceSettings settings) async {
    await Future.wait([
      _writeOrDelete(_assemblyKey, settings.assemblyAiApiKey),
      _writeOrDelete(_metaKey, settings.metaApiKey),
      _writeOrDelete(_metaModelKey, settings.metaModel),
      _writeOrDelete(_voiceIdKey, settings.assemblyVoiceId),
      _storage.write(
        key: _voiceModeKey,
        value: VoiceSettings.normalizeAssemblyVoiceMode(
          settings.assemblyVoiceMode,
        ),
      ),
      _writeOrDelete(_reasoningKey, settings.reasoningEffort),
      _storage.write(
        key: _wakeEnabledKey,
        value: settings.wakeWordEnabled ? 'true' : 'false',
      ),
      _writeOrDelete(_wakeWordKey, settings.wakeWord),
      _writeOrDelete(_proceedWordKey, settings.proceedWord),
      _storage.write(
        key: _wakeThresholdKey,
        value: VoiceSettings.clampWakeThreshold(
          settings.wakeThreshold,
        ).toStringAsFixed(3),
      ),
      _storage.write(
        key: _alwaysAllowToolsKey,
        value: settings.alwaysAllowTools ? 'true' : 'false',
      ),
      _storage.write(
        key: _sttProviderKey,
        value: VoiceSettings.normalizeSttProvider(settings.sttProvider),
      ),
      _storage.write(
        key: _tinyAsrModelPackKey,
        value: settings.tinyAsrModelPack.trim().isEmpty
            ? VoiceSettings.defaultTinyAsrModelPack
            : settings.tinyAsrModelPack.trim(),
      ),
      _storage.write(
        key: _tinyAsrLanguageKey,
        value: VoiceSettings.normalizeTinyAsrLanguage(settings.tinyAsrLanguage),
      ),
      _writeOrDelete(_tinyAsrModelDirKey, settings.tinyAsrModelDir),
      // Empty deletes the key instead of storing '' (same rule as the Meta
      // key): a blank value can never look like a configured credential.
      _writeOrDelete(_subagentBaseUrlKey, settings.subagentBaseUrl),
      _writeOrDelete(_subagentApiKeyKey, settings.subagentApiKey),
      _writeOrDelete(_subagentModelKey, settings.subagentModel),
      // Main-agent provider: the id, models, URL and token cap are plain
      // preferences; the two provider keys are secrets and use the same
      // delete-when-blank rule as the Meta key.
      _storage.write(
        key: _mainProviderKey,
        value: VoiceSettings.normalizeMainProvider(settings.mainProvider),
      ),
      _writeOrDelete(_openAiApiKeyKey, settings.openAiApiKey),
      _storage.write(
        key: _openAiModelKey,
        value: settings.openAiModel.trim().isEmpty
            ? VoiceSettings.defaultOpenAiModel
            : settings.openAiModel.trim(),
      ),
      _writeOrDelete(_anthropicApiKeyKey, settings.anthropicApiKey),
      _storage.write(
        key: _anthropicModelKey,
        value: settings.anthropicModel.trim().isEmpty
            ? VoiceSettings.defaultAnthropicModel
            : settings.anthropicModel.trim(),
      ),
      _storage.write(
        key: _anthropicMaxTokensKey,
        value: VoiceSettings.clampAnthropicMaxTokens(
          settings.anthropicMaxTokens,
        ).toString(),
      ),
      _writeOrDelete(_customBaseUrlKey, settings.customProviderBaseUrl),
      _writeOrDelete(_customApiKeyKey, settings.customProviderApiKey),
      _writeOrDelete(_customModelKey, settings.customProviderModel),
      _storage.write(
        key: _museRealtimeEnabledKey,
        value: settings.museRealtimeEnabled ? 'true' : 'false',
      ),
      _storage.write(
        key: _museRealtimeBrainKey,
        value: VoiceSettings.normalizeMuseRealtimeBrain(
          settings.museRealtimeBrain,
        ),
      ),
      _storage.write(
        key: _museRealtimeVoiceKey,
        value: VoiceSettings.normalizeMuseRealtimeVoiceId(
          settings.museRealtimeVoiceId,
        ),
      ),
      _storage.write(
        key: _museRealtimeBargeInKey,
        value: settings.museRealtimeBargeIn ? 'true' : 'false',
      ),
    ]);
  }

  /// Missing values keep the default; only an explicit false-y string disables.
  static bool _parseBoolOr(String? value, bool fallback) {
    final normalized = value?.trim().toLowerCase() ?? '';
    if (normalized.isEmpty) return fallback;
    if (normalized == 'false' || normalized == '0' || normalized == 'no') {
      return false;
    }
    if (normalized == 'true' || normalized == '1' || normalized == 'yes') {
      return true;
    }
    return fallback;
  }

  Future<void> _writeOrDelete(String key, String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return _storage.delete(key: key);
    return _storage.write(key: key, value: trimmed);
  }

  static String _nonEmptyOr(String? value, String fallback) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? fallback : trimmed;
  }
}

/// In-memory settings store used by unit tests and UI previews.
class MemoryVoiceSettingsStore implements VoiceSettingsStore {
  MemoryVoiceSettingsStore([VoiceSettings? initial])
    : settings = initial ?? const VoiceSettings();

  VoiceSettings settings;

  @override
  Future<VoiceSettings> load() async => settings;

  @override
  Future<void> save(VoiceSettings value) async {
    settings = value;
  }
}
