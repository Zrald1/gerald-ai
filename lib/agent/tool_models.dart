import 'dart:convert';

import 'tool_visual_cue.dart' show CueScreenPoint;

export 'tool_visual_cue.dart' show CueScreenPoint;

/// Risk tier for a local computer tool.
///
/// The tier is decided by Gerald (see `tool_policy.dart`), never by the model
/// and never by a provider: `readOnly` runs immediately, `guardedWrite` is
/// confined by the Python daemon to allowed roots, and `highRisk` always
/// requires an explicit human approval.
enum ToolRisk { readOnly, guardedWrite, highRisk }

extension ToolRiskInfo on ToolRisk {
  /// Short, provider-neutral label for UI badges and logs.
  String get label => switch (this) {
    ToolRisk.readOnly => 'read only',
    ToolRisk.guardedWrite => 'guarded write',
    ToolRisk.highRisk => 'high risk',
  };

  /// Whether a call at this tier must be approved by the user before running.
  bool get requiresApproval => this == ToolRisk.highRisk;

  /// Raw enum name, for stable serialisation in logs/tests.
  String get wireName => name;
}

/// Provider-neutral description of a tool Gerald can execute locally.
///
/// [inputSchema] is the JSON Schema object advertised by the MCP daemon. This
/// type carries no provider-specific shape (no `function` wrapper, no
/// `tool_choice`); each LLM provider adapter converts it on its own side.
class AgentToolSpec {
  const AgentToolSpec({
    required this.name,
    required this.description,
    required this.inputSchema,
    required this.risk,
  });

  final String name;
  final String description;
  final Map<String, Object?> inputSchema;
  final ToolRisk risk;

  /// Names of the arguments declared by the schema, if any.
  List<String> get argumentNames {
    final properties = inputSchema['properties'];
    if (properties is Map) {
      return [for (final key in properties.keys) '$key'];
    }
    return const [];
  }

  @override
  String toString() => 'AgentToolSpec($name, ${risk.name})';
}

/// One provider-independent tool invocation requested by the model.
///
/// [argumentsJson] is the raw argument string exactly as the model produced
/// it, so malformed JSON can be reported honestly instead of silently fixed.
/// [arguments] is the decoded map, empty when decoding failed. When decoding
/// fails, [parseError] explains why and the call must not be executed.
class AgentToolCall {
  const AgentToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
    required this.arguments,
    this.parseError,
  });

  /// Decodes a model-produced argument string defensively.
  ///
  /// A blank string is treated as "no arguments" (an empty object). Anything
  /// that is not a JSON object becomes a call with [parseError] set and empty
  /// [arguments] — never a thrown exception.
  factory AgentToolCall.parse({
    required String id,
    required String name,
    required String argumentsJson,
  }) {
    final trimmed = argumentsJson.trim();
    if (trimmed.isEmpty) {
      return AgentToolCall(
        id: id,
        name: name,
        argumentsJson: argumentsJson,
        arguments: const {},
      );
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) {
        return AgentToolCall(
          id: id,
          name: name,
          argumentsJson: argumentsJson,
          arguments: const {},
          parseError:
              'arguments must be a JSON object, got ${_jsonTypeName(decoded)}',
        );
      }
      return AgentToolCall(
        id: id,
        name: name,
        argumentsJson: argumentsJson,
        arguments: _stringKeyed(decoded),
      );
    } on FormatException catch (error) {
      return AgentToolCall(
        id: id,
        name: name,
        argumentsJson: argumentsJson,
        arguments: const {},
        parseError: 'arguments are not valid JSON: ${error.message}',
      );
    }
  }

  final String id;
  final String name;
  final String argumentsJson;
  final Map<String, Object?> arguments;

  /// Non-null when [argumentsJson] could not be decoded into an object.
  final String? parseError;

  bool get hasParseError => parseError != null;

  @override
  String toString() =>
      'AgentToolCall($id, $name, args: ${argumentsJson.length} chars)';

  static Map<String, Object?> _stringKeyed(Map<dynamic, dynamic> map) {
    return {
      for (final entry in map.entries) '${entry.key}': entry.value,
    };
  }

  static String _jsonTypeName(Object? value) {
    if (value == null) return 'null';
    if (value is List) return 'array';
    if (value is String) return 'string';
    if (value is num) return 'number';
    if (value is bool) return 'boolean';
    return 'object';
  }
}

