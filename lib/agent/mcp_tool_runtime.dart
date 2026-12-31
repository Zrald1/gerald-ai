import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mcp_client/mcp_client.dart' as mcp;

import 'tool_models.dart';
import 'tool_policy.dart';
import 'tool_runtime.dart';
import 'tool_schema_validator.dart';

/// Default cap on the string handed back to the model for a single tool call.
const int kDefaultMaxToolOutputChars = 16000;

/// Hard per-call ceiling on how many images one tool result may hand to the
/// model. Beyond this the images are dropped and the text part says so.
const int kDefaultMaxImagesPerCall = 50;

/// Hard per-image ceiling in base64 characters (about 6 MB of raw bytes).
/// Anything larger is dropped and noted in the text part: the provider would
/// reject or silently discard an oversized image anyway.
const int kDefaultMaxImageBase64Chars = 8000000;

/// A call's result split into the bounded text handed to the model and the
/// images that travel as separate vision content parts.
class NormalizedToolResult {
  const NormalizedToolResult({required this.content, required this.images});

  /// Bounded string part, including a readable `[image …]` line for every
  /// image that was kept as well as notes about any image that was dropped.
  final String content;

  /// Kept images, in result order, each with its label and mime type.
  final List<NormalizedImage> images;
}

/// A call's result, normalized into one bounded string.
///
/// Image blocks contribute a readable `[image <mime>, <n> base64 chars]` line
/// only; use [normalizeMcpToolResult] when the image bytes themselves are
/// needed (they are, for vision models).
String normalizeMcpToolResultContent(
  mcp.CallToolResult result, {
  int maxLength = kDefaultMaxToolOutputChars,
}) {
  return normalizeMcpToolResult(result, maxLength: maxLength).content;
}

/// Normalizes one MCP call result into its bounded text plus its images.
///
/// [toolName] is the fallback label for images that are not preceded by any
/// text line inside the same result. [maxLength] bounds the *string* part only
/// — image bytes are never counted against it. Images over [maxImages] or over
/// [maxImageBase64Chars] base64 characters are dropped, and the text part says
/// so explicitly rather than silently losing them.
NormalizedToolResult normalizeMcpToolResult(
  mcp.CallToolResult result, {
  String? toolName,
  int maxLength = kDefaultMaxToolOutputChars,
  int maxImages = kDefaultMaxImagesPerCall,
  int maxImageBase64Chars = kDefaultMaxImageBase64Chars,
}) {
  final parts = <String>[];
  final images = <NormalizedImage>[];
  var droppedTooMany = 0;
  var droppedTooLarge = 0;
  // The label for an image block is the nearest preceding text line in the
  // same result (the daemon emits `image i/N: <name>` labels), falling back to
  // the tool name so an unlabelled image is still attributable.
  var lastTextLine = '';
  final fallbackLabel = (toolName ?? '').trim();
  for (final block in result.content) {
    if (block is mcp.TextContent) {
      final line = _lastMeaningfulLine(block.text);
      if (line.isNotEmpty) lastTextLine = line;
      if (block.text.isNotEmpty) parts.add(block.text);
      continue;
    }
    if (block is mcp.ImageContent) {
      final label = lastTextLine.isNotEmpty
          ? lastTextLine
          : (fallbackLabel.isNotEmpty ? fallbackLabel : 'image');
      if (images.length >= maxImages) {
        droppedTooMany += 1;
      } else if (block.data.length > maxImageBase64Chars) {
        droppedTooLarge += 1;
      } else {
        images.add(
          NormalizedImage(
            mimeType: block.mimeType,
            data: block.data,
            label: label,
          ),
        );
      }
      // The trace line stays readable whether or not the image was kept.
      parts.add(_describeContentBlock(block));
      continue;
    }
    final described = _describeContentBlock(block);
    if (described.isNotEmpty) parts.add(described);
  }
  final structured = result.structuredContent;
  if (structured != null) {
    final encoded = _encodeStructured(structured);
    if (encoded.isNotEmpty && !parts.contains(encoded)) parts.add(encoded);
  }
  if (droppedTooMany > 0) {
    parts.add('[dropped $droppedTooMany image(s): over the $maxImages-image '
        'per-call limit]');
  }
  if (droppedTooLarge > 0) {
    parts.add('[dropped $droppedTooLarge image(s): each larger than '
        '$maxImageBase64Chars base64 chars]');
  }
  final joined = parts.join('\n');
  final content = joined.trim().isEmpty
      ? '(no output)'
      : boundToolOutput(joined, maxLength: maxLength);
  return NormalizedToolResult(content: content, images: images);
}

