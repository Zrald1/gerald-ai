import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../voice/meta_model_client.dart';
import '../voice/voice_settings.dart';
import 'anthropic_provider_adapter.dart';
import 'llm_provider_adapter.dart';
import 'meta_provider_adapter.dart';
import 'openai_compatible_provider_adapter.dart';
import 'tool_models.dart';

/// Which wire format the main agent's provider speaks.
enum MainProviderKind { meta, openAi, anthropic, custom }

/// Resolved main-agent provider: the adapter to use plus the credentials and
/// model to call it with.
///
/// [apiKey] is a secret and is never rendered by [toString]. [fallbackReason]
/// is non-null when the user's selection could not be used and Meta was
/// chosen instead, so the caller can log why.
class ResolvedMainProvider {
  const ResolvedMainProvider({
    required this.kind,
    required this.adapter,
    required this.apiKey,
    required this.model,
    this.fallbackReason,
  });

  final MainProviderKind kind;
  final LlmProviderAdapter adapter;
  final String apiKey;
  final String model;

  /// Non-null when this resolution fell back to Meta.
  final String? fallbackReason;

  bool get isFallback => fallbackReason != null;

  @override
  String toString() =>
      'ResolvedMainProvider(${kind.name}, model: $model'
      '${isFallback ? ', meta fallback: $fallbackReason' : ''})';
}

/// Builds the adapter for one provider kind. Injectable so tests can hand in
/// fake HTTP clients without touching the network.
typedef MainProviderAdapterFactory =
    LlmProviderAdapter Function(
      MainProviderKind kind, {
      required String baseUrl,
      required int anthropicMaxTokens,
    });

LlmProviderAdapter _defaultAdapterFactory(
  MainProviderKind kind, {
  required String baseUrl,
  required int anthropicMaxTokens,
}) {
  switch (kind) {
    case MainProviderKind.meta:
      return MetaProviderAdapter(client: MetaModelClient(baseUrl: baseUrl));
    case MainProviderKind.openAi:
      return OpenAiCompatibleProviderAdapter(
        baseUrl: baseUrl,
        sendReasoningEffort: true,
      );
    case MainProviderKind.anthropic:
      return AnthropicProviderAdapter(
        baseUrl: baseUrl,
        maxTokens: anthropicMaxTokens,
      );
    case MainProviderKind.custom:
      return OpenAiCompatibleProviderAdapter(baseUrl: baseUrl);
  }
}