/// One bounded, content-free record of a tool call for tracing/memory.
///
/// Deliberately carries only the tool name, whether it succeeded and an
/// optional short error code. Arguments, output text, page contents and tool
/// results must never be stored here.
class ToolTraceEntry {
  const ToolTraceEntry({
    required this.name,
    required this.ok,
    this.errorCode,
  });

  final String name;
  final bool ok;

  /// Short machine-ish error classification (`denied`, `invalid_arguments`,
  /// `unknown_tool`, `timeout`, `error`, …). Never raw tool output.
  final String? errorCode;

  Map<String, Object?> toJson() => {
    'name': name,
    'ok': ok,
    if (errorCode != null) 'errorCode': errorCode,
  };

  @override
  String toString() =>
      'ToolTraceEntry($name, ok: $ok${errorCode == null ? '' : ', $errorCode'})';
}

/// One image returned by a tool call, in provider-neutral form.
///
/// [data] is base64-encoded image bytes (no `data:` prefix) exactly as the MCP
/// daemon handed it over, and [mimeType] is its declared media type. Both come
/// straight from the trusted local daemon; nothing here is model-authored.
///
/// The image bytes never enter [AgentToolResult.content]: the string part of a
/// result is bounded by `kDefaultMaxToolOutputChars`, while images travel as
/// separate content parts so the character cap cannot corrupt or truncate them.
class NormalizedImage {
  const NormalizedImage({
    required this.mimeType,
    required this.data,
    required this.label,
  });

  /// Media type as reported by the daemon, e.g. `image/png`.
  final String mimeType;

  /// Base64-encoded image bytes, without a `data:` prefix.
  final String data;

  /// Short human/model-facing label for this image (the nearest preceding text
  /// line in the same tool result, or the tool name when there is none).
  final String label;

  /// `data:` URL used as the `image_url.url` value for vision-capable models.
  String get dataUrl => 'data:$mimeType;base64,$data';

  @override
  String toString() =>
      'NormalizedImage($mimeType, ${data.length} base64 chars, $label)';
}

/// Outcome of one local tool call, in the provider-neutral shape every LLM
/// adapter replays back to its model.
class AgentToolResult {
  const AgentToolResult({
    required this.callId,
    required this.content,
    required this.isError,
    this.errorCode,
    this.screenPoints = const [],
    this.images = const [],
  });

  /// A successful result.
  factory AgentToolResult.success({
    required String callId,
    required String content,
    List<CueScreenPoint> screenPoints = const [],
    List<NormalizedImage> images = const [],
  }) {
    return AgentToolResult(
      callId: callId,
      content: content,
      isError: false,
      screenPoints: screenPoints,
      images: images,
    );
  }

  /// A failed result; the model receives [message] as an error it can react to.
  factory AgentToolResult.error({
    required String callId,
    required String message,
    String? errorCode,
  }) {
    return AgentToolResult(
      callId: callId,
      content: message,
      isError: true,
      errorCode: errorCode,
    );
  }

  /// Returns a copy of this result carrying [screenPoints].
  AgentToolResult withScreenPoints(List<CueScreenPoint> screenPoints) {
    if (screenPoints.isEmpty) return this;
    return AgentToolResult(
      callId: callId,
      content: content,
      isError: isError,
      errorCode: errorCode,
      screenPoints: screenPoints,
      images: images,
    );
  }

  final String callId;
  final String content;
  final bool isError;

  /// Short machine-ish failure classification (`timeout`, `denied`,
  /// `path_not_allowed`, …) for traces. Never contains tool output.
  final String? errorCode;

  /// Bounded screen-pixel points extracted from a pointer tool's result, for
  /// the real-screen cursor landing cue only.
  ///
  /// Security: this never enters [content], tool traces, the model transcript
  /// or logs — it is populated solely from whitelisted numeric result keys
  /// (see `extractCueScreenPoint`) and consumed by the tool loop's landing
  /// cue.
  final List<CueScreenPoint> screenPoints;

  /// Images returned by this call, in the order the daemon produced them.
  ///
  /// Kept out of [content] on purpose: image bytes are handed to the model as
  /// separate content parts (see the agent loop's image injection) and are
  /// never counted against the string output cap.
  final List<NormalizedImage> images;

  @override
  String toString() =>
      'AgentToolResult($callId, isError: $isError, ${content.length} chars'
      '${images.isEmpty ? '' : ', ${images.length} images'})';
}
