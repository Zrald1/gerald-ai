import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../voice/meta_model_client.dart';
import 'llm_provider_adapter.dart';
import 'tool_models.dart';

/// Chat Completions implementation of [LlmProviderAdapter] for **any**
/// OpenAI-compatible endpoint.
///
/// OpenAI itself, OpenRouter, Groq, Together, a local LM Studio or Ollama all
/// speak the same wire format and differ only by base URL, key and model name,
/// so one adapter covers them all. Wiring facts it owns:
///
///  * `POST {baseUrl}/chat/completions` with `Authorization: Bearer <key>`;
///  * the system prompt stays a `role:"system"` entry in `messages`;
///  * tools are `{"type":"function","function":{name,description,parameters}}`
///    with the neutral JSON Schema passed through byte-identical;
///  * tool calls arrive as `message.tool_calls[].function.arguments` — a JSON
///    **string** that must be parsed before it can be validated or executed;
///  * tool results replay as `role:"tool"` messages carrying `tool_call_id`.
///
/// `reasoning_effort` is only sent when [sendReasoningEffort] is on: several
/// OpenAI-compatible servers reject unknown parameters with a 400.
class OpenAiCompatibleProviderAdapter implements LlmProviderAdapter {
  OpenAiCompatibleProviderAdapter({
    required String baseUrl,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 90),
    this.sendReasoningEffort = false,
    this.maxCompletionTokens,
  }) : baseUrl = normalizeBaseUrl(baseUrl),
       _httpClient = httpClient;

  /// Endpoint root, without a trailing slash, e.g. `https://api.openai.com/v1`.
  final String baseUrl;

  final Duration timeout;

  /// Whether the request may carry `reasoning_effort`. Off by default for
  /// unknown OpenAI-compatible servers.
  final bool sendReasoningEffort;

  /// Optional output cap, sent as `max_completion_tokens` when non-null.
  final int? maxCompletionTokens;

  final http.Client? _httpClient;

  http.Client get _client => _httpClient ?? http.Client();

  /// Trims whitespace and trailing slashes: a base URL with a trailing `/`
  /// would otherwise produce `//chat/completions`.
  static String normalizeBaseUrl(String value) =>
      value.trim().replaceAll(RegExp(r'/+$'), '');

  /// Endpoint the adapter posts to. Visible for tests and diagnostics.
  Uri get completionsUri => Uri.parse('$baseUrl/chat/completions');

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    final body = buildRequestBody(
      model: model,
      reasoningEffort: reasoningEffort,
      messages: messages,
      tools: tools,
    );
    final http.Response response;
    try {
      response = await _client
          .post(
            completionsUri,
            headers: {
              'Authorization': 'Bearer ${apiKey.trim()}',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw ProviderTurnException(
        'Provider timed out after ${timeout.inSeconds}s.',
        retryable: true,
        timedOut: true,
      );
    } on http.ClientException catch (error) {
      throw ProviderTurnException(
        'Provider connection failed: ${briefBody(error.message)}',
        retryable: true,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ProviderTurnException(
        'Provider failed (${response.statusCode}): '
        '${briefBody(response.body)}',
        retryable: isRetryableStatus(response.statusCode),
        statusCode: response.statusCode,
      );
    }
    return parseResponse(response.body);
  }

  /// Request body for one Chat Completions turn. Visible for tests.
  Map<String, Object?> buildRequestBody({
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
    String? toolChoice,
  }) {
    final effort = reasoningEffort.trim();
    return <String, Object?>{
      'model': model.trim(),
      'messages': messages.map((message) => message.toJson()).toList(),
      if (sendReasoningEffort && effort.isNotEmpty) 'reasoning_effort': effort,
      if (maxCompletionTokens != null)
        'max_completion_tokens': maxCompletionTokens,
      if (tools.isNotEmpty) 'tools': encodeTools(tools),
      if (tools.isNotEmpty) 'tool_choice': toolChoice ?? 'auto',
    };
  }

  /// Neutral tool specs as Chat Completions function tools.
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

  /// Parses one Chat Completions response body into the neutral turn result.
  ///
  /// [MetaToolCall.fromJson] parses the JSON-encoded `arguments` string, so
  /// malformed model output surfaces as a per-call `parseError` instead of an
  /// exception.
  ProviderTurnResult parseResponse(String responseBody) {
    final Object? decoded;
    try {
      decoded = jsonDecode(responseBody);
    } on FormatException {
      throw const ProviderTurnException('Provider returned non-JSON content.');
    }
    if (decoded is! Map) {
      throw const ProviderTurnException(
        'Provider returned a non-object response.',
      );
    }
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const ProviderTurnException('Provider response had no choices.');
    }
    final choice = Map<Object?, Object?>.from(choices.first as Map);
    final rawMessage = choice['message'];
    if (rawMessage is! Map) {
      throw const ProviderTurnException(
        'Provider response had no assistant message.',
      );
    }
    final message = Map<Object?, Object?>.from(rawMessage);
    final refusal = message['refusal'];
    if (refusal is String && refusal.trim().isNotEmpty) {
      throw ProviderTurnException('Provider refused the request: $refusal');
    }
    final toolCalls = <MetaToolCall>[];
    final rawToolCalls = message['tool_calls'];
    if (rawToolCalls is List) {
      for (final entry in rawToolCalls) {
        if (entry is Map) {
          toolCalls.add(MetaToolCall.fromJson(Map<Object?, Object?>.from(entry)));
        }
      }
    }
    final rawContent = message['content'];
    final content = rawContent is String ? rawContent.trim() : '';
    if (content.isEmpty && toolCalls.isEmpty) {
      throw const ProviderTurnException(
        'Provider returned empty assistant content.',
      );
    }
    return ProviderTurnResult(
      content: content,
      toolCalls: toolCalls,
      assistantMessage: VoiceChatMessage(
        role: 'assistant',
        content: content,
        toolCalls: toolCalls,
      ),
    );
  }

  /// Transient HTTP statuses worth one bounded retry: rate limiting and
  /// server-side failures. Client errors (400/401/403/404) are not retryable.
  static bool isRetryableStatus(int statusCode) =>
      statusCode == 429 || (statusCode >= 500 && statusCode <= 599);

  /// Bounded, whitespace-collapsed error body. Never includes a key: the key
  /// only ever travels in a request header, never in a response body.
  static String briefBody(String body) {
    final compact = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return compact.length <= 240 ? compact : '${compact.substring(0, 240)}…';
  }
}
