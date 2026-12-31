import '../voice/meta_model_client.dart';
import 'tool_models.dart';

export 'tool_models.dart';
export 'tool_runtime.dart';

/// Provider-neutral interface for one LLM turn with the canonical local tools.
///
/// Provider-specific wire formats (Chat Completions, Anthropic Messages,
/// Gemini, etc.) stay behind implementations of this interface. The agent loop
/// only sees [VoiceChatMessage] history, neutral tool specs, and parsed calls.
abstract class LlmProviderAdapter {
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  });
}

class ProviderTurnResult {
  const ProviderTurnResult({
    required this.content,
    required this.toolCalls,
    required this.assistantMessage,
  });

  final String content;
  final List<MetaToolCall> toolCalls;

  /// The exact assistant message that must be replayed before tool results.
  final VoiceChatMessage assistantMessage;

  bool get hasToolCalls => toolCalls.isNotEmpty;
}

/// Failure raised by a provider adapter.
///
/// Carries exactly what the agent loop needs to decide whether repeating the
/// identical request can succeed: [retryable] (rate limit, 5xx, transport),
/// [timedOut] and the HTTP [statusCode] when there was one. The message is
/// safe to log and to show the user: adapters never put credentials into it.
class ProviderTurnException implements Exception {
  const ProviderTurnException(
    this.message, {
    this.retryable = false,
    this.timedOut = false,
    this.statusCode,
  });

  final String message;
  final bool retryable;
  final bool timedOut;
  final int? statusCode;

  @override
  String toString() => message;
}
