import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

class VoiceChatMessage {
  const VoiceChatMessage({
    required this.role,
    required this.content,
    this.toolCalls = const [],
    this.toolCallId,
    this.name,
    this.contentParts,
  });

  final String role;

  /// Plain-text content of the message. Every existing caller builds messages
  /// this way; a message that carries [contentParts] keeps this field as the
  /// readable text twin (for logs and transcripts) while the parts list is what
  /// goes over the wire.
  final String content;
  final List<MetaToolCall> toolCalls;
  final String? toolCallId;
  final String? name;

  /// Provider content parts (text and `image_url` entries) used instead of the
  /// plain [content] string when non-null.
  ///
  /// Vision models only accept images on **user** messages, so by convention
  /// only `role: 'user'` messages set this; assistant/tool/system messages stay
  /// string-only. Each part is a JSON-ready map, e.g.
  /// `{'type': 'text', 'text': '…'}` or
  /// `{'type': 'image_url', 'image_url': {'url': 'data:image/png;base64,…'}}`.
  final List<Map<String, Object?>>? contentParts;

  bool get hasToolCalls => toolCalls.isNotEmpty;

  Map<String, Object?> toJson() => {
    'role': role,
    'content': contentParts ?? content,
    if (toolCalls.isNotEmpty)
      'tool_calls': toolCalls.map((call) => call.toRequestJson()).toList(),
    if (toolCallId != null) 'tool_call_id': toolCallId,
    if (name != null) 'name': name,
  };
}

class MetaToolCall {
  const MetaToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
    this.arguments,
    this.parseError,
  });

  final String id;
  final String name;
  final String argumentsJson;
  final Map<String, Object?>? arguments;
  final String? parseError;

  factory MetaToolCall.fromJson(Map<Object?, Object?> json) {
    final function = json['function'];
    final functionMap = function is Map
        ? Map<Object?, Object?>.from(function)
        : const <Object?, Object?>{};
    final rawName = functionMap['name'];
    final name = rawName is String ? rawName.trim() : '';
    final rawId = json['id'];
    final id = rawId is String && rawId.trim().isNotEmpty
        ? rawId.trim()
        : 'call_${name.isEmpty ? 'tool' : name}_${identityHashCode(json)}';
    final rawArguments = functionMap['arguments'];
    final argumentsJson = rawArguments is String
        ? rawArguments
        : rawArguments == null
        ? '{}'
        : jsonEncode(rawArguments);
    return MetaToolCall.fromArguments(
      id: id,
      name: name,
      argumentsJson: argumentsJson,
    );
  }

  factory MetaToolCall.fromArguments({
    required String id,
    required String name,
    required String argumentsJson,
  }) {
    final trimmed = argumentsJson.trim();
    if (trimmed.isEmpty) {
      return MetaToolCall(
        id: id,
        name: name,
        argumentsJson: '{}',
        arguments: const <String, Object?>{},
      );
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        return MetaToolCall(
          id: id,
          name: name,
          argumentsJson: trimmed,
          arguments: decoded.map(
            (key, value) => MapEntry(key.toString(), value),
          ),
        );
      }
      return MetaToolCall(
        id: id,
        name: name,
        argumentsJson: trimmed,
        parseError: 'Tool arguments must decode to a JSON object.',
      );
    } catch (error) {
      return MetaToolCall(
        id: id,
        name: name,
        argumentsJson: trimmed,
        parseError: 'Malformed tool arguments JSON: $error',
      );
    }
  }

  bool get hasValidArguments => arguments != null && parseError == null;

  Map<String, Object?> toRequestJson() => {
    'id': id,
    'type': 'function',
    'function': {'name': name, 'arguments': argumentsJson},
  };
}

class MetaCompletion {
  const MetaCompletion({
    required this.content,
    this.toolCalls = const [],
    this.assistantMessage,
    this.finishReason,
  });

  final String content;
  final List<MetaToolCall> toolCalls;
  final VoiceChatMessage? assistantMessage;
  final String? finishReason;

  bool get hasToolCalls => toolCalls.isNotEmpty;

  VoiceChatMessage get normalizedAssistantMessage =>
      assistantMessage ??
      VoiceChatMessage(
        role: 'assistant',
        content: content,
        toolCalls: toolCalls,
      );
}

/// OpenAI-compatible client for Meta's official Model API.
class MetaModelClient {
  MetaModelClient({
    http.Client? httpClient,
    this.baseUrl = 'https://api.meta.ai/v1',
    this.timeout = const Duration(seconds: 90),
  }) : _httpClient = httpClient ?? http.Client();

  final String baseUrl;
  final Duration timeout;
  final http.Client _httpClient;

