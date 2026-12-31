import 'subagent_models.dart';

/// Resolved provider credentials + limits for worker sub-agents.
///
/// "Same architecture, a different AI provider" is configuration only: the
/// worker provider is the same Chat-Completions adapter pointed at a second
/// base URL with its own key and model. This class holds that resolution and
/// nothing else — no HTTP, no logging, and it never renders [apiKey].
class SubAgentProviderConfig {
  const SubAgentProviderConfig({
    required this.baseUrl,
    required this.apiKey,
    required this.model,
    this.reasoningEffort = '',
    this.maxSteps = SubAgentConfig.defaultMaxSteps,
    this.timeout = SubAgentConfig.defaultTimeout,
    this.usingFallbackCredentials = false,
  });

  /// Base URL of the OpenAI-compatible endpoint the workers run on.
  final String baseUrl;

  /// API key for that endpoint. Never logged, never echoed into a result.
  final String apiKey;

  final String model;

  /// Reasoning-effort hint. Only ever non-blank when the resolved [baseUrl] is
  /// the Meta endpoint: unknown parameters can make other OpenAI-compatible
  /// endpoints reject the request with a 400.
  final String reasoningEffort;

  final int maxSteps;
  final Duration timeout;

  /// True when no dedicated sub-agent credentials were configured and the
  /// main Meta credentials are being reused. `delegate_start` says so in its
  /// result so Gerald can tell the user which provider is really running.
  final bool usingFallbackCredentials;

  /// Whether a worker can actually be started with this configuration.
  bool get isUsable =>
      apiKey.trim().isNotEmpty &&
      baseUrl.trim().isNotEmpty &&
      model.trim().isNotEmpty;

  /// The canonical Meta endpoint, which accepts `reasoning_effort`.
  static const String metaBaseUrl = 'https://api.meta.ai/v1';

  /// Default cheap-but-capable worker endpoint/model (the same provider family
  /// the Python `subagent.py` reference uses).
  static const String defaultBaseUrl = SubAgentConfig.defaultBaseUrl;
  static const String defaultModel = SubAgentConfig.defaultModel;

  /// Resolves worker provider configuration from raw settings values.
  ///
  /// Order:
  /// 1. the dedicated sub-agent credentials (`subagentBaseUrl`,
  ///    `subagentApiKey`, `subagentModel`);
  /// 2. fallback: the main Meta credentials (`metaApiKey`, [metaBaseUrl],
  ///    `metaModel`), so an untouched install still delegates — on the same
  ///    provider — and [usingFallbackCredentials] reports that honestly.
  ///
  /// [reasoningEffort] is forwarded **only** when the resolved base URL is the
  /// Meta endpoint (merged-plan fork 4).
  factory SubAgentProviderConfig.resolve({
    String subagentBaseUrl = '',
    String subagentApiKey = '',
    String subagentModel = '',
    String metaApiKey = '',
    String metaModel = SubAgentConfig.defaultModel,
    String reasoningEffort = '',
    int maxSteps = SubAgentConfig.defaultMaxSteps,
    Duration timeout = SubAgentConfig.defaultTimeout,
  }) {
    final dedicatedKey = subagentApiKey.trim();
    final dedicatedBase = subagentBaseUrl.trim();
    final dedicatedModel = subagentModel.trim();
    final hasDedicated = dedicatedKey.isNotEmpty;
    final resolvedBase = hasDedicated
        ? (dedicatedBase.isEmpty ? defaultBaseUrl : dedicatedBase)
        : metaBaseUrl;
    final resolvedKey = hasDedicated ? dedicatedKey : metaApiKey.trim();
    final resolvedModel = hasDedicated
        ? (dedicatedModel.isEmpty ? defaultModel : dedicatedModel)
        : metaModel.trim();
    return SubAgentProviderConfig(
      baseUrl: resolvedBase,
      apiKey: resolvedKey,
      model: resolvedModel,
      reasoningEffort: reasoningEffortFor(
        baseUrl: resolvedBase,
        reasoningEffort: reasoningEffort,
      ),
      maxSteps: maxSteps,
      timeout: timeout,
      usingFallbackCredentials: !hasDedicated,
    );
  }

  /// Reasoning effort to send for [baseUrl]: the value only for the Meta
  /// endpoint, an empty string (omit the parameter) for every other provider.
  static String reasoningEffortFor({
    required String baseUrl,
    required String reasoningEffort,
  }) {
    final effort = reasoningEffort.trim();
    if (effort.isEmpty) return '';
    if (!isMetaBaseUrl(baseUrl)) return '';
    return effort;
  }

  /// Whether [baseUrl] points at the Meta endpoint that accepts
  /// `reasoning_effort`.
  static bool isMetaBaseUrl(String baseUrl) {
    final normalized = baseUrl.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
    return normalized == metaBaseUrl;
  }

  /// Builds the per-worker [SubAgentConfig] from this provider config.
  SubAgentConfig toSubAgentConfig() => SubAgentConfig(
    baseUrl: baseUrl,
    apiKey: apiKey,
    model: model,
    reasoningEffort: reasoningEffort,
    maxSteps: maxSteps,
    timeout: timeout,
  );

  @override
  String toString() =>
      'SubAgentProviderConfig($model @ $baseUrl'
      '${usingFallbackCredentials ? ', meta fallback' : ''})';
}
