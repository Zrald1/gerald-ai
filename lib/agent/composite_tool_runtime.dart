import 'dart:async';
import 'dart:convert';

import 'subagent/local_agent_tools.dart';
import 'subagent/subagent_manager.dart';
import 'subagent/subagent_models.dart';
import 'tool_models.dart';
import 'tool_policy.dart';
import 'tool_runtime.dart';
import 'tool_schema_validator.dart';

/// The [AgentToolRuntime] Gerald's own agent loop talks to.
///
/// It merges two surfaces behind one boundary:
///  * the Python MCP daemon (`mcp`) — the canonical 90 computer tools;
///  * the four **Dart-local** delegation tools ([kLocalAgentToolSpecs]),
///    answered by [SubAgentManager] without ever touching the daemon.
///
/// Two invariants matter:
///  1. [listTools] never throws. A dead daemon degrades to the local tools
///     only, so delegation still works (`tool_runtime.dart:11-14` contract).
///  2. Every non-local call goes through **one** async mutex. `McpToolRuntime`
///     holds a single `mcp.Client`, and a timed-out call drops that client for
///     everybody (`_dropClient()`), so concurrent worker calls must never be
///     in flight at the same time. Provider turns (the slow part) still run in
///     parallel — only tool *dispatch* is serialized.
class CompositeToolRuntime implements AgentToolRuntime {
  CompositeToolRuntime({required this.mcp, required this.manager});

  /// The MCP-backed runtime for every non-delegation tool.
  final AgentToolRuntime mcp;

  /// Owner of the worker sub-agents that answer the delegation tools.
  final SubAgentManager manager;

  static const ToolSchemaValidator _validator = ToolSchemaValidator();

  /// Tail of the async mutex chain. Each new non-local call awaits the current
  /// tail, then replaces it with its own completion future.
  Future<void> _mcpTail = Future<void>.value();

  bool _disposed = false;

  /// Whether the runtime has been shut down.
  bool get isDisposed => _disposed;

  // ---------------------------------------------------------------------
  // listTools
  // ---------------------------------------------------------------------

  /// MCP tool specs ∪ the local delegation specs.
  ///
  /// Local specs come last and win on a name collision: a daemon that somehow
  /// advertises `delegate_start` must never shadow the real handler.
  @override
  Future<List<AgentToolSpec>> listTools() async {
    if (_disposed) return List<AgentToolSpec>.unmodifiable(kLocalAgentToolSpecs);
    List<AgentToolSpec> remote;
    try {
      remote = await mcp.listTools();
    } catch (_) {
      // The contract says listTools never throws for an unavailable backend;
      // if a runtime somehow does, degrade to local-only rather than failing
      // Gerald's whole tool list.
      remote = const <AgentToolSpec>[];
    }
    final localNames = {for (final spec in kLocalAgentToolSpecs) spec.name};
    final merged = <AgentToolSpec>[
      for (final spec in remote)
        if (!localNames.contains(spec.name)) spec,
      ...kLocalAgentToolSpecs,
    ];
    return List<AgentToolSpec>.unmodifiable(merged);
  }

  // ---------------------------------------------------------------------
  // callTool
  // ---------------------------------------------------------------------