  Future<String> complete({
    required String apiKey,
    required String model,
    required List<VoiceChatMessage> messages,
    String reasoningEffort = 'minimal',
  }) async {
    final completion = await completeDetailed(
      apiKey: apiKey,
      model: model,
      messages: messages,
      reasoningEffort: reasoningEffort,
    );
    if (completion.toolCalls.isNotEmpty) {
      throw const MetaModelException(
        'Meta Model API returned tool calls without a tool-capable caller.',
      );
    }
    if (completion.content.trim().isEmpty) {
      throw const MetaModelException(
        'Meta Model API returned empty assistant content.',
      );
    }
    return completion.content.trim();
  }

  Future<MetaCompletion> completeDetailed({
    required String apiKey,
    required String model,
    required List<VoiceChatMessage> messages,
    String reasoningEffort = 'minimal',
    List<Map<String, Object?>>? tools,
    String? toolChoice,
  }) async {
    final body = <String, Object?>{
      'model': model,
      'messages': messages.map((message) => message.toJson()).toList(),
      if (reasoningEffort.trim().isNotEmpty)
        'reasoning_effort': reasoningEffort.trim(),
      if (tools != null && tools.isNotEmpty) 'tools': tools,
      if (tools != null && tools.isNotEmpty)
        'tool_choice': toolChoice ?? 'auto',
    };
    final http.Response response;
    try {
      response = await _httpClient
          .post(
            Uri.parse('$baseUrl/chat/completions'),
            headers: {
              'Authorization': 'Bearer ${apiKey.trim()}',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(timeout);
    } on TimeoutException {
      // The provider turn timed out. Retryable by the agent loop, which must
      // never re-run tools on this path: tool results already appended to the
      // transcript are the checkpoint.
      throw MetaModelException(
        'Meta Model API timed out after ${timeout.inSeconds}s.',
        retryable: true,
        timedOut: true,
      );
    } on http.ClientException catch (error) {
      throw MetaModelException(
        'Meta Model API connection failed: ${_briefBody(error.message)}',
        retryable: true,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw MetaModelException(
        'Meta Model API failed (${response.statusCode}): ${_briefBody(response.body)}',
        retryable: isRetryableStatus(response.statusCode),
        statusCode: response.statusCode,
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const MetaModelException(
        'Meta Model API returned non-JSON content.',
      );
    }
    if (decoded is! Map) {
      throw const MetaModelException(
        'Meta Model API returned a non-object response.',
      );
    }
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const MetaModelException('Meta Model API response had no choices.');
    }
    final choice = Map<Object?, Object?>.from(choices.first as Map);
    final rawMessage = choice['message'];
    if (rawMessage is! Map) {
      throw const MetaModelException(
        'Meta Model API response had no assistant message.',
      );
    }
    final message = Map<Object?, Object?>.from(rawMessage);
    final refusal = message['refusal'];
    if (refusal is String && refusal.trim().isNotEmpty) {
      throw MetaModelException('Meta refused the request: $refusal');
    }
    final rawToolCalls = message['tool_calls'];
    final toolCalls = <MetaToolCall>[];
    if (rawToolCalls is List) {
      for (final entry in rawToolCalls) {
        if (entry is Map) {
          toolCalls.add(
            MetaToolCall.fromJson(Map<Object?, Object?>.from(entry)),
          );
        }
      }
    }
    final rawContent = message['content'];
    final content = rawContent is String ? rawContent.trim() : '';
    if (content.isEmpty && toolCalls.isEmpty) {
      throw const MetaModelException(
        'Meta Model API returned empty assistant content.',
      );
    }
    final assistantMessage = VoiceChatMessage(
      role: 'assistant',
      content: content,
      toolCalls: toolCalls,
    );
    return MetaCompletion(
      content: content,
      toolCalls: toolCalls,
      assistantMessage: assistantMessage,
      finishReason: choice['finish_reason'] is String
          ? choice['finish_reason'] as String
          : null,
    );
  }

  static String _briefBody(String body) {
    final compact = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return compact.length <= 240 ? compact : '${compact.substring(0, 240)}…';
  }

  /// Transient HTTP statuses worth one bounded retry: rate limiting and
  /// server-side failures. Client errors (400/401/403/404) are not retryable.
  static bool isRetryableStatus(int statusCode) =>
      statusCode == 429 || (statusCode >= 500 && statusCode <= 599);
}

class MetaModelException implements Exception {
  const MetaModelException(
    this.message, {
    this.retryable = false,
    this.timedOut = false,
    this.statusCode,
  });

  final String message;

  /// Whether repeating the identical provider request may succeed: HTTP 429,
  /// 5xx and transport/timeout failures. Deterministic refusals and client
  /// errors stay `false`.
  final bool retryable;

  /// True when the failure was a request timeout.
  final bool timedOut;

  /// HTTP status for a failed response, when there was one.
  final int? statusCode;

  @override
  String toString() => message;
}