/// Last non-empty line of [text], trimmed and bounded, for use as a label.
String _lastMeaningfulLine(String text) {
  final lines = text.split('\n');
  for (var index = lines.length - 1; index >= 0; index--) {
    final line = lines[index].trim();
    if (line.isEmpty) continue;
    return line.length <= 120 ? line : '${line.substring(0, 120)}…';
  }
  return '';
}

/// Whether a payload is the daemon's JSON failure envelope.
///
/// The Gerald Python daemon reports policy and validation failures (a path
/// outside the allowed roots, an existing target without `overwrite`, an
/// ambiguous edit, …) as an *ordinary* MCP result whose JSON payload is
/// `{"ok": false, "error": {"code": ..., "message": ...}}`, leaving the MCP
/// `isError` flag unset. Treating that shape as an error here is what stops a
/// refused action from being reported to the model and the user as a success.
///
/// Only a JSON *object* whose `ok` is literally `false` counts; ordinary text
/// results, `ok: true` envelopes and non-object JSON are not errors.
bool daemonEnvelopeReportsFailure(Object? payload) {
  final Object? decoded;
  if (payload is String) {
    final trimmed = payload.trim();
    // Only a JSON object can be an envelope; skip the decode for the rest.
    if (!trimmed.startsWith('{')) return false;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return false;
    }
  } else {
    decoded = payload;
  }
  if (decoded is Map) {
    final ok = decoded['ok'];
    return ok is bool && !ok;
  }
  return false;
}

/// Whether an MCP tool result should be surfaced as a failed call.
///
/// True when the protocol says so (MCP `isError`), or when an `ok: false`
/// daemon envelope appears in `structuredContent` or in any text block.
/// [normalizeMcpToolResultContent] is untouched: the full bounded content is
/// still handed back to the model so it can read the error and self-correct.
bool isMcpToolResultError(mcp.CallToolResult result) {
  if (result.isError == true) return true;
  if (daemonEnvelopeReportsFailure(result.structuredContent)) return true;
  for (final block in result.content) {
    if (block is mcp.TextContent &&
        daemonEnvelopeReportsFailure(block.text)) {
      return true;
    }
    if (block is mcp.EmbeddedResource &&
        daemonEnvelopeReportsFailure(block.resource.text)) {
      return true;
    }
  }
  return false;
}

/// Truncates [content] to [maxLength] characters and says so, so the model is
/// told it is looking at a truncated result instead of being misled.
String boundToolOutput(
  String content, {
  int maxLength = kDefaultMaxToolOutputChars,
}) {
  if (maxLength <= 0) return '';
  if (content.length <= maxLength) return content;
  const note = '\n[truncated]';
  final keep = maxLength > note.length ? maxLength - note.length : maxLength;
  return '${content.substring(0, keep)}$note';
}

String _describeContentBlock(mcp.ContentBlock block) {
  if (block is mcp.TextContent) return block.text;
  if (block is mcp.ResourceLink) {
    return 'resource: ${block.uri}';
  }
  if (block is mcp.EmbeddedResource) {
    final resource = block.resource;
    final text = resource.text;
    if (text != null && text.isNotEmpty) return text;
    final mime = resource.mimeType;
    return 'resource: ${resource.uri}${mime == null ? '' : ' ($mime)'}';
  }
  if (block is mcp.ImageContent) {
    return '[image ${block.mimeType}, ${block.data.length} base64 chars]';
  }
  if (block is mcp.AudioContent) {
    return '[audio ${block.mimeType}, ${block.data.length} base64 chars]';
  }
  try {
    return jsonEncode(block.toJson());
  } catch (_) {
    return '$block';
  }
}