/// Resolves the main-agent provider from settings.
///
/// Blank or unusable selections fall back to Meta with a reason, matching the
/// existing worker-provider convention: an untouched install keeps behaving
/// exactly as before. Never logs or returns a key in [ResolvedMainProvider.toString].
ResolvedMainProvider resolveMainAgentProvider(
  VoiceSettings settings, {
  MainProviderAdapterFactory adapterFactory = _defaultAdapterFactory,
}) {
  final id = VoiceSettings.normalizeMainProvider(settings.mainProvider);

  ResolvedMainProvider meta(String? reason) {
    final model = settings.metaModel.trim().isEmpty
        ? VoiceSettings.defaultMetaModel
        : settings.metaModel.trim();
    return ResolvedMainProvider(
      kind: MainProviderKind.meta,
      adapter: adapterFactory(
        MainProviderKind.meta,
        baseUrl: metaBaseUrl,
        anthropicMaxTokens: settings.anthropicMaxTokens,
      ),
      apiKey: settings.metaApiKey.trim(),
      model: model,
      fallbackReason: reason,
    );
  }

  if (id == VoiceSettings.mainProviderOpenAi) {
    final key = settings.openAiApiKey.trim();
    if (key.isEmpty) return meta('OpenAI selected but no OpenAI API key set');
    final model = settings.openAiModel.trim().isEmpty
        ? VoiceSettings.defaultOpenAiModel
        : settings.openAiModel.trim();
    return ResolvedMainProvider(
      kind: MainProviderKind.openAi,
      adapter: adapterFactory(
        MainProviderKind.openAi,
        baseUrl: openAiBaseUrl,
        anthropicMaxTokens: settings.anthropicMaxTokens,
      ),
      apiKey: key,
      model: model,
    );
  }

  if (id == VoiceSettings.mainProviderAnthropic) {
    final key = settings.anthropicApiKey.trim();
    if (key.isEmpty) {
      return meta('Anthropic selected but no Anthropic API key set');
    }
    final model = settings.anthropicModel.trim().isEmpty
        ? VoiceSettings.defaultAnthropicModel
        : settings.anthropicModel.trim();
    return ResolvedMainProvider(
      kind: MainProviderKind.anthropic,
      adapter: adapterFactory(
        MainProviderKind.anthropic,
        baseUrl: anthropicBaseUrl,
        anthropicMaxTokens: settings.anthropicMaxTokens,
      ),
      apiKey: key,
      model: model,
    );
  }

  if (id == VoiceSettings.mainProviderNebius) {
    // Nebius Token Factory is OpenAI-compatible Chat Completions: reuse the
    // exactly same adapter, with the preset base URL and model defaults so the
    // user only pastes a key. Both stay editable through the custom slot's
    // fields only when the user picks Custom; for Nebius the presets are the
    // documented endpoint and model.
    final key = settings.customProviderApiKey.trim();
    final baseUrl = settings.customProviderBaseUrl.trim().isEmpty
        ? VoiceSettings.nebiusDefaultBaseUrl
        : settings.customProviderBaseUrl.trim();
    final model = settings.customProviderModel.trim().isEmpty
        ? VoiceSettings.nebiusDefaultModel
        : settings.customProviderModel.trim();
    if (key.isEmpty) {
      return meta('Nebius selected but no Nebius API key set');
    }
    return ResolvedMainProvider(
      kind: MainProviderKind.custom,
      adapter: adapterFactory(
        MainProviderKind.custom,
        baseUrl: baseUrl,
        anthropicMaxTokens: settings.anthropicMaxTokens,
      ),
      apiKey: key,
      model: model,
    );
  }

  if (id == VoiceSettings.mainProviderCustom) {
    final baseUrl = settings.customProviderBaseUrl.trim();
    final model = settings.customProviderModel.trim();
    if (baseUrl.isEmpty) {
      return meta('Custom provider selected but no base URL set');
    }
    if (model.isEmpty) {
      return meta('Custom provider selected but no model name set');
    }
    return ResolvedMainProvider(
      kind: MainProviderKind.custom,
      adapter: adapterFactory(
        MainProviderKind.custom,
        baseUrl: baseUrl,
        anthropicMaxTokens: settings.anthropicMaxTokens,
      ),
      // A local LM Studio/Ollama endpoint often needs no key at all; the
      // request still sends an empty Bearer token, which those servers ignore.
      apiKey: settings.customProviderApiKey.trim(),
      model: model,
    );
  }

  return meta(null);
}

/// Resolves the DELEGATION brain for Muse Realtime Voice mode.
///
/// The realtime voice transport always speaks to Meta (it is a Meta service);
/// this only decides which provider runs the delegated agent turn and its
/// tools. `'auto'` follows the configured main provider exactly as
/// [resolveMainAgentProvider] does; `'meta'` forces Meta; `'custom'` forces the
/// configured OpenAI-compatible slot (the Custom provider settings, which is
/// where the Nebius preset writes its base URL/model/key).
ResolvedMainProvider resolveMuseRealtimeBrainProvider(
  VoiceSettings settings, {
  MainProviderAdapterFactory adapterFactory = _defaultAdapterFactory,
}) {
  final brain = VoiceSettings.normalizeMuseRealtimeBrain(
    settings.museRealtimeBrain,
  );
  if (brain == VoiceSettings.museRealtimeBrainMeta) {
    final model = settings.metaModel.trim().isEmpty
        ? VoiceSettings.defaultMetaModel
        : settings.metaModel.trim();
    return ResolvedMainProvider(
      kind: MainProviderKind.meta,
      adapter: adapterFactory(
        MainProviderKind.meta,
        baseUrl: metaBaseUrl,
        anthropicMaxTokens: settings.anthropicMaxTokens,
      ),
      apiKey: settings.metaApiKey.trim(),
      model: model,
    );
  }
  if (brain == VoiceSettings.museRealtimeBrainCustom) {
    final baseUrl = settings.customProviderBaseUrl.trim();
    final model = settings.customProviderModel.trim();
    // An unfilled OpenAI-compatible slot falls back to following the main
    // provider rather than sending a request to nowhere.
    if (baseUrl.isEmpty || model.isEmpty) {
      return resolveMainAgentProvider(
        settings,
        adapterFactory: adapterFactory,
      );
    }
    return ResolvedMainProvider(
      kind: MainProviderKind.custom,
      adapter: adapterFactory(
        MainProviderKind.custom,
        baseUrl: baseUrl,
        anthropicMaxTokens: settings.anthropicMaxTokens,
      ),
      apiKey: settings.customProviderApiKey.trim(),
      model: model,
    );
  }
  return resolveMainAgentProvider(settings, adapterFactory: adapterFactory);
}

