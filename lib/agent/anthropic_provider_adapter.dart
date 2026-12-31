import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../voice/meta_model_client.dart';
import 'llm_provider_adapter.dart';
import 'openai_compatible_provider_adapter.dart';
import 'tool_models.dart';

/// Anthropic Messages implementation of [LlmProviderAdapter].
///
/// The Messages API is not Chat Completions with a different URL. Three wire
/// differences are handled here, and they are the ones that break naive
/// adapters:
///
///  1. **The system prompt is a top-level `system` parameter**, not a
///     `role:"system"` message. Every system message in the neutral history is
///     hoisted into it; none of them stays in `messages`.
///  2. **Tool results are `tool_result` content blocks in a `user` message**,
///     not a `role:"tool"` message. Anthropic also insists on strict
///     user/assistant alternation, so consecutive same-role turns are merged
///     and `tool_result` blocks are placed first inside their message.
///  3. **`tool_use.input` is already a decoded object** (OpenAI sends a JSON
///     string). It is re-encoded only so the neutral [MetaToolCall] keeps one
///     representation on both providers, and it is never double-parsed.
///
/// `max_tokens` is required by the API and defaults to [defaultMaxTokens].
class AnthropicProviderAdapter implements LlmProviderAdapter {
  AnthropicProviderAdapter({
    required String baseUrl,
    http.Client? httpClient,
    this.maxTokens = defaultMaxTokens,
    this.timeout = const Duration(seconds: 90),
  }) : baseUrl = normalizeBaseUrl(baseUrl),
       _httpClient = httpClient;

  /// Endpoint root without a trailing slash, e.g. `https://api.anthropic.com`.
  final String baseUrl;

  /// Required `max_tokens` value. Never sent as null/0.
  final int maxTokens;

  final Duration timeout;
  final http.Client? _httpClient;

  http.Client get _client => _httpClient ?? http.Client();

  /// Pinned API version header value.
  static const String apiVersion = '2023-06-01';

  /// Sane default output cap: always positive, so the required `max_tokens`
  /// field can never be omitted by accident.
  static const int defaultMaxTokens = 4096;

  /// Safe upper bound for a user-provided output cap.
  static const int maxAllowedTokens = 128000;

  static String normalizeBaseUrl(String value) =>
      value.trim().replaceAll(RegExp(r'/+$'), '');

