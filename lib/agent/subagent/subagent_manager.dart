import 'dart:async';

import 'package:flutter/foundation.dart';

import '../llm_provider_adapter.dart';
import '../tool_policy.dart';
import '../tool_runtime.dart';
import 'subagent.dart';
import 'subagent_models.dart';
import 'subagent_provider_config.dart';
import 'subagent_tool_runtime.dart';

/// What [SubAgentManager.start] reports for one freshly queued worker.
class SubAgentStartEntry {
  const SubAgentStartEntry({required this.id, required this.status});

  final String id;
  final SubAgentStatus status;

  Map<String, Object?> toJson() => {'id': id, 'status': status.wireName};

  @override
  String toString() => 'SubAgentStartEntry($id, ${status.wireName})';
}

/// Orchestrates worker sub-agents: spawns them, tracks them, relays their
/// progress, cancels them and collects their results.
///
/// Gerald decides how many workers a task needs — the delegation tool schema
/// has no fixed limit. Two honest rails protect the machine instead:
///  * a per-call hard cap ([hardMaxWorkers], default 16) that is **refused out
///    loud** with the cap named, never silently truncated;
///  * [maxConcurrentWorkers] (default 4) for the run queue, so excess workers
///    wait their turn (FIFO).
///
/// Every worker runs its own future: one worker failing, timing out or being
/// cancelled never sinks its siblings.
class SubAgentManager extends ChangeNotifier {
  SubAgentManager({
    required this.baseRuntime,
    required this.workerProvider,
    required this.providerConfig,
    this.maxConcurrentWorkers = 4,
    this.hardMaxWorkers = 16,
    this.maxLiveWorkers = kDefaultMaxLiveWorkers,
    this.maxEvents = kDefaultMaxEvents,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// The shared runtime workers dispatch their permitted tool calls through.
  final AgentToolRuntime baseRuntime;

  /// The worker provider adapter: the same adapter class Gerald uses, pointed
  /// at the worker endpoint.
  final LlmProviderAdapter workerProvider;

  /// Reads the current worker provider configuration from settings.
  final SubAgentProviderConfig Function() providerConfig;

  /// How many workers may run at once; the rest wait in FIFO order.
  final int maxConcurrentWorkers;

  /// Hard cap on workers per [start] call. Exceeding it is refused honestly.
  final int hardMaxWorkers;

  /// Cap on *live* (non-terminal) workers across calls, so a loop of
  /// `delegate_start` calls cannot exhaust memory or sockets.
  final int maxLiveWorkers;

  /// How many progress events are retained for [drainEvents].
  final int maxEvents;

  final DateTime Function() _clock;

  static const int kDefaultMaxLiveWorkers = 24;
  static const int kDefaultMaxEvents = 200;

  final Map<String, _WorkerSlot> _slots = {};
  final List<SubAgentProgressEvent> _events = [];
  final List<Completer<void>> _queue = [];

  int _nextId = 0;
  int _running = 0;
  bool _disposed = false;

  /// Ids of every worker this manager knows about, in creation order.
  List<String> get ids => List.unmodifiable(_slots.keys);

  /// How many workers are running right now.
  int get runningCount => _running;

  /// How many workers are still waiting for a run slot.
  int get queuedCount =>
      _slots.values.where((slot) => !slot.started && !slot.terminal).length;

  /// Whether the manager has been disposed.
  bool get isDisposed => _disposed;

  // ---------------------------------------------------------------------
  // start
  // ---------------------------------------------------------------------

  /// Starts one worker per entry in [tasks] and returns immediately.
  ///
  /// Throws [SubAgentException] when the request cannot be honoured at all:
  /// no tasks, too many tasks, too many live workers, or no usable provider
  /// credentials. Nothing is ever silently dropped or truncated.
  Future<List<SubAgentStartEntry>> start({
    required List<SubAgentTask> tasks,
    String? context,
    Iterable<String>? toolScope,
    int? maxParallel,
  }) async {
    _ensureAlive('start');
    if (tasks.isEmpty) {
      throw const SubAgentException(
        'subagent_no_tasks',
        'delegate_start needs at least one task.',
      );
    }
    if (tasks.length > hardMaxWorkers) {
      throw SubAgentException(
        'too_many_workers',
        'Asked for ${tasks.length} workers but at most $hardMaxWorkers are '
        'allowed in one delegate_start call.',
      );
    }
    final live = _liveCount();
    if (live + tasks.length > maxLiveWorkers) {
      throw SubAgentException(
        'too_many_live_workers',
        '$live worker(s) are still live and at most $maxLiveWorkers may be '
        'live at once; ${tasks.length} more were requested. Collect or cancel '
        'finished workers first.',
      );
    }
    final provider = providerConfig();
    if (!provider.isUsable) {
      throw const SubAgentException(
        'subagent_provider_not_configured',
        'No usable provider credentials for the helper sub-agents. Set a '
        'sub-agent API key, or a main model API key to fall back to.',
      );
    }

    final scope = _normalizeScope(toolScope);
    final parallel = _effectiveParallel(maxParallel);
    final boundedContext = _boundContext(context);
    final accepted = <SubAgentStartEntry>[];

    for (final task in tasks) {
      final id = 'sa_${++_nextId}';
      final runtime = ScopedSubAgentRuntime(
        base: baseRuntime,
        allowlist: scope,
      );
      final agent = SubAgent(
        id: id,
        task: task,
        config: provider.toSubAgentConfig(),
        runtime: runtime,
        provider: workerProvider,
        context: boundedContext,
        clock: _clock,
        onProgress: _handleProgress,
      );
      final slot = _WorkerSlot(
        id: id,
        agent: agent,
        label: agent.label,
        enqueuedAt: _clock(),
      );
      _slots[id] = slot;
      _enqueue(slot, parallel);
      accepted.add(SubAgentStartEntry(id: id, status: slot.status));
    }
    _notify();
    return accepted;
  }

  // ---------------------------------------------------------------------
  // status
  // ---------------------------------------------------------------------

  /// Bounded snapshot per worker: status, step count, tool *names* only.
  ///
  /// [ids] null means every worker this manager knows about. An unknown id is
  /// reported as `failed` with `error_code: unknown_worker`.
  Map<String, SubAgentSnapshot> status({List<String>? ids}) {
    final now = _clock();
    final snapshots = <String, SubAgentSnapshot>{};
    for (final slot in _select(ids, now)) {
      snapshots[slot.id] = SubAgentSnapshot(
        id: slot.id,
        status: slot.status,
        label: slot.label,
        steps: slot.agent?.steps ?? 0,
        toolNames: slot.agent?.toolNames ?? const [],
        elapsedMs: slot.elapsedMs(now),
        lastNote: slot.lastNote,
      );
    }
    return snapshots;
  }

  // ---------------------------------------------------------------------
  // collect
  // ---------------------------------------------------------------------

  /// Awaits results for up to [wait], then returns one result per worker.
  ///
  /// Never fabricates: a worker still queued or running comes back with that
  /// status and an empty summary. With [clearCompleted] the finished workers
  /// are marked collected, so a later `collect()` without ids only reports the
  /// ones that are new; collecting by explicit id always returns the stored
  /// result again.
  Future<List<SubAgentResult>> collect({
    List<String>? ids,
    Duration? wait,
    bool clearCompleted = true,
  }) async {
    _ensureAlive('collect');
    final now = _clock();
    final wanted = [
      for (final slot in _select(ids, now))
        if (!(ids == null && slot.collected)) slot,
    ];
    if (wanted.isEmpty) return const [];

    final budget = _clampWait(wait);
    if (budget > Duration.zero) {
      final pending = <Future<void>>[
        for (final slot in wanted)
          if (!slot.terminal) slot.done.future.then((_) {}),
      ];
      if (pending.isNotEmpty) await _awaitBounded(pending, budget);
    }

    final results = <SubAgentResult>[];
    var changed = false;
    for (final slot in wanted) {
      results.add(slot.resultOrPending());
      if (clearCompleted && slot.terminal && !slot.collected) {
        slot.collected = true;
        changed = true;
      }
    }
    if (changed) _notify();
    return results;
  }

  // ---------------------------------------------------------------------
  // cancel
  // ---------------------------------------------------------------------

  /// Cancels the named workers, or every live worker when [ids] is null.
  void cancel({List<String>? ids}) {
    if (_disposed) return;
    final now = _clock();
    final targets = ids == null
        ? [for (final slot in _slots.values) if (!slot.terminal) slot]
        : [
            for (final id in ids)
              if (_slots[id] case final slot? when !slot.terminal) slot,
          ];
    if (targets.isEmpty) return;
    for (final slot in targets) {
      slot.cancel(now);
    }
    _notify();
  }

  // ---------------------------------------------------------------------
  // events
  // ---------------------------------------------------------------------

  /// Removes and returns the buffered progress events, oldest first.
  ///
  /// The buffer is a bounded ring ([maxEvents]): on overflow the oldest event
  /// is dropped, so a slow consumer loses old progress, never the newest.
  List<SubAgentProgressEvent> drainEvents() {
    if (_events.isEmpty) return const [];
    final drained = List<SubAgentProgressEvent>.unmodifiable(_events);
    _events.clear();
    return drained;
  }

  // ---------------------------------------------------------------------
  // dispose
  // ---------------------------------------------------------------------

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final slot in _slots.values) {
      if (!slot.terminal) slot.cancel(_clock(), silent: true);
      slot.agent?.dispose();
    }
    for (final waiter in _queue) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _queue.clear();
    _events.clear();
    super.dispose();
  }