/// Humanized display name for a provider model id, for status surfaces.
///
/// Only the LAST path segment is shown (never the org prefix, so
/// `deepseek-ai/DeepSeek-V4.1-Flash-1214-fast` never renders as
/// `deepseek-ai/…`), `-`/`_` turn into spaces, a trailing `-fast` noise suffix
/// is dropped, and a LONE trailing digit segment after a word
/// (`…-Flash-1214`) is treated as an id/date suffix and dropped.
///
/// Version digits are meaningful and stay: a trailing run of digit segments
/// (`claude-sonnet-5-6` → `claude sonnet 5 6`) and dotted versions
/// (`muse-ember-1.1`, `gpt-6.2-sol`) are preserved verbatim, because
/// "Sonnet 5.6" and "Sonnet 4.5" are different models to a technical user.
/// Deliberately minimal: it is a label, not an id parser.
String modelDisplayName(String model) {
  var text = model.trim();
  if (text.isEmpty) return '';
  final slash = text.lastIndexOf('/');
  if (slash >= 0 && slash + 1 < text.length) {
    text = text.substring(slash + 1);
  }
  final parts = text.split('-').where((part) => part.isNotEmpty).toList();
  // Drop trailing "-fast" noise suffixes ("…-Flash-1214-fast").
  while (parts.length > 1 && parts.last.toLowerCase() == 'fast') {
    parts.removeLast();
  }
  // A trailing RUN of digit-only segments is a version ("5-6" = 5.6): keep it.
  // A LONE trailing digit segment after a word ("Flash-1214") is a build/date
  // suffix: drop it.
  if (parts.length > 1) {
    var runStart = parts.length;
    while (runStart > 0 &&
        RegExp(r'^[0-9]+$').hasMatch(parts[runStart - 1])) {
      runStart--;
    }
    final runLength = parts.length - runStart;
    if (runLength == 1 && runStart > 0) {
      parts.removeLast();
    }
  }
  return parts.join(' ').replaceAll('_', ' ').trim();
}

/// Persistent "thinking" label for [settings], resolved through the SAME path
/// execution uses (so the label can never drift from the real provider).
///
/// In realtime mode it reports the resolved BRAIN
/// ([resolveMuseRealtimeBrainProvider]) rather than the main provider: the
/// voice transport is always Meta, but the brain doing the work may be Nebius.
/// A provider that falls back to Meta (missing key) says Ember, because that
/// IS what is thinking.
String thinkingProviderLabel(
  VoiceSettings settings, {
  MainProviderAdapterFactory adapterFactory = _defaultAdapterFactory,
}) {
  final resolved = settings.usesMuseRealtime
      ? resolveMuseRealtimeBrainProvider(
          settings,
          adapterFactory: adapterFactory,
        )
      : resolveMainAgentProvider(settings, adapterFactory: adapterFactory);
  final name = modelDisplayName(resolved.model);
  return name.isEmpty ? '' : 'Thinking with $name…';
}

/// Canonical provider base URLs. Meta's is the same one
/// `SubAgentProviderConfig.metaBaseUrl` pins.
const String metaBaseUrl = 'https://api.meta.ai/v1';
const String openAiBaseUrl = 'https://api.openai.com/v1';
const String anthropicBaseUrl = 'https://api.anthropic.com';

/// [LlmProviderAdapter] that resolves the provider at **turn start**, so a
/// settings change (provider, key, model, base URL) takes effect on the next
/// turn without rebuilding the agent stack.
///
/// Drop-in replacement for the current `MetaProviderAdapter` injection point.
/// Falls back to Meta with a single log line when the selection is unusable.
class MainAgentProviderRouter implements LlmProviderAdapter {
  MainAgentProviderRouter({
    required VoiceSettings Function() settings,
    MainProviderAdapterFactory? adapterFactory,
    void Function(String message)? log,
    VoiceSettings Function()? realtimeBrainSettings,
  }) : _settings = settings,
       _adapterFactory = adapterFactory ?? _defaultAdapterFactory,
       _log = log ?? debugPrint,
       realtimeBrainSettings = realtimeBrainSettings {
    // Field initialized through the initializer list above.
  }

