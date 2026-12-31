import '../tool_models.dart';

/// Lifecycle state of one worker sub-agent.
///
/// Every transition is driven by a real outcome (provider failure, step cap,
/// wall-clock timeout, user cancel) and is reported honestly: nothing is ever
/// synthesised or guessed.
enum SubAgentStatus { queued, running, done, failed, timeout, cancelled }

extension SubAgentStatusInfo on SubAgentStatus {
  /// Stable wire name for tool results, logs and tests.
  String get wireName => name;

  /// Whether the worker reached a terminal state and will never progress
  /// further.
  bool get isTerminal => switch (this) {
    SubAgentStatus.queued => false,
    SubAgentStatus.running => false,
    SubAgentStatus.done => true,
    SubAgentStatus.failed => true,
    SubAgentStatus.timeout => true,
    SubAgentStatus.cancelled => true,
  };
}

/// The kind of milestone carried by a [SubAgentProgressEvent].
///
/// Milestones are compact notices, never the worker's transcript and never
/// tool arguments or tool output.
enum SubAgentProgressKind { started, step, note, done, failed, timeout, cancelled }

extension SubAgentProgressKindInfo on SubAgentProgressKind {
  String get wireName => name;
}

/// One narrow unit of work Gerald hands to a worker.
class SubAgentTask {
  const SubAgentTask({required this.task, this.label});

  /// Narrow natural-language task, written by Gerald for one worker.
  final String task;

  /// Optional short human label used in progress lines ("worker 2: log scan").
  /// Never a secret; callers keep it short.
  final String? label;

  @override
  String toString() =>
      'SubAgentTask(${label == null ? 'unlabelled' : label}, '
      '${task.length} chars)';
}

/// One immutable worker milestone, safe to show in the UI or speak aloud.
///
/// Carries only the worker [id], the [kind], an optional short [note] and an
/// optional [toolName] — never arguments, results, context or credentials.
class SubAgentProgressEvent {
  const SubAgentProgressEvent({
    required this.id,
    required this.kind,
    required this.at,
    this.note,
    this.toolName,
  });

  /// Worker id ("sa_1"), stable and never a secret.
  final String id;

  final SubAgentProgressKind kind;

  /// Short human-readable note (≤ 140 chars), already redacted by the emitter.
  final String? note;

  /// Tool *name* for [SubAgentProgressKind.step] events. Never arguments.
  final String? toolName;

  /// Wall-clock instant the milestone was emitted.
  final DateTime at;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.wireName,
    if (note != null) 'note': note,
    if (toolName != null) 'toolName': toolName,
    'at': at.toIso8601String(),
  };

  @override
  String toString() =>
      'SubAgentProgressEvent($id, ${kind.wireName}'
      '${toolName == null ? '' : ', $toolName'}'
      '${note == null ? '' : ', $note'})';
}

/// Bounded view of one worker for `delegate_status` and the UI.
///
/// Deliberately carries no context, no tool arguments and no tool output.
class SubAgentSnapshot {
  const SubAgentSnapshot({
    required this.id,
    required this.status,
    required this.label,
    required this.steps,
    required this.toolNames,
    required this.elapsedMs,
    this.lastNote,
  });

  final String id;
  final SubAgentStatus status;

  /// Task label, or an empty string when Gerald supplied none.
  final String label;

  /// Completed tool rounds so far.
  final int steps;

  /// Names of the tools the worker called, in order. Names only.
  final List<String> toolNames;

  /// Wall-clock time since the worker was enqueued.
  final int elapsedMs;

  /// Most recent short progress note, if any.
  final String? lastNote;

  Map<String, Object?> toJson() => {
    'id': id,
    'status': status.wireName,
    if (label.isNotEmpty) 'label': label,
    'steps': steps,
    'tool_names': toolNames,
    'elapsed_ms': elapsedMs,
    if (lastNote != null) 'last_note': lastNote,
  };

  @override
  String toString() =>
      'SubAgentSnapshot($id, ${status.wireName}, steps: $steps)';
}