  // ---------------------------------------------------------------------
  // internals
  // ---------------------------------------------------------------------

  /// Queues [slot] and runs it as soon as a parallel slot is free (FIFO).
  void _enqueue(_WorkerSlot slot, int parallel) {
    if (_running < parallel) {
      _runSlot(slot, parallel);
      return;
    }
    final waiter = Completer<void>();
    _queue.add(waiter);
    unawaited(
      waiter.future.then((_) {
        // A cancelled or disposed waiter never held a parallel slot, so it
        // must not release one either.
        if (_disposed || slot.terminal) return;
        _runSlot(slot, parallel);
      }),
    );
  }

  void _runSlot(_WorkerSlot slot, int parallel) {
    if (_disposed || slot.terminal) return;
    _running += 1;
    slot.started = true;
    slot.startedAt = _clock();
    _notify();
    unawaited(
      slot.agent!.run().then<void>(
        (result) {
          if (slot.terminal) return;
          slot.completeWith(result);
          _notify();
        },
        onError: (Object error, StackTrace stack) {
          // SubAgent.run never throws for provider or tool failures; this is
          // the belt-and-braces path so one worker can never sink the batch.
          if (slot.terminal) return;
          slot.completeWith(
            SubAgentResult(
              id: slot.id,
              status: SubAgentStatus.failed,
              summary: '',
              steps: slot.agent?.steps ?? 0,
              toolTrace: slot.agent?.toolTrace ?? const [],
              durationMs: slot.elapsedMs(_clock()),
              label: slot.label,
              errorCode: 'worker_error',
            ),
          );
          debugPrint('SubAgentManager: worker ${slot.id} failed: $error');
          _notify();
        },
      ).whenComplete(() => _releaseParallelSlot()),
    );
  }

