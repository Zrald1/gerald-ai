import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../voice/meta_model_client.dart';
import 'llm_provider_adapter.dart';
import 'tool_approval_coordinator.dart';
import 'tool_models.dart';
import 'tool_runtime.dart';
import 'tool_schema_validator.dart';
import 'tool_visual_cue.dart';

/// Result returned to the voice controller after one agent turn.
class AgentToolLoopResult {
  const AgentToolLoopResult({
    required this.text,
    required this.toolRounds,
    this.truncatedByRoundLimit = false,
    this.timedOut = false,
    this.toolTrace = const [],
  });

  final String text;
  final int toolRounds;
  final bool truncatedByRoundLimit;

  /// True when every provider attempt for one turn failed with a timeout and
  /// [text] is the honest partial summary instead of a model answer.
  final bool timedOut;

  /// Content-free trace of the tool calls made during this turn: tool name,
  /// ok flag and an optional short error code. Never arguments or results.
  final List<ToolTraceEntry> toolTrace;
}

/// Provider-neutral agent loop.
///
/// The loop is **unbounded by default**: it keeps taking tool steps until the
/// model answers without requesting another tool, the user cancels
/// ([cancel]) or the provider fails. That is a deliberate choice — long
/// multi-step work (paging through hundreds of images, chained file edits)
/// must not be cut off mid-way — and it comes with an honest trade-off: a
/// model stuck in a tool loop can spend tokens and time until the user
/// cancels. A caller that wants a hard ceiling can pass [maxToolRounds].
class AgentToolLoop extends ChangeNotifier {
  AgentToolLoop({
    required this.runtime,
    required this.provider,
    required this.approvalCoordinator,
    this.maxToolRounds,
    this.maxToolResultChars = 60000,
    this.providerMaxAttempts = 2,
    this.providerRetryDelay = const Duration(seconds: 1),
    Future<void> Function(Duration)? sleep,
  }) : _sleep = sleep ?? ((duration) => Future<void>.delayed(duration));

  final AgentToolRuntime runtime;
  final LlmProviderAdapter provider;
  final ToolApprovalCoordinator approvalCoordinator;

  /// Optional ceiling on tool rounds per turn.
  ///
  /// `null` (the default) means unbounded; a value `<= 0` is treated the same
  /// as `null`. A positive value stops the turn after that many completed
  /// rounds and reports the cap honestly to the model and the user.
  final int? maxToolRounds;
  final int maxToolResultChars;

  /// Total attempts (first try + retries) for one provider turn. Only the
  /// provider request is retried; completed tool calls are never re-run.
  final int providerMaxAttempts;

  /// Delay between provider attempts.
  final Duration providerRetryDelay;

  final Future<void> Function(Duration) _sleep;

  final ValueNotifier<String> toolActivityNotifier = ValueNotifier<String>('');
  String _toolActivity = '';
  int _runToken = 0;

  /// Pointer gesture the 3D cursor should be showing right now.
  ///
  /// Emitted **after** argument validation and approval and immediately before
  /// `runtime.callTool`, then cleared as soon as the call returns, throws or is
  /// cancelled. That ordering is what makes the cursor honest: it appears only
  /// while a pointer tool is really executing, never while the model is still
  /// thinking or while a high-risk call is waiting on the user.
  final ValueNotifier<ToolVisualCue?> toolVisualCueNotifier =
      ValueNotifier<ToolVisualCue?>(null);
  int _cueSequence = 0;

  /// How long the post-call browser landing marker stays visible.
  static const Duration landingCueDuration = Duration(milliseconds: 450);

  Timer? _landingTimer;

  /// The browser pointer tools whose results may carry a bounded screen point
  /// for a short post-call landing cue.
  static const Set<String> _landingEligibleTools = {
    'browser_click',
    'browser_scroll',
    'browser_type_text',
  };

  /// Most images that may travel in ONE synthetic provider message.
  ///
  /// The vision API accepts roughly 50 images per request and the payload is
  /// bounded too, so images are batched defensively: a tool result carrying
  /// hundreds of images is drained eight at a time across provider turns. The
  /// remainder is queued, never dropped — the queue is what makes an unlimited
  /// number of images possible without any single oversized request.
  static const int kMaxImagesPerProviderMessage = 8;

  /// How often a long run announces itself so the user can see progress.
  static const int toolRoundHeartbeat = 50;