String _encodeStructured(Object? structured) {
  if (structured is String) return structured;
  try {
    return jsonEncode(structured);
  } catch (_) {
    return '$structured';
  }
}

/// Normalizes an MCP `inputSchema` into a plain JSON object suitable for any
/// provider's function-calling schema.
///
/// MCP requires `type: "object"` at the root; some servers omit it. The schema
/// is deep-copied so the caller never holds a live view of MCP internals.
Map<String, Object?> normalizeToolInputSchema(Map<String, Object?> schema) {
  final copy = <String, Object?>{};
  for (final entry in schema.entries) {
    copy[entry.key] = _jsonCopy(entry.value);
  }
  final type = copy['type'];
  if (type is! String || type.isEmpty) {
    copy['type'] = 'object';
  }
  final properties = copy['properties'];
  if (properties == null) {
    copy['properties'] = <String, Object?>{};
  } else if (properties is! Map) {
    copy['properties'] = <String, Object?>{};
  }
  return copy;
}

Object? _jsonCopy(Object? value) {
  if (value is Map) {
    return <String, Object?>{
      for (final entry in value.entries) '${entry.key}': _jsonCopy(entry.value),
    };
  }
  if (value is List) {
    return [for (final item in value) _jsonCopy(item)];
  }
  if (value is num || value is bool || value is String || value == null) {
    return value;
  }
  return '$value';
}

/// Converts one MCP `Tool` into the provider-neutral [AgentToolSpec].
///
/// The risk tier comes from Gerald's own catalogue, never from the server's
/// `annotations` hints: a daemon (or a compromised daemon) must not be able to
/// downgrade its own risk tier.
AgentToolSpec agentToolSpecFromMcp(mcp.Tool tool) {
  return AgentToolSpec(
    name: tool.name,
    description: (tool.description ?? '').trim(),
    inputSchema: normalizeToolInputSchema(tool.inputSchema),
    risk: classifyToolRisk(tool.name),
  );
}

/// A daemon script plus the interpreter and directory to run it with.
class McpServerLaunchConfig {
  const McpServerLaunchConfig({
    required this.pythonExecutable,
    required this.scriptPath,
    required this.workingDirectory,
  });

  final String pythonExecutable;
  final String scriptPath;
  final String workingDirectory;
}

/// Finds `tools/gerald_mcp_server.py` in development and
/// `data/tools/gerald_mcp_server.py` in a packaged release.
///
/// Candidates are checked in order: [override], the release layout next to the
/// executable, then each ancestor of the executable directory and of the
/// current directory looking for `gerald_overlay/tools/` or `tools/`.
/// [exists] is injectable so the search is unit-testable.
String? findGeraldMcpServerScript({
  String? override,
  String? resolvedExecutable,
  String? currentDirectory,
  bool Function(String path)? exists,
}) {
  final fileExists = exists ?? (String path) => File(path).existsSync();
  if (override != null && override.trim().isNotEmpty) {
    final candidate = _normalizePath(override.trim());
    return fileExists(candidate) ? candidate : null;
  }

  final candidates = <String>[];
  void addCandidate(String root, String relative) {
    final base = _normalizePath(root);
    if (base.isEmpty) return;
    final path = _normalizePath('$base/$relative');
    if (!candidates.contains(path)) candidates.add(path);
  }

  // Release layout: <exe dir>/data/tools/gerald_mcp_server.py
  final executable = resolvedExecutable ?? Platform.resolvedExecutable;
  final exeDir = _directoryOf(executable);
  if (exeDir != null) {
    addCandidate(exeDir, 'data/tools/gerald_mcp_server.py');
  }

  final starts = <String?>[
    exeDir,
    _directoryOf(currentDirectory ?? Directory.current.path),
  ];
  for (final start in starts) {
    if (start == null || start.isEmpty) continue;
    var dir = start;
    for (var depth = 0; depth < 6; depth++) {
      addCandidate(dir, 'tools/gerald_mcp_server.py');
      addCandidate(dir, 'gerald_overlay/tools/gerald_mcp_server.py');
      final parent = _parentOf(dir);
      if (parent == null || parent == dir) break;
      dir = parent;
    }
  }

  for (final candidate in candidates) {
    if (fileExists(candidate)) return candidate;
  }
  return null;
}