  /// Frees the parallel slot and promotes the next queued worker.
  void _releaseParallelSlot() {
    if (_running > 0) _running -= 1;
    if (_disposed) return;
    while (_queue.isNotEmpty) {
      final next = _queue.removeAt(0);
      if (next.isCompleted) continue;
      next.complete();
      return;
    }
    _notify();
  }

  void _handleProgress(SubAgentProgressEvent event) {
    if (_disposed) return;
    final slot = _slots[event.id];
    if (slot != null &&
        event.kind == SubAgentProgressKind.note &&
        event.note != null) {
      slot.lastNote = event.note;
    }
    _events.add(event);
    while (_events.length > maxEvents) {
      _events.removeAt(0);
    }
    _notify();
  }

  /// Resolves requested ids to slots, synthesising an honest `unknown_worker`
  /// slot for an id this manager never issued.
  List<_WorkerSlot> _select(List<String>? ids, DateTime now) {
    if (ids == null) return List.unmodifiable(_slots.values);
    final selected = <_WorkerSlot>[];
    for (final id in ids) {
      selected.add(_slots[id] ?? _WorkerSlot.unknown(id: id, now: now));
    }
    return selected;
  }

  int _liveCount() => _slots.values.where((slot) => !slot.terminal).length;

  int _effectiveParallel(int? requested) {
    final ceiling = maxConcurrentWorkers < 1 ? 1 : maxConcurrentWorkers;
    final cap = hardMaxWorkers < 1 ? 1 : hardMaxWorkers;
    final wanted = requested ?? ceiling;
    if (wanted < 1) return 1;
    return wanted > cap ? cap : wanted;
  }

  static Set<String>? _normalizeScope(Iterable<String>? toolScope) {
    if (toolScope == null) return null;
    final names = {
      for (final name in toolScope)
        if (name.trim().isNotEmpty) name.trim(),
    };
    return names.isEmpty ? null : names;
  }