  /// Tools whose successful call changes the daemon's tool surface, so the
  /// spec list must be re-read before the next provider turn.
  static const Set<String> _toolSurfaceMutatingTools = {
    'toolforge_create',
    'toolforge_remove',
  };

  String get toolActivity => _toolActivity;

  Future<AgentToolLoopResult> run({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    bool includeTools = true,
  }) async {
    final token = ++_runToken;
    var toolRounds = 0;
    final trace = <ToolTraceEntry>[];
    final working = List<VoiceChatMessage>.from(messages);
    _setActivity('', forceNotify: true);

    // Images returned by tool calls, waiting to be handed to the model in
    // batches of at most [kMaxImagesPerProviderMessage]. Drained before every
    // provider turn, so a large result never has to fit in one request and a
    // leftover batch is delivered even when the model asks for no new tool.
    final pendingImages = <_PendingImages>[];
    var imagesQueued = 0;
    var imageBatchesSent = 0;

    List<AgentToolSpec> specs = const [];
    if (includeTools) {
      try {
        specs = await runtime.listTools();
      } catch (error) {
        _setActivity('Local tools unavailable: ${_safeError(error)}');
        // Still allow a normal model answer if the tool daemon is missing.
      }
    }
    final specsByName = {for (final spec in specs) spec.name: spec};

    while (true) {
      if (!_isCurrent(token)) {
        return const AgentToolLoopResult(text: '', toolRounds: 0);
      }
      if (pendingImages.isNotEmpty) {
        working.add(
          _nextImageMessage(
            pendingImages,
            imagesQueued: imagesQueued,
            imageBatchesSent: imageBatchesSent,
          ),
        );
        imageBatchesSent += 1;
      }
      _setActivity(
        toolRounds == 0 ? 'Thinking…' : 'Thinking after tool results…',
      );

      final attempt = await _completeTurnWithRetry(
        token: token,
        apiKey: apiKey,
        model: model,
        reasoningEffort: reasoningEffort,
        messages: working,
        tools: specs,
      );
      if (attempt.kind == _TurnAttemptKind.cancelled) {
        return AgentToolLoopResult(
          text: '',
          toolRounds: toolRounds,
          toolTrace: List.unmodifiable(trace),
        );
      }
      if (attempt.kind == _TurnAttemptKind.failed) {
        // A deterministic provider failure (bad key, refusal, malformed
        // response) is not retryable: surface it as a real error.
        throw attempt.error!;
      }
      if (attempt.kind == _TurnAttemptKind.exhausted) {
        if (!_isCurrent(token)) {
          return AgentToolLoopResult(
            text: '',
            toolRounds: toolRounds,
            toolTrace: List.unmodifiable(trace),
          );
        }
        // Tool steps already completed stay in the transcript; only the
        // summarising provider call failed. Say so honestly instead of
        // throwing a raw timeout into the voice UI.
        final fallback = _timeoutFallback(toolRounds);
        _setActivity(fallback);
        return AgentToolLoopResult(
          text: fallback,
          toolRounds: toolRounds,
          timedOut: true,
          toolTrace: List.unmodifiable(trace),
        );
      }
      final turn = attempt.turn!;
      if (!_isCurrent(token)) {
        return AgentToolLoopResult(
          text: turn.content,
          toolRounds: toolRounds,
          toolTrace: List.unmodifiable(trace),
        );
      }

      if (!turn.hasToolCalls) {
        if (pendingImages.isNotEmpty) {
          // Images are still waiting to be delivered: keep the turn going so
          // the model actually sees them instead of answering blind.
          working.add(turn.assistantMessage);
          continue;
        }
        final text = turn.content.trim();
        final finalText = text.isEmpty
            ? 'I could not produce a final answer.'
            : text;
        _setActivity('', forceNotify: true);
        return AgentToolLoopResult(
          text: finalText,
          toolRounds: toolRounds,
          toolTrace: List.unmodifiable(trace),
        );
      }

      working.add(turn.assistantMessage);

      final cap = maxToolRounds;
      if (cap != null && cap > 0 && toolRounds >= cap) {
        final capMessage =
            'Stopped after $cap tool rounds to avoid an unbounded loop.';
        for (final call in turn.toolCalls) {
          working.add(
            VoiceChatMessage(
              role: 'tool',
              content: capMessage,
              toolCallId: call.id,
              name: call.name,
            ),
          );
        }
        _setActivity(capMessage);
        return AgentToolLoopResult(
          text: turn.content.trim().isEmpty ? capMessage : turn.content.trim(),
          toolRounds: toolRounds,
          truncatedByRoundLimit: true,
          toolTrace: List.unmodifiable(trace),
        );
      }

      toolRounds += 1;
      final results = <VoiceChatMessage>[];
      var toolSurfaceChanged = false;
      for (final call in turn.toolCalls) {
        if (!_isCurrent(token)) {
          return AgentToolLoopResult(
            text: turn.content,
            toolRounds: toolRounds,
            toolTrace: List.unmodifiable(trace),
          );
        }
        final result = await _executeCall(call, specsByName);
        trace.add(
          ToolTraceEntry(
            name: call.name,
            ok: !result.isError,
            errorCode: result.isError
                ? (result.errorCode ?? 'error')
                : null,
          ),
        );
        results.add(
          VoiceChatMessage(
            role: 'tool',
            content: _boundResult(result.content, result.isError),
            toolCallId: call.id,
            name: call.name,
          ),
        );
        if (result.images.isNotEmpty) {
          pendingImages.add(
            _PendingImages(
              toolName: call.name,
              labels: [for (final image in result.images) image.label],
              dataUrls: [for (final image in result.images) image.dataUrl],
            ),
          );
          imagesQueued += result.images.length;
        }
        if (_mutatesToolSurface(call.name, result)) {
          toolSurfaceChanged = true;
        }
      }
      working.addAll(results);

      if (toolSurfaceChanged) {
        // A tool Gerald just created (or removed) must be callable in this
        // same run, so re-read the daemon's tool list before the next turn.
        // A failed re-list is not fatal: the transcript already moved on.
        try {
          final refreshed = await runtime.listTools();
          specs = refreshed;
          specsByName
            ..clear()
            ..addAll({for (final spec in refreshed) spec.name: spec});
        } catch (error) {
          debugPrint(
            'AgentToolLoop: tool list refresh after a toolforge change '
            'failed: ${_safeError(error)}',
          );
        }
      }

      if (toolRounds % toolRoundHeartbeat == 0) {
        // Long runs are unbounded by design, so they must stay observable.
        _setActivity('Working… ($toolRounds tool calls)');
        debugPrint('AgentToolLoop: $toolRounds tool rounds completed');
      }
    }
  }