/// Final (or in-flight) outcome of one worker.
///
/// A still-running worker is returned as [SubAgentStatus.running] with an
/// empty [summary] — the manager never fabricates a result.
class SubAgentResult {
  const SubAgentResult({
    required this.id,
    required this.status,
    required this.summary,
    required this.steps,
    required this.toolTrace,
    required this.durationMs,
    this.label = '',
    this.notes = const [],
    this.truncatedByRoundLimit = false,
    this.errorCode,
  });

  final String id;
  final SubAgentStatus status;

  /// The worker's own final message, bounded to [maxSummaryChars]. Empty while
  /// the worker has not produced one.
  final String summary;

  /// Completed tool rounds.
  final int steps;

  /// Content-free trace of the worker's tool calls (name, ok, errorCode).
  final List<ToolTraceEntry> toolTrace;

  /// Short, redacted progress notes the worker reported while working (bounded
  /// by the worker to 8 entries, ≤140 chars each). They let the supervisor
  /// narrate how the work went without shipping the transcript.
  final List<String> notes;

  final int durationMs;
  final String label;

  /// True when the worker stopped because it hit its step cap rather than
  /// finishing on its own.
  final bool truncatedByRoundLimit;

  /// Short machine-ish failure classification (`timeout`, `provider_error`,
  /// `http_401`, `tool_limit`, …). Never tool output.
  final String? errorCode;

  /// Hard bound on [summary], matching the plan's token-cost rail.
  static const int maxSummaryChars = 4000;

  Map<String, Object?> toJson() => {
    'id': id,
    'status': status.wireName,
    if (label.isNotEmpty) 'label': label,
    'summary': summary,
    'steps': steps,
    'tool_trace': [for (final entry in toolTrace) entry.toJson()],
    'notes': notes,
    'duration_ms': durationMs,
    if (truncatedByRoundLimit) 'truncated_by_round_limit': true,
    if (errorCode != null) 'error_code': errorCode,
  };

  @override
  String toString() =>
      'SubAgentResult($id, ${status.wireName}, steps: $steps, '
      '${summary.length} chars'
      '${notes.isEmpty ? '' : ', ${notes.length} notes'}'
      '${errorCode == null ? '' : ', $errorCode'})';
}

/// Per-worker runtime configuration: which provider, how many steps, how long.
///
/// Values are clamped by the constructor so an out-of-range setting can never
/// turn into an unbounded worker: [maxSteps] is clamped to
/// [minSteps]..[maxStepsCap] and [timeout] to [minTimeout]..[maxTimeoutCap].
class SubAgentConfig {
  SubAgentConfig({
    this.baseUrl = defaultBaseUrl,
    this.apiKey = '',
    this.model = defaultModel,
    this.reasoningEffort = '',
    int maxSteps = defaultMaxSteps,
    Duration timeout = defaultTimeout,
  }) : maxSteps = maxSteps.clamp(minSteps, maxStepsCap),
       timeout = _clampTimeout(timeout);

  static const String defaultBaseUrl = 'https://api.aimlapi.com/v1';
  static const String defaultModel = 'deepseek-chat';

  static const int defaultMaxSteps = 12;
  static const int minSteps = 1;
  static const int maxStepsCap = 40;

  static const Duration defaultTimeout = Duration(seconds: 180);
  static const Duration minTimeout = Duration(seconds: 10);
  static const Duration maxTimeout = Duration(seconds: 600);

  final String baseUrl;
  final String apiKey;
  final String model;

  /// Forwarded to the provider only when the provider accepts it (the Meta
  /// endpoint); blank means the parameter is omitted from the request.
  final String reasoningEffort;

  final int maxSteps;
  final Duration timeout;

  bool get isUsable =>
      apiKey.trim().isNotEmpty &&
      baseUrl.trim().isNotEmpty &&
      model.trim().isNotEmpty;

  static Duration _clampTimeout(Duration value) {
    if (value < minTimeout) return minTimeout;
    if (value > maxTimeout) return maxTimeout;
    return value;
  }

  @override
  String toString() =>
      'SubAgentConfig($model @ $baseUrl, maxSteps: $maxSteps, '
      'timeout: ${timeout.inSeconds}s)';
}
