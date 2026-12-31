import '../tool_models.dart';
import '../tool_policy.dart';
import '../tool_runtime.dart';
import 'local_agent_tools.dart';

/// Worker-internal pseudo-tool: the worker's own short progress note.
///
/// It is never advertised to Gerald, never part of any catalog and never
/// reaches the MCP daemon — [ScopedSubAgentRuntime] answers it locally. It
/// exists so a worker has an explicit, bounded way to say what it is doing
/// without streaming its transcript.
const String kReportProgressToolName = 'report_progress';

/// Names of the worker-internal tools (answered in Dart, never dispatched).
const Set<String> kWorkerInternalToolNames = {kReportProgressToolName};

/// Maximum length of one worker progress note.
const int kReportProgressMaxChars = 140;

/// The curated default tool set a worker may use when Gerald does not pass an
/// explicit `tool_scope`.
///
/// Read / compute / observe only: no writes, no clicks, no typing, no shell,
/// no macro recording. Names are exactly the sub-plan §3.3 list and every one
/// of them must classify as a non-approval tool — a drift test pins that.
const Set<String> kSubAgentDefaultSafeTools = {
  // filesystem reads
  'fs_list_directory',
  'fs_read_file',
  'fs_find_files',
  'fs_search_text',
  'fs_get_metadata',
  // system / desktop observation
  'sys_info',
  'proc_list',
  'screen_size',
  'screen_work_area',
  'win_list',
  'win_get',
  'clipboard_read',
  'desktop_observe',
  'desktop_wait_state',
  'ui_snapshot',
  'screen_screenshot',
  'screen_marks',
  // browser observation
  'browser_status',
  'browser_observe',
  'browser_list_tabs',
  'browser_list_windows',
  'browser_get_window',
  'browser_get_active_tab',
  'browser_get_page_content',
  'browser_find_elements',
  'browser_get_tab_metrics',
  'browser_wait_for',
  'browser_wait_state',
  'browser_screenshot',
  // Gerald memory reads
  'memory_status',
  'memory_read_recent',
  // devin bridge reads
  'devin_status',
  'devin_list_sessions',
  'devin_read_session',
  'devin_task_progress',
  'devin_mailbox_status',
  // vision + tool introspection
  'view_image',
  'view_images',
  'toolforge_list',
};

/// The worker-facing `report_progress` spec (`ToolRisk.readOnly`).
const AgentToolSpec kReportProgressToolSpec = AgentToolSpec(
  name: kReportProgressToolName,
  description:
      'Report a short progress note to your supervisor while you work. Use it '
      'at milestones, not for every action.',
  risk: ToolRisk.readOnly,
  inputSchema: {
    'type': 'object',
    'properties': {
      'note': {
        'type': 'string',
        'description':
            'One short line about what you are doing (max 140 chars).',
      },
    },
    'required': ['note'],
  },
);

/// Why one worker call is refused.
enum WorkerToolRefusal { notPermitted, approvalRequired, unknown }

extension WorkerToolRefusalInfo on WorkerToolRefusal {
  /// Stable error code surfaced in the tool result.
  String get errorCode => switch (this) {
    WorkerToolRefusal.notPermitted => 'not_permitted_for_worker',
    WorkerToolRefusal.approvalRequired => 'approval_required_in_worker',
    WorkerToolRefusal.unknown => 'unknown_tool',
  };
}

/// The worker-facing [AgentToolRuntime]: the shared runtime narrowed to what
/// one worker is allowed to do.
///
/// Rules (fail-closed):
///  * visible tools = the worker's allowlist when Gerald supplied one, else
///    [kSubAgentDefaultSafeTools];
///  * **minus** every approval-gated tool (`ToolRisk.highRisk`) — a worker can
///    never surface an approval card;
///  * **minus** every delegation tool (no recursive delegation in v1);
///  * **minus** `report_progress`, which is answered locally here;
///  * a name that is not in the merged catalog at all is `unknown_tool`.
///
/// The same predicate is re-checked in [callTool], because the model may name
/// a tool that was never listed.
class ScopedSubAgentRuntime implements AgentToolRuntime {
  ScopedSubAgentRuntime({required this.base, Set<String>? allowlist})
    : allowlist = allowlist == null
          ? null
          : Set<String>.unmodifiable({
              for (final name in allowlist)
                if (name.trim().isNotEmpty) name.trim(),
            });

  /// The shared runtime every permitted worker call is dispatched through.
  final AgentToolRuntime base;

  /// Gerald's explicit per-call tool scope, or null for the safe default set.
  final Set<String>? allowlist;

