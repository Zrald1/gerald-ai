import '../voice/meta_model_client.dart';
import 'llm_provider_adapter.dart';
import 'tool_models.dart';

/// Meta Chat Completions implementation of [LlmProviderAdapter].
///
/// This adapter is intentionally thin: it converts the neutral WS2 tool specs
/// into Chat Completions function tools, delegates the HTTP call to
/// [MetaModelClient.completeDetailed], and returns the parsed tool calls plus
/// the exact assistant message to replay.
class MetaProviderAdapter implements LlmProviderAdapter {
  MetaProviderAdapter({MetaModelClient? client})
    : client = client ?? MetaModelClient();

  final MetaModelClient client;

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    final completion = await client.completeDetailed(
      apiKey: apiKey,
      model: model,
      reasoningEffort: reasoningEffort,
      messages: messages,
      tools: encodeTools(tools),
      toolChoice: 'auto',
    );
    return ProviderTurnResult(
      content: completion.content,
      toolCalls: completion.toolCalls,
      assistantMessage: completion.normalizedAssistantMessage,
    );
  }

  static List<Map<String, Object?>> encodeTools(List<AgentToolSpec> tools) {
    return tools
        .map(
          (tool) => {
            'type': 'function',
            'function': {
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.inputSchema,
            },
          },
        )
        .toList(growable: false);
  }
}