  /// Whether [result] changed the daemon's tool surface and therefore needs a
  /// fresh `listTools()` before the next provider turn.
  ///
  /// Only a successful `toolforge_create`/`toolforge_remove` counts: a refusal
  /// (`ok: false`, or an error result) leaves the tool list exactly as it was.
  static bool _mutatesToolSurface(String toolName, AgentToolResult result) {
    if (result.isError) return false;
    if (!_toolSurfaceMutatingTools.contains(toolName.trim())) return false;
    return _textReportsOk(result.content);
  }

  /// Whether the daemon's JSON envelope in [content] says `"ok": true`.
  static bool _textReportsOk(String content) {
    final trimmed = content.trim();
    if (!trimmed.startsWith('{')) return false;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final ok = decoded['ok'];
        return ok is bool && ok;
      }
    } on FormatException {
      return false;
    }
    return false;
  }

  /// Builds the synthetic user message carrying the next batch of images.
  ///
  /// Images must be sent on a `user`-role message (the vision API rejects
  /// them anywhere else), so each batch becomes one `user` message with a text
  /// part naming the tool and the batch, followed by the `image_url` parts.
  /// [imagesQueued] is how many images this run has queued so far and
  /// [imageBatchesSent] how many batches were already delivered, which is what
  /// makes "batch k of m" honest across a queue that keeps growing.
  VoiceChatMessage _nextImageMessage(
    List<_PendingImages> pending, {
    required int imagesQueued,
    required int imageBatchesSent,
  }) {
    // The batch cap applies to the WHOLE queue, not to the first entry: the
    // entries are just arrival bookkeeping, so a message carries up to
    // [kMaxImagesPerProviderMessage] images no matter how many tool results
    // contributed them.
    final available = pending.fold<int>(
      0,
      (sum, entry) => sum + entry.dataUrls.length,
    );
    final batchSize = available <= kMaxImagesPerProviderMessage
        ? available
        : kMaxImagesPerProviderMessage;
    final toolNames = <String>{};
    final labels = <String>[];
    final urls = <String>[];
    var remaining = batchSize;
    while (remaining > 0 && pending.isNotEmpty) {
      final entry = pending.first;
      final take = entry.dataUrls.length <= remaining
          ? entry.dataUrls.length
          : remaining;
      toolNames.add(entry.toolName);
      labels.addAll(entry.labels.take(take));
      urls.addAll(entry.dataUrls.take(take));
      remaining -= take;
      _consumeImages(pending, take);
    }
    final batchNumber = imageBatchesSent + 1;
    final totalBatches = _batchCount(imagesQueued);
    final header =
        '${toolNames.join(' + ')} returned $imagesQueued image(s) — '
        'batch $batchNumber of $totalBatches '
        '(${urls.length} in this message): ${labels.join(', ')}';
    final parts = <Map<String, Object?>>[
      {'type': 'text', 'text': header},
      for (final url in urls)
        {
          'type': 'image_url',
          'image_url': {'url': url},
        },
    ];
    return VoiceChatMessage(
      role: 'user',
      content: header,
      contentParts: parts,
    );
  }

  static int _batchCount(int imageCount) =>
      (imageCount + kMaxImagesPerProviderMessage - 1) ~/
      kMaxImagesPerProviderMessage;

  /// Removes [take] images off the front of the queue, dropping an entry once
  /// it is fully drained.
  ///
  /// [pending] is mutated in place, so leftovers are kept for the next turn.
  void _consumeImages(List<_PendingImages> pending, int take) {
    var left = take;
    while (left > 0 && pending.isNotEmpty) {
      final entry = pending.first;
      if (entry.dataUrls.length <= left) {
        left -= entry.dataUrls.length;
        pending.removeAt(0);
        continue;
      }
      entry.labels.removeRange(0, left);
      entry.dataUrls.removeRange(0, left);
      left = 0;
    }
  }

  /// Runs one provider turn with bounded, cancellation-aware retries.
  ///
  /// Only the provider request is repeated; the tool transcript passed in
  /// [messages] is the checkpoint, so a retry can never re-execute a tool
  /// call whose result is already appended. Returns null when all attempts
  /// failed or the run was cancelled while waiting.
  Future<_TurnAttempt> _completeTurnWithRetry({
    required int token,
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    final attempts = providerMaxAttempts < 1 ? 1 : providerMaxAttempts;
    Object? lastError;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      if (!_isCurrent(token)) return const _TurnAttempt.cancelled();
      try {
        final turn = await provider.completeTurn(
          apiKey: apiKey,
          model: model,
          reasoningEffort: reasoningEffort,
          messages: messages,
          tools: tools,
        );
        return _TurnAttempt.success(turn);
      } catch (error) {
        if (!_isCurrent(token)) return const _TurnAttempt.cancelled();
        lastError = error;
        if (!_isRetryableProviderError(error)) {
          debugPrint(
            'AgentToolLoop: provider turn failed with a non-retryable '
            '${_errorCode(error)}: ${_safeError(error)}',
          );
          return _TurnAttempt.failed(error);
        }
        if (attempt >= attempts) break;
        debugPrint(
          'AgentToolLoop: retrying provider turn after '
          '${_errorCode(error)} on attempt $attempt/$attempts',
        );
        _setActivity('Retrying after provider timeout…');
        await _sleep(providerRetryDelay);
        if (!_isCurrent(token)) return const _TurnAttempt.cancelled();
      }
    }
    debugPrint(
      'AgentToolLoop: provider turn exhausted $attempts attempts: '
      '${_safeError(lastError ?? 'unknown error')}',
    );
    return _TurnAttempt.exhausted(lastError);
  }

  static bool _isRetryableProviderError(Object error) {
    if (error is TimeoutException) return true;
    if (error is MetaModelException) return error.retryable;
    // Every non-Meta provider adapter raises this shared shape.
    if (error is ProviderTurnException) return error.retryable;
    // Socket/network failures surface as io errors through http.
    final text = error.runtimeType.toString();
    return text.contains('SocketException') ||
        text.contains('HttpException') ||
        text.contains('ClientException');
  }

  static String _errorCode(Object error) {
    if (error is TimeoutException) return 'timeout';
    if (error is MetaModelException) {
      if (error.timedOut) return 'timeout';
      if (error.statusCode != null) return 'http_${error.statusCode}';
      if (error.retryable) return 'connection';
      return 'provider_error';
    }
    if (error is ProviderTurnException) {
      if (error.timedOut) return 'timeout';
      if (error.statusCode != null) return 'http_${error.statusCode}';
      if (error.retryable) return 'connection';
      return 'provider_error';
    }
    return 'provider_error';
  }

  static String _timeoutFallback(int toolRounds) {
    if (toolRounds > 0) {
      return 'The tool step completed, but Gerald timed out while '
          'summarizing it. Please ask again for the summary.';
    }
    return 'Gerald timed out while waiting for the model response. '
        'Please ask again.';
  }

  Future<AgentToolResult> _executeCall(
    MetaToolCall call,
    Map<String, AgentToolSpec> specsByName,
  ) async {
    if (!call.hasValidArguments) {
      return _errorResult(
        call,
        call.parseError ?? 'Malformed tool arguments.',
        errorCode: 'invalid_arguments',
      );
    }
    if (call.name.trim().isEmpty) {
      return _errorResult(
        call,
        'Tool call had no function name.',
        errorCode: 'invalid_arguments',
      );
    }
    final spec = specsByName[call.name];
    if (spec == null) {
      return _errorResult(
        call,
        'Unknown local tool: ${call.name}',
        errorCode: 'unknown_tool',
      );
    }

    final args = call.arguments ?? const <String, Object?>{};
    final agentCall = AgentToolCall(
      id: call.id,
      name: call.name,
      argumentsJson: call.argumentsJson,
      arguments: args,
      parseError: call.parseError,
    );
    final validation = const ToolSchemaValidator().validateCall(
      call: agentCall,
      specs: specsByName.values.toList(growable: false),
    );
    if (!validation.isValid) {
      return _errorResult(
        call,
        'Invalid tool arguments: ${validation.message}',
        errorCode: 'invalid_arguments',
      );
    }

    if (spec.risk == ToolRisk.highRisk) {
      // ToolApprovalRequest.forCall applies the WS2 redaction helpers, so no
      // secret-looking argument can reach the approval card.
      final approval = ToolApprovalRequest.forCall(
        call: agentCall,
        risk: spec.risk,
        summary: 'Approval required to run ${call.name}.',
      );
      final approved = await _requestApproval(approval);
      if (!approved) {
        return _errorResult(call, 'Denied by user.', errorCode: 'denied');
      }
    }

    _setActivity('Running ${call.name}…');
    // The pointer cue starts exactly here: validation passed, any approval is
    // already granted, and the very next thing that happens is the real call.
    final sequence = ++_cueSequence;
    final cue = buildToolVisualCue(
      toolName: call.name,
      arguments: args,
      sequence: sequence,
    );
    if (cue != null) {
      // A new call supersedes any landing marker still on screen.
      _clearLandingCue();
      toolVisualCueNotifier.value = cue;
    }
    AgentToolResult? callResult;
    try {
      callResult = await runtime.callTool(agentCall);
      return callResult;
    } on TimeoutException {
      return _errorResult(
        call,
        'Tool ${call.name} timed out.',
        errorCode: 'timeout',
      );
    } catch (error) {
      return _errorResult(
        call,
        'Tool execution failed: ${_safeError(error)}',
        errorCode: 'exception',
      );
    } finally {
      // The gesture ends with the call — including on timeout, error or
      // cancellation — so the cursor can never outlive the work it depicts.
      if (cue != null &&
          !_disposed &&
          toolVisualCueNotifier.value?.sequence == sequence) {
        toolVisualCueNotifier.value = null;
      }
      // A browser pointer tool that reported where it really landed gets a
      // short post-call landing cue at that bounded screen point. Nothing
      // else from the result is read, and the cue clears on timer, cancel or
      // dispose.
      final landed = _landingPointFor(call.name, callResult);
      if (landed != null) _emitLandingCue(call.name, landed, sequence);
    }
  }

  /// Bounded screen point from a successful browser pointer result, or null.
  CueScreenPoint? _landingPointFor(String toolName, AgentToolResult? result) {
    final canonical = toolName.trim();
    if (result == null || result.isError) return null;
    if (!_landingEligibleTools.contains(canonical)) return null;
    if (result.screenPoints.isNotEmpty) return result.screenPoints.first;
    return extractCueScreenPoint(result.content);
  }

  void _emitLandingCue(String toolName, CueScreenPoint point, int sequence) {
    if (_disposed) return;
    final landing = buildLandingCue(
      toolName: toolName,
      point: point,
      sequence: sequence,
    );
    if (landing == null) return;
    _landingTimer?.cancel();
    toolVisualCueNotifier.value = landing;
    _landingTimer = Timer(landingCueDuration, () {
      _landingTimer = null;
      if (_disposed) return;
      if (toolVisualCueNotifier.value?.sequence == sequence &&
          toolVisualCueNotifier.value?.onScreen == true) {
        toolVisualCueNotifier.value = null;
      }
    });
  }

  void _clearLandingCue() {
    _landingTimer?.cancel();
    _landingTimer = null;
  }

  Future<bool> _requestApproval(ToolApprovalRequest request) async {
    try {
      return await approvalCoordinator.requestApproval(request);
    } catch (_) {
      return false;
    }
  }

  AgentToolResult _errorResult(
    MetaToolCall call,
    String message, {
    String? errorCode,
  }) {
    _setActivity(message);
    return AgentToolResult(
      callId: call.id,
      content: message,
      isError: true,
      errorCode: errorCode,
    );
  }

  String _boundResult(String content, bool isError) {
    final text = content.trim().isEmpty
        ? (isError ? 'Tool returned an error.' : 'Tool returned no output.')
        : content.trim();
    if (text.length <= maxToolResultChars) return text;
    final cut = maxToolResultChars.clamp(0, text.length);
    return '${text.substring(0, cut)}\n…[tool output truncated]';
  }

  void _setActivity(String message, {bool forceNotify = false}) {
    final normalized = message.trim();
    if (!forceNotify && normalized == _toolActivity) return;
    _toolActivity = normalized;
    toolActivityNotifier.value = normalized;
  }

  bool _isCurrent(int token) => token == _runToken;

  static String _safeError(Object error) {
    final text = error.toString().replaceFirst('Bad state: ', '').trim();
    if (text.length <= 240) return text;
    return '${text.substring(0, 237)}…';
  }

  void cancel() {
    _runToken++;
    _clearLandingCue();
    _setActivity('', forceNotify: true);
    if (toolVisualCueNotifier.value != null) {
      toolVisualCueNotifier.value = null;
    }
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _clearLandingCue();
    toolVisualCueNotifier.value = null;
    toolActivityNotifier.dispose();
    toolVisualCueNotifier.dispose();
    super.dispose();
  }
}