  /// Invoked when the worker calls the local `report_progress` pseudo-tool.
  void Function(String note)? onNote;

  List<AgentToolSpec>? _cached;
  Set<String>? _baseNames;

  /// The names this worker may ever call, ignoring catalog membership.
  Set<String> get declaredScope => allowlist ?? kSubAgentDefaultSafeTools;

  /// The tools actually visible to this worker, plus `report_progress`.
  @override
  Future<List<AgentToolSpec>> listTools() async {
    final cached = _cached;
    if (cached != null) return cached;
    List<AgentToolSpec> baseSpecs;
    try {
      baseSpecs = await base.listTools();
    } catch (_) {
      // The runtime contract says listTools never throws for an unavailable
      // backend; a worker simply gets no machine tools if one somehow does.
      baseSpecs = const <AgentToolSpec>[];
    }
    _baseNames = {
      for (final spec in baseSpecs)
        if (spec.name.trim().isNotEmpty) spec.name.trim(),
    };
    final permitted = <AgentToolSpec>[];
    for (final spec in baseSpecs) {
      if (refusalForName(spec.name, listed: true) != null) continue;
      permitted.add(spec);
    }
    permitted.add(kReportProgressToolSpec);
    final frozen = List<AgentToolSpec>.unmodifiable(permitted);
    _cached = frozen;
    return frozen;
  }

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    final name = call.name.trim();
    if (name == kReportProgressToolName) return _answerReportProgress(call);
    if (isLocalAgentToolName(name)) {
      return AgentToolResult.error(
        callId: call.id,
        message:
            'Worker sub-agents cannot delegate: $name is not available to a '
            'worker.',
        errorCode: WorkerToolRefusal.notPermitted.errorCode,
      );
    }
    // A name the daemon actually lists counts as known even when it is not in
    // Gerald's static catalog (a toolforge-created tool, for instance).
    if (_cached == null) await listTools();
    final listed = _cached?.any((spec) => spec.name == name) ?? false;
    final known = listed || (_baseNames?.contains(name) ?? false);
    final refusal = refusalForName(name, listed: listed, known: known);
    if (refusal != null) {
      return AgentToolResult.error(
        callId: call.id,
        message: _messageFor(name, refusal),
        errorCode: refusal.errorCode,
      );
    }
    return base.callTool(call);
  }

  /// Ownership of the underlying runtime stays with whoever built it.
  @override
  Future<void> dispose() async {}

  /// Decides whether this worker may call [name]; null means "permitted".
  ///
  /// Order matters: unknown (fail-closed) → approval-gated → out of scope.
  WorkerToolRefusal? refusalForName(
    String name, {
    bool listed = false,
    bool? known,
  }) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return WorkerToolRefusal.unknown;
    if (kWorkerInternalToolNames.contains(trimmed)) return null;
    if (isLocalAgentToolName(trimmed)) return WorkerToolRefusal.notPermitted;
    final isKnown = known ?? listed || isCanonicalToolName(trimmed) ||
        (_baseNames?.contains(trimmed) ?? false);
    if (!isKnown) return WorkerToolRefusal.unknown;
    // Fail-closed: an approval-gated tool can never run inside a worker, even
    // when Gerald named it in the scope.
    if (classifyToolRisk(trimmed).requiresApproval) {
      return WorkerToolRefusal.approvalRequired;
    }
    if (!declaredScope.contains(trimmed)) return WorkerToolRefusal.notPermitted;
    return null;
  }

  /// Whether [name] may be called by this worker.
  bool permits(String name) => refusalForName(name) == null;

  AgentToolResult _answerReportProgress(AgentToolCall call) {
    final raw = call.arguments['note'];
    final note = (raw is String ? raw : '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (note.isEmpty) {
      return AgentToolResult.error(
        callId: call.id,
        message: 'report_progress needs a "note" string.',
        errorCode: 'invalid_arguments',
      );
    }
    final bounded = note.length <= kReportProgressMaxChars
        ? note
        : '${note.substring(0, kReportProgressMaxChars - 1)}…';
    onNote?.call(bounded);
    return AgentToolResult.success(callId: call.id, content: 'Progress noted.');
  }

  static String _messageFor(String name, WorkerToolRefusal refusal) {
    return switch (refusal) {
      WorkerToolRefusal.notPermitted =>
        'Tool $name is not in this worker\'s allowed tool set. Ask your '
            'supervisor for a wider scope.',
      WorkerToolRefusal.approvalRequired =>
        'Tool $name needs the user\'s approval, which a worker cannot request. '
            'Report that it was needed and let your supervisor decide.',
      WorkerToolRefusal.unknown => 'Unknown local tool: $name',
    };
  }
}