String _normalizePath(String path) =>
    path.replaceAll('\\', '/').replaceAll(RegExp(r'/+'), '/');

String? _directoryOf(String? path) {
  if (path == null || path.trim().isEmpty) return null;
  final normalized = _normalizePath(path.trim());
  final index = normalized.lastIndexOf('/');
  if (index <= 0) return null;
  return normalized.substring(0, index);
}

String? _parentOf(String directory) {
  final normalized = _normalizePath(directory).replaceAll(RegExp(r'/+$'), '');
  final index = normalized.lastIndexOf('/');
  if (index <= 0) return null;
  final parent = normalized.substring(0, index);
  // Keep a Windows drive root ("C:/") intact.
  if (RegExp(r'^[A-Za-z]:$').hasMatch(parent)) return '$parent/';
  return parent;
}

/// Resolves the Python interpreter used to launch the daemon.
///
/// Order: explicit [override] → `GERALD_PYTHON` → a project-local virtualenv
/// next to the tools directory → `python` on `PATH`.
String resolvePythonExecutable({
  String? override,
  String? scriptPath,
  Map<String, String>? environment,
  bool Function(String path)? exists,
}) {
  final fileExists = exists ?? (String path) => File(path).existsSync();
  if (override != null && override.trim().isNotEmpty) return override.trim();

  final env = environment ?? Platform.environment;
  final fromEnv = env[kPythonEnvVar];
  if (fromEnv != null && fromEnv.trim().isNotEmpty) return fromEnv.trim();

  final toolsDir = _directoryOf(scriptPath ?? '');
  if (toolsDir != null) {
    final venvPython = Platform.isWindows
        ? '$toolsDir/.venv/Scripts/python.exe'
        : '$toolsDir/.venv/bin/python';
    if (fileExists(venvPython)) return venvPython;
  }
  return Platform.isWindows ? 'python' : 'python3';
}

/// Builds the environment passed to the daemon process.
///
/// The allowed roots are how the Dart side configures the Python hard boundary.
/// Nothing here is logged: the map itself is the only place secrets could sit.
Map<String, String> buildDaemonEnvironment({
  required List<String> allowedRoots,
  Map<String, String>? extra,
  bool? hostIsWindows,
}) {
  final isWindows = hostIsWindows ?? Platform.isWindows;
  final separator = isWindows ? ';' : ':';
  final environment = <String, String>{
    // Keep the daemon's stdout unbuffered and UTF-8 so JSON-RPC never stalls
    // or mangles non-ASCII paths.
    'PYTHONUNBUFFERED': '1',
    'PYTHONIOENCODING': 'utf-8',
    'PYTHONUTF8': '1',
  };
  if (allowedRoots.isNotEmpty) {
    environment[kAllowedRootsEnvVar] = allowedRoots.join(separator);
  }
  if (extra != null) environment.addAll(extra);
  return environment;
}

/// The minimal MCP client surface [McpToolRuntime] depends on.
///
/// Extracting this interface keeps the recovery logic (timeouts, dropped
/// transports, read-only retry) unit-testable without spawning Python.
abstract class McpClientHandle {
  Future<List<mcp.Tool>> listTools();
  Future<mcp.CallToolResult> callTool(
    String name,
    Map<String, dynamic> arguments,
  );
  void dispose();
}

/// Creates a live MCP client handle for a launch configuration.
///
/// The default implementation launches `gerald_mcp_server.py` over stdio;
/// tests inject fakes.
typedef McpClientFactory =
    Future<McpClientHandle> Function({
      required McpServerLaunchConfig launch,
      required mcp.McpClientConfig config,
      required Map<String, String> environment,
    });