/// Visible for tests: JSON-safe view of a tool trace.
List<Map<String, Object?>> toolTraceToJson(List<ToolTraceEntry> trace) =>
    [for (final entry in trace) entry.toJson()];

/// Visible for tests: compact one-line rendering used in diagnostics.
String toolTraceSummary(List<ToolTraceEntry> trace) =>
    jsonEncode(toolTraceToJson(trace));

enum _TurnAttemptKind { success, cancelled, failed, exhausted }

/// Images waiting to be handed to the model, in the order they arrived.
///
/// Kept as a mutable per-tool entry so a result with more than
/// [AgentToolLoop.kMaxImagesPerProviderMessage] images can be drained across
/// several provider turns without ever dropping the remainder.
class _PendingImages {
  _PendingImages({
    required this.toolName,
    required this.labels,
    required this.dataUrls,
  });

  final String toolName;
  final List<String> labels;
  final List<String> dataUrls;
}

/// Outcome of the bounded provider-turn attempt loop.
class _TurnAttempt {
  const _TurnAttempt._(this.kind, this.turn, this.error);

  const _TurnAttempt.success(ProviderTurnResult turn)
    : this._(_TurnAttemptKind.success, turn, null);

  const _TurnAttempt.cancelled() : this._(_TurnAttemptKind.cancelled, null, null);

  const _TurnAttempt.failed(Object error)
    : this._(_TurnAttemptKind.failed, null, error);

  const _TurnAttempt.exhausted(Object? error)
    : this._(_TurnAttemptKind.exhausted, null, error);

  final _TurnAttemptKind kind;
  final ProviderTurnResult? turn;
  final Object? error;
}
