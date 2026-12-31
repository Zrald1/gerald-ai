import 'tool_models.dart';

/// Provider-neutral boundary to Gerald's local computer tools.
///
/// The concrete implementation in production talks MCP over stdio to the Python
/// daemon (`McpToolRuntime`); tests use fakes. Nothing in this interface knows
/// about Meta, OpenAI, or any other provider's function-calling shape.
abstract class AgentToolRuntime {
  /// Lists the tools the runtime can execute.
  ///
  /// Implementations must be cheap to call repeatedly (cache the list) and
  /// must not throw for an unavailable backend: an unreachable daemon yields
  /// an empty list so the agent can still answer without tools.
  Future<List<AgentToolSpec>> listTools();

  /// Executes one tool call.
  ///
  /// Tool-level failures are returned as [AgentToolResult] with
  /// `isError: true`; they are never thrown. A malformed call (bad JSON
  /// arguments, unknown tool, schema violation) must also come back as an
  /// error result rather than an exception.
  Future<AgentToolResult> callTool(AgentToolCall call);

  /// Releases the underlying transport/process. Safe to call more than once.
  Future<void> dispose();
}

/// A tool call could not be executed for a non-tool reason (for example a
/// malformed call, which the runtime turns into an error result).
///
/// Kept for callers that want to convert such an exception into an
/// [AgentToolResult] without string-matching.
class AgentToolRuntimeException implements Exception {
  const AgentToolRuntimeException(this.message, {this.callId});

  final String message;
  final String? callId;

  AgentToolResult toResult() =>
      AgentToolResult.error(callId: callId ?? 'unknown', message: message);

  @override
  String toString() => 'AgentToolRuntimeException: $message';
}