  final VoiceSettings Function() _settings;
  final MainProviderAdapterFactory _adapterFactory;
  final void Function(String message) _log;

  /// One adapter per (kind, baseUrl, maxTokens). Settings edits between turns
  /// reuse the same instance; nothing here holds credentials.
  final Map<String, LlmProviderAdapter> _adapters = {};

  final List<String> _loggedFallbacks = [];

  /// Fallback reasons already logged, so a repeated turn does not spam logs.
  List<String> get loggedFallbacks => List.unmodifiable(_loggedFallbacks);

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) {
    final settings = _settings();
    final resolved = _resolve(settings);
    final reason = resolved.fallbackReason;
    if (reason != null && !_loggedFallbacks.contains(reason)) {
      _loggedFallbacks.add(reason);
      _log('Main agent provider fallback to Meta: $reason.');
    }
    // The resolved key/model win over the caller-supplied ones (the controller
    // still passes the Meta pair it always passed).
    return resolved.adapter.completeTurn(
      apiKey: resolved.apiKey.isEmpty && apiKey.trim().isNotEmpty
          ? apiKey
          : resolved.apiKey,
      model: resolved.model,
      reasoningEffort: reasoningEffort,
      messages: messages,
      tools: tools,
    );
  }

  /// Muse Realtime Voice delegation-brain override.
  ///
  /// `null` means "no override" (the normal main-provider resolution). When
  /// set, [VoiceSettings.museRealtimeBrain] decides the brain for delegated
  /// work: `auto` follows the main provider, `meta` forces Meta, `custom`
  /// forces the configured OpenAI-compatible slot.
  final VoiceSettings Function()? realtimeBrainSettings;

  /// Resolved provider for [settings].
  ResolvedMainProvider _resolve(VoiceSettings settings) {
    final brainSettings = realtimeBrainSettings;
    if (brainSettings != null) {
      final brain = VoiceSettings.normalizeMuseRealtimeBrain(
        brainSettings().museRealtimeBrain,
      );
      if (brain == VoiceSettings.museRealtimeBrainMeta ||
          brain == VoiceSettings.museRealtimeBrainCustom) {
        return resolveMuseRealtimeBrainProvider(
          settings,
          adapterFactory: _cachedFactory,
        );
      }
    }
    return resolveMainAgentProvider(settings, adapterFactory: _cachedFactory);
  }

  /// Memoized adapter construction keyed by the factory inputs themselves, so
  /// a per-turn resolution never builds (and leaks) a fresh HTTP client. A
  /// fallback resolves to the Meta kind + Meta base URL, exactly like an
  /// explicit Meta selection, so both legitimately share one adapter.
  LlmProviderAdapter _cachedFactory(
    MainProviderKind kind, {
    required String baseUrl,
    required int anthropicMaxTokens,
  }) {
    final key = '${kind.name}|$baseUrl|$anthropicMaxTokens';
    return _adapters.putIfAbsent(
      key,
      () => _adapterFactory(
        kind,
        baseUrl: baseUrl,
        anthropicMaxTokens: anthropicMaxTokens,
      ),
    );
  }
}

/// Test helper: an [OpenAiCompatibleProviderAdapter] backed by a fake client.
OpenAiCompatibleProviderAdapter fakeOpenAiAdapter({
  required String baseUrl,
  required http.Client client,
  bool sendReasoningEffort = false,
  int? maxCompletionTokens,
}) {
  return OpenAiCompatibleProviderAdapter(
    baseUrl: baseUrl,
    httpClient: client,
    sendReasoningEffort: sendReasoningEffort,
    maxCompletionTokens: maxCompletionTokens,
  );
}

/// Test helper: an [AnthropicProviderAdapter] backed by a fake client.
AnthropicProviderAdapter fakeAnthropicAdapter({
  required String baseUrl,
  required http.Client client,
  int maxTokens = AnthropicProviderAdapter.defaultMaxTokens,
}) {
  return AnthropicProviderAdapter(
    baseUrl: baseUrl,
    httpClient: client,
    maxTokens: maxTokens,
  );
}