  /// Messages endpoint. A stored base URL that already ends in `/v1` is
  /// accepted too, so `https://api.anthropic.com` and
  /// `https://api.anthropic.com/v1` both hit `/v1/messages`.
  Uri get messagesUri {
    final prefix = baseUrl.endsWith('/v1') ? baseUrl : '$baseUrl/v1';
    return Uri.parse('$prefix/messages');
  }

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    final body = buildRequestBody(model: model, messages: messages, tools: tools);
    final http.Response response;
    try {
      response = await _client
          .post(
            messagesUri,
            headers: {
              'x-api-key': apiKey.trim(),
              'anthropic-version': apiVersion,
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
        'Provider connection failed: '
        '${OpenAiCompatibleProviderAdapter.briefBody(error.message)}',
        retryable: true,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ProviderTurnException(
        'Provider failed (${response.statusCode}): '
        '${OpenAiCompatibleProviderAdapter.briefBody(response.body)}',
        retryable: OpenAiCompatibleProviderAdapter.isRetryableStatus(
          response.statusCode,
        ),
        statusCode: response.statusCode,
      );
    }
    return parseResponse(response.body);
  }

  /// Request body for one Messages turn. Visible for tests.
  Map<String, Object?> buildRequestBody({
    required String model,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
    String? toolChoice,
  }) {
    final translated = translateMessages(messages);
    final body = <String, Object?>{
      'model': model.trim(),
      'max_tokens': maxTokens > 0 ? maxTokens : defaultMaxTokens,
      'messages': translated.messages,
      if (translated.system.isNotEmpty) 'system': translated.system,
      if (tools.isNotEmpty) 'tools': encodeTools(tools),
      if (tools.isNotEmpty) 'tool_choice': encodeToolChoice(toolChoice),
    };
    return body;
  }

  /// Neutral tool specs as Anthropic tool definitions (`input_schema`, not
  /// `function.parameters`). The JSON Schema itself is passed through
  /// byte-identical.
  static List<Map<String, Object?>> encodeTools(List<AgentToolSpec> tools) {
    return tools
        .map(
          (tool) => {
            'name': tool.name,
            'description': tool.description,
            'input_schema': tool.inputSchema,
          },
        )
        .toList(growable: false);
  }

  /// `auto` / `none` / `required` (OpenAI wording) as Anthropic's
  /// `{"type": "auto" | "any"}` object.
  static Map<String, Object?> encodeToolChoice(String? choice) {
    switch (choice?.trim().toLowerCase()) {
      case 'none':
        // Anthropic has no "none" type: the documented equivalent is to send
        // no tools at all, which the caller decides. `auto` is the safe
        // fallback here.
        return const {'type': 'auto'};
      case 'required':
      case 'any':
        return const {'type': 'any'};
      default:
        return const {'type': 'auto'};
    }
  }

  /// Translates the provider-neutral history into Anthropic's
  /// strict-alternation message list plus the top-level `system` prompt.
  static ({String system, List<Map<String, Object?>> messages})
  translateMessages(List<VoiceChatMessage> messages) {
    final systemParts = <String>[];
    final out = <Map<String, Object?>>[];
    final outRoles = <String>[];
    final outBlocks = <List<Map<String, Object?>>>[];

    void append(String role, List<Map<String, Object?>> blocks) {
      if (blocks.isEmpty) return;
      if (outRoles.isNotEmpty && outRoles.last == role) {
        outBlocks.last.addAll(blocks);
        return;
      }
      outRoles.add(role);
      outBlocks.add(List<Map<String, Object?>>.from(blocks));
    }

    for (final message in messages) {
      final role = message.role.trim().toLowerCase();
      if (role == 'system' || role == 'developer') {
        // Anthropic has no system *message*: hoist it to the top-level param.
        final text = message.content.trim();
        if (text.isNotEmpty) systemParts.add(text);
        continue;
      }
      if (role == 'tool') {
        // Tool results are user-role `tool_result` blocks, never a tool role.
        append('user', [
          {
            'type': 'tool_result',
            'tool_use_id': message.toolCallId ?? '',
            'content': message.content,
          },
        ]);
        continue;
      }
      if (role == 'assistant') {
        append('assistant', _assistantBlocks(message));
        continue;
      }
      append('user', _userBlocks(message));
    }

    for (var i = 0; i < outRoles.length; i++) {
      out.add({'role': outRoles[i], 'content': outBlocks[i]});
    }
    // A `tool_result` user message must lead with its results; nothing else in
    // the conversation may precede the message that answers a `tool_use`.
    return (system: systemParts.join('\n\n'), messages: out);
  }

  static List<Map<String, Object?>> _assistantBlocks(VoiceChatMessage message) {
    final blocks = <Map<String, Object?>>[];
    final text = message.content.trim();
    if (text.isNotEmpty) blocks.add({'type': 'text', 'text': text});
    for (final call in message.toolCalls) {
      blocks.add({
        'type': 'tool_use',
        'id': call.id,
        'name': call.name,
        'input': call.arguments ?? _decodeArguments(call.argumentsJson),
      });
    }
    if (blocks.isEmpty) {
      // An empty assistant turn would be rejected: keep a single text block.
      blocks.add({'type': 'text', 'text': '…'});
    }
    return blocks;
  }

  static List<Map<String, Object?>> _userBlocks(VoiceChatMessage message) {
    final parts = message.contentParts;
    if (parts != null && parts.isNotEmpty) {
      final blocks = <Map<String, Object?>>[];
      for (final part in parts) {
        final converted = _userPartBlock(part);
        if (converted != null) blocks.add(converted);
      }
      if (blocks.isNotEmpty) return blocks;
    }
    final text = message.content;
    return [
      {'type': 'text', 'text': text.isEmpty ? '…' : text},
    ];
  }

  /// Neutral content part (`text` / OpenAI-style `image_url` data URL) as an
  /// Anthropic content block, or null when the part carries nothing usable.
  static Map<String, Object?>? _userPartBlock(Map<String, Object?> part) {
    final type = part['type'];
    if (type == 'text') {
      final text = part['text'];
      return text is String && text.isNotEmpty
          ? {'type': 'text', 'text': text}
          : null;
    }
    if (type == 'image_url') {
      final imageUrl = part['image_url'];
      final url = imageUrl is Map ? imageUrl['url'] : null;
      if (url is! String || url.isEmpty) return null;
      return _imageBlock(url);
    }
    return null;
  }

  /// `data:image/png;base64,AAAA` as an Anthropic base64 image source.
  static Map<String, Object?>? _imageBlock(String url) {
    if (!url.startsWith('data:')) return null;
    final comma = url.indexOf(',');
    if (comma < 0) return null;
    final header = url.substring(5, comma);
    final data = url.substring(comma + 1);
    if (data.isEmpty) return null;
    final mediaType = header.split(';').first.trim();
    if (mediaType.isEmpty) return null;
    return {
      'type': 'image',
      'source': {
        'type': 'base64',
        'media_type': mediaType,
        'data': data,
      },
    };
  }

  /// Decoded arguments object from the neutral JSON string, `{}` if the model
  /// produced something that is not an object. Never double-parses an object.
  static Map<String, Object?> _decodeArguments(String argumentsJson) {
    final trimmed = argumentsJson.trim();
    if (trimmed.isEmpty) return const <String, Object?>{};
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } on FormatException {
      // Fall through: `tool_use.input` must be an object.
    }
    return const <String, Object?>{};
  }

  /// Parses one Messages response body into the neutral turn result.
  ///
  /// `tool_use.input` is an already-decoded object, so it is read directly and
  /// encoded exactly once into the neutral argument string.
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
    final rawBlocks = decoded['content'];
    if (rawBlocks is! List) {
      throw const ProviderTurnException(
        'Provider response had no content blocks.',
      );
    }
    final textParts = <String>[];
    final toolCalls = <MetaToolCall>[];
    for (final entry in rawBlocks) {
      if (entry is! Map) continue;
      final block = Map<Object?, Object?>.from(entry);
      switch (block['type']) {
        case 'text':
          final text = block['text'];
          if (text is String && text.trim().isNotEmpty) {
            textParts.add(text.trim());
          }
          break;
        case 'tool_use':
          final rawInput = block['input'];
          final input = rawInput is Map
              ? rawInput.map((key, value) => MapEntry('$key', value))
              : const <String, Object?>{};
          final rawId = block['id'];
          final rawName = block['name'];
          final name = rawName is String ? rawName.trim() : '';
          final id = rawId is String && rawId.trim().isNotEmpty
              ? rawId.trim()
              : 'toolu_${name.isEmpty ? 'tool' : name}_'
                    '${identityHashCode(block)}';
          toolCalls.add(
            MetaToolCall.fromArguments(
              id: id,
              name: name,
              argumentsJson: jsonEncode(input),
            ),
          );
          break;
      }
    }
    final content = textParts.join('\n').trim();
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
}