class _StdioMcpClientHandle implements McpClientHandle {
  _StdioMcpClientHandle(this._client);

  final mcp.Client _client;

  @override
  Future<List<mcp.Tool>> listTools() => _client.listTools();

  @override
  Future<mcp.CallToolResult> callTool(
    String name,
    Map<String, dynamic> arguments,
  ) => _client.callTool(name, arguments);

  @override
  void dispose() => _client.dispose();
}

/// [AgentToolRuntime] backed by the Python MCP daemon over stdio.
///
/// Lifecycle: the client/process is created lazily on the first
/// [listTools]/[callTool]; [dispose] disconnects and shuts the child down.
/// Every failure is converted into an honest result — a missing Python, a dead
/// daemon or a malformed call never throws into the voice path.
///
/// Recovery: a timed-out or poisoned transport is dropped so the next call
/// reconnects. A single automatic retry is allowed **only** for read-only
/// tools; a mutating or ambiguous call is never silently replayed.
class McpToolRuntime implements AgentToolRuntime {
  McpToolRuntime({
    String? pythonExecutable,
    String? serverScriptPath,
    List<String>? allowedRoots,
    this.extraEnvironment,
    this.requestTimeout = const Duration(seconds: 60),
    this.connectTimeout = const Duration(seconds: 30),
    this.maxOutputChars = kDefaultMaxToolOutputChars,
    this.clientName = 'gerald',
    this.clientVersion = '1.0.0',
    this.maxRetries = 1,
    this.retryDelay = const Duration(milliseconds: 250),
    this.maxReadOnlyRetries = 1,
    McpClientFactory? clientFactory,
  }) : pythonExecutableOverride = pythonExecutable,
       serverScriptOverride = serverScriptPath,
       allowedRootsOverride = allowedRoots,
       _clientFactory = clientFactory ?? _connectStdioClient;

  final Duration requestTimeout;
  final Duration connectTimeout;
  final int maxOutputChars;
  final String clientName;
  final String clientVersion;
  final int maxRetries;
  final Duration retryDelay;

  /// How many extra attempts a `ToolRisk.readOnly` call may make after its
  /// transport was dropped. Mutating calls always get zero retries.
  final int maxReadOnlyRetries;

  final McpClientFactory _clientFactory;

  /// Optional explicit Python interpreter (wins over `GERALD_PYTHON`).
  final String? pythonExecutableOverride;

  /// Optional explicit path to `gerald_mcp_server.py`.
  final String? serverScriptOverride;

  /// Optional explicit allowed roots for the daemon (wins over the env list).
  final List<String>? allowedRootsOverride;

  /// Optional extra environment entries passed to the daemon process.
  final Map<String, String>? extraEnvironment;

  final ToolSchemaValidator _validator = const ToolSchemaValidator();

  McpClientHandle? _client;
  Future<McpClientHandle?>? _connecting;
  List<AgentToolSpec>? _specs;
  bool _disposed = false;
  String? _lastError;

  /// The most recent launch/transport problem, for diagnostics. Never contains
  /// environment values or secrets.
  String? get lastError => _lastError;

  bool get isDisposed => _disposed;

  /// The specs discovered so far (empty until [listTools] succeeds).
  List<AgentToolSpec> get cachedSpecs => _specs ?? const [];