  /// Routes one call: local delegation names to [manager], everything else to
  /// [mcp] behind the mutex. Never throws — failures are error results.
  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    if (_disposed) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'Tool runtime is shut down.',
      );
    }
    final name = call.name.trim();
    if (kLocalAgentToolNames.contains(name)) {
      return _callLocal(call, name);
    }
    return _callSerialized(call);
  }

  /// Dispatches one non-local call through the async mutex.
  ///
  /// The mutex is a plain future chain: the next caller awaits the previous
  /// call's completion (success or failure), so at most one MCP call is ever
  /// in flight. A worker timeout's `_dropClient()` therefore cannot tear down
  /// the transport under another call that is already running.
  Future<AgentToolResult> _callSerialized(AgentToolCall call) async {
    final previous = _mcpTail;
    final gate = Completer<void>();
    _mcpTail = gate.future;
    try {
      await previous;
      try {
        return await mcp.callTool(call);
      } catch (error) {
        // McpToolRuntime converts every failure itself; this is belt and
        // braces so a fake or a future runtime can never throw into the loop.
        return AgentToolResult.error(
          callId: call.id,
          message: 'Tool ${call.name} failed: $error',
          errorCode: 'tool_failed',
        );
      }
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  }

  // ---------------------------------------------------------------------
  // local delegation tools
  // ---------------------------------------------------------------------

  Future<AgentToolResult> _callLocal(AgentToolCall call, String name) async {
    if (call.hasParseError) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'Invalid arguments for $name: ${call.parseError}',
        errorCode: 'invalid_arguments',
      );
    }
    final validation = _validator.validateCall(
      call: call,
      specs: kLocalAgentToolSpecs,
    );
    if (!validation.isValid) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'Invalid call to $name: ${validation.message}',
        errorCode: 'invalid_arguments',
      );
    }
    try {
      final payload = switch (name) {
        'delegate_start' => await _delegateStart(call.arguments),
        'delegate_status' => _delegateStatus(call.arguments),
        'delegate_collect' => await _delegateCollect(call.arguments),
        'delegate_cancel' => _delegateCancel(call.arguments),
        _ => throw StateError('unhandled local tool $name'),
      };
      return AgentToolResult.success(
        callId: call.id,
        content: jsonEncode(payload),
      );
    } on SubAgentException catch (error) {
      return AgentToolResult.error(
        callId: call.id,
        message: error.message,
        errorCode: error.code,
      );
    } catch (error) {
      return AgentToolResult.error(
        callId: call.id,
        message: '$name failed: $error',
        errorCode: 'delegate_failed',
      );
    }
  }

  /// `delegate_start`: spawns one worker per task and answers immediately.
  ///
  /// `tool_scope` is filtered here, before it reaches the manager: approval
  /// gated tools, names that are not real tools at all, and the delegation
  /// tools themselves are stripped and reported back in `stripped_tools` so
  /// Gerald can tell the user what the helpers may not do.
  Future<Map<String, Object?>> _delegateStart(
    Map<String, Object?> arguments,
  ) async {
    final tasks = <SubAgentTask>[];
    final rawTasks = arguments['tasks'];
    if (rawTasks is List) {
      for (final entry in rawTasks) {
        if (entry is! Map) continue;
        final task = '${entry['task'] ?? ''}'.trim();
        if (task.isEmpty) continue;
        final label = entry['label'];
        tasks.add(
          SubAgentTask(
            task: task,
            label: label is String && label.trim().isNotEmpty
                ? label.trim()
                : null,
          ),
        );
      }
    }
    if (tasks.isEmpty) {
      throw const SubAgentException(
        'invalid_arguments',
        'delegate_start needs at least one task with a non-empty "task".',
      );
    }

    final rawScope = arguments['tool_scope'];
    final requested = <String>[
      if (rawScope is List)
        for (final entry in rawScope)
          if (entry is String && entry.trim().isNotEmpty) entry.trim(),
    ];
    final stripped = <String>[];
    final scope = <String>[];
    for (final name in requested) {
      if (isLocalAgentToolName(name)) {
        // No recursive delegation in v1.
        stripped.add(name);
        continue;
      }
      if (!isCanonicalToolName(name)) {
        stripped.add(name);
        continue;
      }
      if (toolNeedsApproval(name)) {
        // A worker can never surface an approval card: fail closed.
        stripped.add(name);
        continue;
      }
      scope.add(name);
    }

    final rawParallel = arguments['max_parallel'];
    final maxParallel = rawParallel is num ? rawParallel.toInt() : null;
    final context = arguments['context'];

    final entries = await manager.start(
      tasks: tasks,
      context: context is String ? context : null,
      toolScope: scope.isEmpty ? null : scope,
      maxParallel: maxParallel,
    );
    final config = manager.providerConfig();
    return {
      'ok': true,
      'spawned': [
        for (final entry in entries)
          {'id': entry.id, 'status': entry.status.wireName},
      ],
      'worker_count': entries.length,
      if (stripped.isNotEmpty) 'stripped_tools': stripped,
      'using_fallback_credentials': config.usingFallbackCredentials,
      'provider_model': config.model,
      'hint':
          'Helpers run in the background. Use delegate_status for progress and '
          'delegate_collect for their results.',
    };
  }

  /// `delegate_status`: bounded per-worker progress, never results.
  Map<String, Object?> _delegateStatus(Map<String, Object?> arguments) {
    final ids = _idsArgument(arguments);
    final snapshots = manager.status(ids: ids);
    return {
      'ok': true,
      'workers': [for (final snapshot in snapshots.values) snapshot.toJson()],
      'running': manager.runningCount,
      'queued': manager.queuedCount,
    };
  }

  /// `delegate_collect`: result-or-error per worker, never fabricated.
  Future<Map<String, Object?>> _delegateCollect(
    Map<String, Object?> arguments,
  ) async {
    final ids = _idsArgument(arguments);
    final rawWait = arguments['wait_seconds'];
    final waitSeconds = rawWait is num ? rawWait.toInt() : 0;
    final clearCompleted = arguments['clear_completed'];
    final results = await manager.collect(
      ids: ids,
      wait: Duration(seconds: waitSeconds < 0 ? 0 : waitSeconds),
      clearCompleted: clearCompleted is bool ? clearCompleted : true,
    );
    return {
      'ok': true,
      'results': [for (final result in results) result.toJson()],
    };
  }

  /// `delegate_cancel`: cancels the named workers, or every helper.
  Map<String, Object?> _delegateCancel(Map<String, Object?> arguments) {
    final ids = _idsArgument(arguments);
    final cancelled = <String>[
      for (final entry in manager.status(ids: ids).entries)
        if (!entry.value.status.isTerminal) entry.key,
    ];
    manager.cancel(ids: ids);
    return {'ok': true, 'cancelled': cancelled};
  }

  static List<String>? _idsArgument(Map<String, Object?> arguments) {
    final raw = arguments['ids'];
    if (raw is! List) return null;
    final ids = <String>[
      for (final entry in raw)
        if (entry is String && entry.trim().isNotEmpty) entry.trim(),
    ];
    return ids.isEmpty ? null : ids;
  }

  // ---------------------------------------------------------------------
  // dispose
  // ---------------------------------------------------------------------

  /// Releases the MCP runtime. The [manager] is owned by whoever built it
  /// (`app.dart`), so it is deliberately not disposed here.
  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    try {
      await mcp.dispose();
    } catch (_) {
      // A dead transport must not throw into app teardown.
    }
  }
}