  /// Bounds Gerald's context blob and scrubs secret-looking substrings before
  /// it is handed to any worker.
  static String? _boundContext(String? context) {
    final raw = context?.trim() ?? '';
    if (raw.isEmpty) return null;
    final scrubbed = redactSecrets(raw);
    if (scrubbed.length <= kSubAgentMaxContextChars) return scrubbed;
    const note = '\n[context truncated]';
    final keep = kSubAgentMaxContextChars - note.length;
    return '${scrubbed.substring(0, keep)}$note';
  }

  /// Waits up to [budget] for all [futures] to finish (whichever comes first).
  Future<void> _awaitBounded(List<Future<void>> futures, Duration budget) {
    final completer = Completer<void>();
    var remaining = futures.length;
    for (final future in futures) {
      unawaited(
        future.whenComplete(() {
          remaining -= 1;
          if (remaining <= 0 && !completer.isCompleted) completer.complete();
        }),
      );
    }
    final timer = Timer(budget, () {
      if (!completer.isCompleted) completer.complete();
    });
    return completer.future.whenComplete(timer.cancel);
  }

  static Duration _clampWait(Duration? wait) {
    if (wait == null || wait.isNegative) return Duration.zero;
    const ceiling = Duration(seconds: 600);
    return wait > ceiling ? ceiling : wait;
  }

  void _ensureAlive(String operation) {
    if (_disposed) {
      throw SubAgentException(
        'manager_disposed',
        'Sub-agent manager cannot $operation after it was disposed.',
      );
    }
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }
}

/// One manager-owned worker record.
class _WorkerSlot {
  _WorkerSlot({
    required this.id,
    required this.agent,
    required this.label,
    required this.enqueuedAt,
  }) : done = Completer<SubAgentResult>();

  /// A placeholder for an id the manager never issued: honestly `failed`.
  factory _WorkerSlot.unknown({required String id, required DateTime now}) {
    final slot = _WorkerSlot(
      id: id,
      agent: null,
      label: '',
      enqueuedAt: now,
    );
    slot.completeWith(
      SubAgentResult(
        id: id,
        status: SubAgentStatus.failed,
        summary: '',
        steps: 0,
        toolTrace: const [],
        durationMs: 0,
        errorCode: 'unknown_worker',
      ),
    );
    return slot;
  }

  final String id;
  final SubAgent? agent;
  final String label;
  final DateTime enqueuedAt;
  final Completer<SubAgentResult> done;

  bool started = false;
  bool collected = false;
  DateTime? startedAt;
  String? lastNote;

  SubAgentResult? _result;

  SubAgentStatus get status {
    final result = _result;
    if (result != null) return result.status;
    return started ? SubAgentStatus.running : SubAgentStatus.queued;
  }

  bool get terminal => _result != null;

  int elapsedMs(DateTime now) {
    final start = startedAt ?? enqueuedAt;
    final elapsed = now.difference(start).inMilliseconds;
    return elapsed < 0 ? 0 : elapsed;
  }

  void completeWith(SubAgentResult result) {
    if (_result != null) return;
    _result = result;
    if (!done.isCompleted) done.complete(result);
  }

  /// Cancels this worker: the agent stops its in-flight turn, and the slot
  /// records an honest `cancelled` result.
  void cancel(DateTime now, {bool silent = false}) {
    if (terminal) return;
    if (!silent) agent?.cancel();
    final elapsed = elapsedMs(now);
    completeWith(
      SubAgentResult(
        id: id,
        status: SubAgentStatus.cancelled,
        summary: '',
        steps: agent?.steps ?? 0,
        toolTrace: agent?.toolTrace ?? const [],
        notes: agent?.notes ?? const [],
        durationMs: elapsed,
        label: label,
        errorCode: 'cancelled',
      ),
    );
  }

  /// What `delegate_collect` reports for this worker right now. A worker that
  /// is still queued or running is returned as exactly that, with no summary.
  SubAgentResult resultOrPending() {
    final result = _result;
    if (result != null) return result;
    return SubAgentResult(
      id: id,
      status: started ? SubAgentStatus.running : SubAgentStatus.queued,
      summary: '',
      steps: agent?.steps ?? 0,
      toolTrace: agent?.toolTrace ?? const [],
      notes: agent?.notes ?? const [],
      durationMs: 0,
      label: label,
    );
  }
}

/// A manager request that could not be honoured, with a stable code.
class SubAgentException implements Exception {
  const SubAgentException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'SubAgentException($code): $message';
}