  @override
  Future<List<AgentToolSpec>> listTools() async {
    if (_disposed) return const [];
    final cached = _specs;
    if (cached != null) return cached;
    final client = await _ensureClient();
    if (client == null) return const [];
    try {
      final tools = await client.listTools().timeout(requestTimeout);
      final specs = <AgentToolSpec>[];
      for (final tool in tools) {
        if (!_validator.isValidToolName(tool.name)) {
          // A malformed name would sink an entire provider request, so the
          // tool is dropped rather than exposed.
          continue;
        }
        specs.add(agentToolSpecFromMcp(tool));
      }
      _specs = List.unmodifiable(specs);
      _lastError = null;
      return _specs!;
    } on TimeoutException {
      // A listTools timeout means the daemon is wedged: drop the transport so
      // the next attempt starts a fresh child instead of reusing a poisoned
      // one.
      _lastError = 'tools/list timed out after ${requestTimeout.inSeconds}s';
      _dropClient();
      return const [];
    } catch (error) {
      _lastError = 'tools/list failed: ${_briefError(error)}';
      _dropClient();
      return const [];
    }
  }

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    if (_disposed) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'Tool runtime is shut down.',
      );
    }
    final parseError = call.parseError;
    if (parseError != null) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'Invalid arguments for ${call.name}: $parseError',
        errorCode: 'invalid_arguments',
      );
    }
    if (!_validator.isValidToolName(call.name)) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'Invalid tool name "${call.name}".',
        errorCode: 'invalid_arguments',
      );
    }
    final specs = await listTools();
    if (specs.isEmpty) {
      return AgentToolResult.error(
        callId: call.id,
        message:
            'Local tools are unavailable: ${_lastError ?? 'the tool daemon did not start'}.',
        errorCode: 'runtime_unavailable',
      );
    }
    final validation = _validator.validateCall(call: call, specs: specs);
    if (!validation.isValid) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'Invalid call to ${call.name}: ${validation.message}',
        errorCode: 'invalid_arguments',
      );
    }

    // Risk comes from Gerald's catalogue, never the daemon. Only a read-only
    // call may be repeated after its transport was dropped; a mutating or
    // ambiguous call could already have had an effect, so it is never replayed.
    final risk = classifyToolRisk(call.name);
    final retries = risk == ToolRisk.readOnly
        ? (maxReadOnlyRetries < 0 ? 0 : maxReadOnlyRetries)
        : 0;

    for (var attempt = 0; attempt <= retries; attempt++) {
      final client = await _ensureClient();
      if (client == null) {
        return AgentToolResult.error(
          callId: call.id,
          message:
              'Local tools are unavailable: ${_lastError ?? 'the tool daemon did not start'}.',
          errorCode: 'runtime_unavailable',
        );
      }
      try {
        final result = await client
            .callTool(call.name, Map<String, dynamic>.from(call.arguments))
            .timeout(requestTimeout);
        final normalized = normalizeMcpToolResult(
          result,
          toolName: call.name,
          maxLength: maxOutputChars,
        );
        return AgentToolResult(
          callId: call.id,
          content: normalized.content,
          // Propagates the MCP `isError` flag *and* daemon `ok: false`
          // envelopes, so a refused action never reads as a success.
          isError: isMcpToolResultError(result),
          images: normalized.images,
        );
      } on TimeoutException {
        _lastError =
            'tools/call timed out after ${requestTimeout.inSeconds}s: '
            '${call.name}';
        // The reply may still arrive on a poisoned transport later; drop it so
        // a stale response can never be matched to a future request.
        _dropClient();
        if (attempt < retries) continue;
        return AgentToolResult.error(
          callId: call.id,
          message:
              'Tool ${call.name} timed out after ${requestTimeout.inSeconds}s.',
          errorCode: 'timeout',
        );
      } on mcp.McpError catch (error) {
        _lastError = 'tools/call failed: ${_briefError(error)}';
        _dropClient();
        if (attempt < retries) continue;
        return AgentToolResult.error(
          callId: call.id,
          message: 'Tool ${call.name} failed: ${_briefError(error)}',
          errorCode: 'rpc_error',
        );
      } catch (error) {
        _lastError = 'tools/call failed: ${_briefError(error)}';
        _dropClient();
        if (attempt < retries) continue;
        return AgentToolResult.error(
          callId: call.id,
          message: 'Tool ${call.name} failed: ${_briefError(error)}',
          errorCode: 'tool_failed',
        );
      }
    }
    return AgentToolResult.error(
      callId: call.id,
      message: 'Tool ${call.name} failed after retrying a read-only call.',
      errorCode: 'tool_failed',
    );
  }

  /// Drops the live client without touching [cachedSpecs]; the next call
  /// reconnects. Used after a timeout or transport-level error so a poisoned
  /// transport is never reused.
  void _dropClient() {
    final client = _client;
    _client = null;
    if (client != null) {
      try {
        client.dispose();
      } catch (_) {
        // Best-effort teardown; a dead transport must not throw into callers.
      }
    }
  }

  /// Resolves the launch configuration (script + interpreter) for this machine.
  ///
  /// Throws [AgentToolRuntimeException] with an actionable message when the
  /// daemon script cannot be found.
  McpServerLaunchConfig resolveLaunchConfig() {
    final script = findGeraldMcpServerScript(override: serverScriptOverride);
    if (script == null) {
      throw const AgentToolRuntimeException(
        'Gerald tool daemon not found (looked for tools/gerald_mcp_server.py '
        'and data/tools/gerald_mcp_server.py). See tools/README.md.',
      );
    }
    final python = resolvePythonExecutable(
      override: pythonExecutableOverride,
      scriptPath: script,
    );
    final workingDirectory = _directoryOf(script) ?? '.';
    return McpServerLaunchConfig(
      pythonExecutable: python,
      scriptPath: script,
      workingDirectory: workingDirectory,
    );
  }

  Future<McpClientHandle?> _ensureClient() {
    if (_disposed) return Future.value(null);
    final existing = _client;
    if (existing != null) return Future.value(existing);
    return _connecting ??= _connect()
        .timeout(
          connectTimeout,
          onTimeout: () {
            _lastError = 'timed out starting the tool daemon';
            return null;
          },
        )
        .whenComplete(() => _connecting = null);
  }

  Future<McpClientHandle?> _connect() async {
    McpServerLaunchConfig launch;
    try {
      launch = resolveLaunchConfig();
    } on AgentToolRuntimeException catch (error) {
      _lastError = error.message;
      return null;
    }
    final allowedRoots = allowedRootsOverride ?? resolveAllowedRoots();
    final environment = buildDaemonEnvironment(
      allowedRoots: allowedRoots,
      extra: extraEnvironment,
    );
    final config = mcp.McpClientConfig(
      name: clientName,
      version: clientVersion,
      // The Python FastMCP daemon speaks the `initialize` handshake; pinning
      // the legacy era skips the modern `server/discover` probe.
      era: mcp.ProtocolEra.legacy,
      requestTimeout: requestTimeout,
      maxRetries: maxRetries,
      retryDelay: retryDelay,
    );
    try {
      final client = await _clientFactory(
        launch: launch,
        config: config,
        environment: environment,
      );
      if (_disposed) {
        try {
          client.dispose();
        } catch (_) {
          // Shutting down: never throw from a late connect.
        }
        return null;
      }
      _client = client;
      _lastError = null;
      return client;
    } catch (error) {
      _lastError =
          'failed to start ${launch.pythonExecutable}: ${_briefError(error)}';
      return null;
    }
  }

  /// Default factory: launches the Python daemon over stdio.
  static Future<McpClientHandle> _connectStdioClient({
    required McpServerLaunchConfig launch,
    required mcp.McpClientConfig config,
    required Map<String, String> environment,
  }) async {
    final result = await mcp.McpClient.createAndConnect(
      config: config,
      transportConfig: mcp.TransportConfig.stdio(
        command: launch.pythonExecutable,
        arguments: ['-u', launch.scriptPath],
        workingDirectory: launch.workingDirectory,
        environment: environment,
      ),
    );
    final client = result.successOrNull;
    if (client == null) {
      throw StateError(
        _briefError(result.failureOrNull ?? 'unknown error'),
      );
    }
    return _StdioMcpClientHandle(client);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _specs = null;
    // `dispose` disconnects the transport, which closes the child's stdin and
    // escalates to terminate/kill — no leaked python.exe.
    _dropClient();
    await _connecting?.catchError((_) => null);
  }

  static String _briefError(Object error) {
    final text = '$error'.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return 'unknown error';
    return text.length <= 240 ? text : '${text.substring(0, 240)}…';
  }
}
