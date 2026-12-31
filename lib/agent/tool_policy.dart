import 'dart:convert';
import 'dart:io' show Platform;

import 'tool_models.dart';

/// Canonical catalogue entry for one Gerald computer tool.
///
/// The list mirrors the merged architecture plan exactly: the Python daemon is
/// the source of truth for what exists, while this Dart table is the source of
/// truth for how risky a tool is and how to describe it to a human.
class AgentToolCatalogEntry {
  const AgentToolCatalogEntry({
    required this.name,
    required this.risk,
    required this.summary,
  });

  final String name;
  final ToolRisk risk;

  /// One-line, human-readable description used in approval cards and logs.
  final String summary;
}

/// Every canonical tool, with its frozen risk tier.
///
/// Unknown tools (not in this map) are classified [ToolRisk.highRisk] by
/// [classifyToolRisk] — a newly added daemon tool therefore fails closed and
/// must be approved before it can touch the machine.
const Map<String, AgentToolCatalogEntry> kAgentToolCatalog = {
  // ---- read only ------------------------------------------------------
  'fs_list_directory': AgentToolCatalogEntry(
    name: 'fs_list_directory',
    risk: ToolRisk.readOnly,
    summary: 'List the entries of a folder',
  ),
  'fs_read_file': AgentToolCatalogEntry(
    name: 'fs_read_file',
    risk: ToolRisk.readOnly,
    summary: 'Read a text file',
  ),
  'fs_find_files': AgentToolCatalogEntry(
    name: 'fs_find_files',
    risk: ToolRisk.readOnly,
    summary: 'Find files by name pattern',
  ),
  'fs_search_text': AgentToolCatalogEntry(
    name: 'fs_search_text',
    risk: ToolRisk.readOnly,
    summary: 'Search file contents for text',
  ),
  'fs_get_metadata': AgentToolCatalogEntry(
    name: 'fs_get_metadata',
    risk: ToolRisk.readOnly,
    summary: 'Read file or folder metadata',
  ),
  'proc_list': AgentToolCatalogEntry(
    name: 'proc_list',
    risk: ToolRisk.readOnly,
    summary: 'List running processes',
  ),
  'sys_info': AgentToolCatalogEntry(
    name: 'sys_info',
    risk: ToolRisk.readOnly,
    summary: 'Read system information',
  ),
  'clipboard_read': AgentToolCatalogEntry(
    name: 'clipboard_read',
    risk: ToolRisk.readOnly,
    summary: 'Read the clipboard',
  ),
  'screen_size': AgentToolCatalogEntry(
    name: 'screen_size',
    risk: ToolRisk.readOnly,
    summary: 'Read the screen size',
  ),
  'screen_screenshot': AgentToolCatalogEntry(
    name: 'screen_screenshot',
    risk: ToolRisk.readOnly,
    summary: 'Save a screenshot to a file',
  ),
  'win_list': AgentToolCatalogEntry(
    name: 'win_list',
    risk: ToolRisk.readOnly,
    summary: 'List open windows',
  ),
  'screen_work_area': AgentToolCatalogEntry(
    name: 'screen_work_area',
    risk: ToolRisk.readOnly,
    summary: 'Read the primary monitor work area and monitor list',
  ),
  'win_get': AgentToolCatalogEntry(
    name: 'win_get',
    risk: ToolRisk.readOnly,
    summary: 'Read one window\'s title, bounds and show state',
  ),
  'ui_snapshot': AgentToolCatalogEntry(
    name: 'ui_snapshot',
    risk: ToolRisk.readOnly,
    summary: 'Inspect the focused window UI tree (deprecated: use desktop_observe)',
  ),
  // Realtime desktop observation: a read of the Windows UI Automation tree
  // (element refs, rects, roles, names). It clicks nothing, types nothing and
  // never reads a password value, so it is a plain read like browser_observe.
  'desktop_observe': AgentToolCatalogEntry(
    name: 'desktop_observe',
    risk: ToolRisk.readOnly,
    summary:
        'Observe the desktop UI in real time — window elements with refs, '
        'rects, roles and names (no screenshot needed)',
  ),
  // Wave C: a state-wait only polls the desktop observer (bounded,
  // daemon-side) and mutates nothing, so it is a plain read like
  // `desktop_observe`.
  'desktop_wait_state': AgentToolCatalogEntry(
    name: 'desktop_wait_state',
    risk: ToolRisk.readOnly,
    summary:
        'Wait for a desktop UI state predicate to hold — window title, '
        'element present/absent, text or enabled (polls, changes nothing)',
  ),
  // Set-of-Marks: writes one PNG under an allowed root and nothing else, so it
  // sits in the same tier as `screen_screenshot`.
  'screen_marks': AgentToolCatalogEntry(
    name: 'screen_marks',
    risk: ToolRisk.readOnly,
    summary:
        'Number the actionable elements on a screenshot (Set-of-Marks) and '
        'save the annotated image in an allowed folder',
  ),

  // ---- browser: read only ----------------------------------------------
  'browser_status': AgentToolCatalogEntry(
    name: 'browser_status',
    risk: ToolRisk.readOnly,
    summary:
        'Check the Gerald extension connection in the user\'s current browser',
  ),
  'browser_list_tabs': AgentToolCatalogEntry(
    name: 'browser_list_tabs',
    risk: ToolRisk.readOnly,
    summary: 'List open browser tabs',
  ),
  'browser_list_windows': AgentToolCatalogEntry(
    name: 'browser_list_windows',
    risk: ToolRisk.readOnly,
    summary: 'List browser windows with geometry and Gerald tab counts',
  ),
  'browser_get_window': AgentToolCatalogEntry(
    name: 'browser_get_window',
    risk: ToolRisk.readOnly,
    summary: 'Describe one browser window and its tab ids',
  ),
  'browser_get_tab_metrics': AgentToolCatalogEntry(
    name: 'browser_get_tab_metrics',
    risk: ToolRisk.readOnly,
    summary: 'Read bounded numeric browser tab and window metrics',
  ),
  'browser_get_active_tab': AgentToolCatalogEntry(
    name: 'browser_get_active_tab',
    risk: ToolRisk.readOnly,
    summary: 'Describe the active Gerald browser tab',
  ),
  'browser_get_page_content': AgentToolCatalogEntry(
    name: 'browser_get_page_content',
    risk: ToolRisk.readOnly,
    summary: 'Read bounded text, HTML or a snapshot of a page',
  ),
  'browser_find_elements': AgentToolCatalogEntry(
    name: 'browser_find_elements',
    risk: ToolRisk.readOnly,
    summary: 'Find page elements by text, role or selector',
  ),
  'browser_screenshot': AgentToolCatalogEntry(
    name: 'browser_screenshot',
    risk: ToolRisk.readOnly,
    summary: 'Save a browser tab screenshot to an allowed folder',
  ),
  'browser_wait_for': AgentToolCatalogEntry(
    name: 'browser_wait_for',
    risk: ToolRisk.readOnly,
    summary: 'Wait for page text, a selector or a tab state',
  ),
  // Live observation: a read of the extension's cached per-tab snapshot
  // (element refs, rects, roles, names). It types nothing, clicks nothing and
  // never returns field values, so it is a plain read like `browser_wait_for`.
  'browser_observe': AgentToolCatalogEntry(
    name: 'browser_observe',
    risk: ToolRisk.readOnly,
    summary:
        'Observe live tabs and page elements — per-tab element refs, rects, '
        'roles and names (agent-scoped tabs only)',
  ),
  // Wave C: a bounded daemon-side poll loop over the same observe path
  // `browser_observe` uses. It clicks nothing and types nothing, so it is a
  // plain read like `browser_wait_for`.
  'browser_wait_state': AgentToolCatalogEntry(
    name: 'browser_wait_state',
    risk: ToolRisk.readOnly,
    summary:
        'Wait for a page state predicate to hold — URL, element '
        'present/absent, text or enabled (polls, changes nothing)',
  ),

  // ---- browser: guarded writes -----------------------------------------
  'browser_pair': AgentToolCatalogEntry(
    name: 'browser_pair',
    risk: ToolRisk.guardedWrite,
    summary:
        'Wait for and pair the Gerald extension in the user\'s current browser '
        '(a Gerald-managed profile only if GERALD_BROWSER_TARGET=managed)',
  ),
  'browser_open_tab': AgentToolCatalogEntry(
    name: 'browser_open_tab',
    risk: ToolRisk.guardedWrite,
    summary: 'Open a web page in a Gerald browser tab',
  ),
  'browser_navigate': AgentToolCatalogEntry(
    name: 'browser_navigate',
    risk: ToolRisk.guardedWrite,
    summary: 'Navigate, reload, or go back/forward in a Gerald tab',
  ),
  'browser_search': AgentToolCatalogEntry(
    name: 'browser_search',
    risk: ToolRisk.guardedWrite,
    summary: 'Search the web in the browser and read the results',
  ),
  'browser_setup': AgentToolCatalogEntry(
    name: 'browser_setup',
    risk: ToolRisk.guardedWrite,
    summary:
        'Open the one-time Gerald browser extension setup helper in the '
        'user\'s current browser (extensions page + guide + token file; '
        'copies the extension folder path, never the token)',
  ),
  'browser_switch_tab': AgentToolCatalogEntry(
    name: 'browser_switch_tab',
    risk: ToolRisk.guardedWrite,
    summary: 'Activate a Gerald browser tab',
  ),
  'browser_scroll': AgentToolCatalogEntry(
    name: 'browser_scroll',
    risk: ToolRisk.guardedWrite,
    summary: 'Scroll a browser page or bring an element into view',
  ),
  'browser_window_update': AgentToolCatalogEntry(
    name: 'browser_window_update',
    risk: ToolRisk.guardedWrite,
    summary: 'Move, resize, minimize, maximize, restore or focus a browser window',
  ),
  'browser_window_create': AgentToolCatalogEntry(
    name: 'browser_window_create',
    risk: ToolRisk.guardedWrite,
    summary: 'Create a new normal browser window with optional bounds',
  ),
  'browser_detach_tabs': AgentToolCatalogEntry(
    name: 'browser_detach_tabs',
    risk: ToolRisk.guardedWrite,
    summary: 'Move Gerald-owned tabs into Gerald\'s dedicated browser window',
  ),
  'browser_move_tab': AgentToolCatalogEntry(
    name: 'browser_move_tab',
    risk: ToolRisk.guardedWrite,
    summary: 'Move one Gerald-owned tab between Gerald browser windows',
  ),
  'browser_focus_window': AgentToolCatalogEntry(
    name: 'browser_focus_window',
    risk: ToolRisk.guardedWrite,
    summary: 'Focus a Gerald browser window',
  ),
  'browser_restore_windows': AgentToolCatalogEntry(
    name: 'browser_restore_windows',
    risk: ToolRisk.guardedWrite,
    summary: 'Best-effort restore of the last browser workspace arrangement',
  ),
  // Silent browsing mutates no page, no network, no file and no window — it
  // only reads or flips the session flag the daemon resolves before opening
  // tabs (headless managed profile, or a minimized dedicated window), so it
  // sits in the guarded-write tier right next to the window mutators.
  'browser_silent': AgentToolCatalogEntry(
    name: 'browser_silent',
    risk: ToolRisk.guardedWrite,
    summary:
        'Get or set silent browsing — whether agent browser work stays '
        'off-screen/background',
  ),

  // ---- browser: high risk (always require explicit approval) -----------
  'browser_click': AgentToolCatalogEntry(
    name: 'browser_click',
    risk: ToolRisk.highRisk,
    summary: 'Click an element or point on a browser page',
  ),
  'browser_type_text': AgentToolCatalogEntry(
    name: 'browser_type_text',
    risk: ToolRisk.highRisk,
    summary: 'Type text into a browser page field (content hidden)',
  ),
  'browser_press_key': AgentToolCatalogEntry(
    name: 'browser_press_key',
    risk: ToolRisk.highRisk,
    summary: 'Press a key in a browser page',
  ),
  'browser_close_tab': AgentToolCatalogEntry(
    name: 'browser_close_tab',
    risk: ToolRisk.highRisk,
    summary: 'Close a Gerald browser tab',
  ),
  'browser_evaluate_script': AgentToolCatalogEntry(
    name: 'browser_evaluate_script',
    risk: ToolRisk.highRisk,
    summary: 'Run JavaScript in a browser page (disabled by default)',
  ),
  'browser_window_close': AgentToolCatalogEntry(
    name: 'browser_window_close',
    risk: ToolRisk.highRisk,
    summary: 'Close a browser window that contains Gerald-owned tabs',
  ),
  'browser_workspace_arrange': AgentToolCatalogEntry(
    name: 'browser_workspace_arrange',
    risk: ToolRisk.highRisk,
    summary: 'Arrange Gerald tabs and the original browser side by side',
  ),

  // ---- devin bridge: read only ----------------------------------------
  // Devin-side state (read-only Devin CLI session DB, task loop, mailbox).
  'devin_status': AgentToolCatalogEntry(
    name: 'devin_status',
    risk: ToolRisk.readOnly,
    summary: 'Report Devin session DB, mailbox folder and task-loop state',
  ),
  'devin_list_sessions': AgentToolCatalogEntry(
    name: 'devin_list_sessions',
    risk: ToolRisk.readOnly,
    summary: 'List recent Devin sessions (hidden ones excluded)',
  ),
  'devin_read_session': AgentToolCatalogEntry(
    name: 'devin_read_session',
    risk: ToolRisk.readOnly,
    summary: 'Read a redacted tail of one Devin session transcript',
  ),
  'devin_task_progress': AgentToolCatalogEntry(
    name: 'devin_task_progress',
    risk: ToolRisk.readOnly,
    summary: 'Read the Devin task-loop goal, phase and pending/done items',
  ),
  'devin_mailbox_status': AgentToolCatalogEntry(
    name: 'devin_mailbox_status',
    risk: ToolRisk.readOnly,
    summary: 'Find the Devin mailbox file and its newest message',
  ),

  // ---- devin bridge: high risk (always require explicit approval) ------
  'devin_send_message': AgentToolCatalogEntry(
    name: 'devin_send_message',
    risk: ToolRisk.highRisk,
    summary: 'Append a message to a Devin mailbox file',
  ),

  // ---- vision: read only ----------------------------------------------
  // Images are read from paths inside the allowed roots (the daemon resolves
  // and confines them exactly like the fs readers) and handed back to the
  // model as picture parts. Nothing is written, so no approval is needed.
  'view_image': AgentToolCatalogEntry(
    name: 'view_image',
    risk: ToolRisk.readOnly,
    summary: 'Read one image file and hand it to the model as a picture',
  ),
  'view_images': AgentToolCatalogEntry(
    name: 'view_images',
    risk: ToolRisk.readOnly,
    summary:
        'Read a page of images from files or a folder and hand them to the '
        'model as pictures',
  ),

  // ---- toolforge: Gerald\'s own tools ---------------------------------
  'toolforge_list': AgentToolCatalogEntry(
    name: 'toolforge_list',
    risk: ToolRisk.readOnly,
    summary: 'List the dynamic tools Gerald created for itself',
  ),
  'toolforge_create': AgentToolCatalogEntry(
    name: 'toolforge_create',
    risk: ToolRisk.highRisk,
    summary:
        'Write (or replace) a new Gerald tool that runs Python the model wrote '
        '(approval required)',
  ),
  'toolforge_remove': AgentToolCatalogEntry(
    name: 'toolforge_remove',
    risk: ToolRisk.highRisk,
    summary: 'Retire a dynamic Gerald tool created by toolforge_create',
  ),
  // Wave C: recording arms the dispatch hook that captures every subsequent
  // live tool call, so it is approval-gated exactly like toolforge_create.
  'toolforge_record': AgentToolCatalogEntry(
    name: 'toolforge_record',
    risk: ToolRisk.highRisk,
    summary:
        'Record live tool calls into a replayable macro (approval required)',
  ),
  // Replay is allow-by-default at the tool level: the approval card comes from
  // the macro\'s own requires_approval flag, which the envelope reports as
  // approval_required.
  'toolforge_replay': AgentToolCatalogEntry(
    name: 'toolforge_replay',
    risk: ToolRisk.guardedWrite,
    summary:
        'Replay a stored macro step by step, resolving refs fresh from '
        'symbolic selectors (approval comes from the macro)',
  ),

  // ---- memory: Gerald Context folder ----------------------------------
  'memory_status': AgentToolCatalogEntry(
    name: 'memory_status',
    risk: ToolRisk.readOnly,
    summary: 'Report the Gerald Context folder and today file',
  ),
  'memory_read_recent': AgentToolCatalogEntry(
    name: 'memory_read_recent',
    risk: ToolRisk.readOnly,
    summary: 'Read bounded recent Gerald Context entries',
  ),
  'memory_append_entry': AgentToolCatalogEntry(
    name: 'memory_append_entry',
    risk: ToolRisk.guardedWrite,
    summary: 'Append a short entry to today\'s context file',
  ),
  'memory_write_daily_summary': AgentToolCatalogEntry(
    name: 'memory_write_daily_summary',
    risk: ToolRisk.guardedWrite,
    summary: 'Write or refresh the daily context summary',
  ),
  'memory_update_current': AgentToolCatalogEntry(
    name: 'memory_update_current',
    risk: ToolRisk.guardedWrite,
    summary: 'Refresh the bounded CURRENT.md digest',
  ),

  // ---- guarded writes (confined to allowed roots) ----------------------
  'fs_write_file': AgentToolCatalogEntry(
    name: 'fs_write_file',
    risk: ToolRisk.guardedWrite,
    summary: 'Create or overwrite a file',
  ),
  'fs_append_file': AgentToolCatalogEntry(
    name: 'fs_append_file',
    risk: ToolRisk.guardedWrite,
    summary: 'Append text to a file',
  ),
  'fs_edit_file': AgentToolCatalogEntry(
    name: 'fs_edit_file',
    risk: ToolRisk.guardedWrite,
    summary: 'Replace an exact snippet in a file',
  ),
  'fs_create_directory': AgentToolCatalogEntry(
    name: 'fs_create_directory',
    risk: ToolRisk.guardedWrite,
    summary: 'Create a folder',
  ),
  'fs_move_path': AgentToolCatalogEntry(
    name: 'fs_move_path',
    risk: ToolRisk.guardedWrite,
    summary: 'Move or rename a file or folder',
  ),
  'fs_copy_path': AgentToolCatalogEntry(
    name: 'fs_copy_path',
    risk: ToolRisk.guardedWrite,
    summary: 'Copy a file or folder',
  ),
  'clipboard_write': AgentToolCatalogEntry(
    name: 'clipboard_write',
    risk: ToolRisk.guardedWrite,
    summary: 'Write text to the clipboard',
  ),

  // ---- high risk (always require explicit approval) --------------------
  'fs_delete_path': AgentToolCatalogEntry(
    name: 'fs_delete_path',
    risk: ToolRisk.highRisk,
    summary: 'Delete a file or folder',
  ),
  'shell_run_command': AgentToolCatalogEntry(
    name: 'shell_run_command',
    risk: ToolRisk.highRisk,
    summary: 'Run a shell command',
  ),
  'proc_kill': AgentToolCatalogEntry(
    name: 'proc_kill',
    risk: ToolRisk.highRisk,
    summary: 'Terminate a running process',
  ),
  'app_open_path': AgentToolCatalogEntry(
    name: 'app_open_path',
    risk: ToolRisk.highRisk,
    summary: 'Open a file or app with its default handler',
  ),
  'win_focus': AgentToolCatalogEntry(
    name: 'win_focus',
    risk: ToolRisk.highRisk,
    summary: 'Bring a window to the foreground',
  ),
  'win_close': AgentToolCatalogEntry(
    name: 'win_close',
    risk: ToolRisk.highRisk,
    summary: 'Close a window',
  ),
  'win_move_resize': AgentToolCatalogEntry(
    name: 'win_move_resize',
    risk: ToolRisk.highRisk,
    summary: 'Move or resize a window (restores it first, clamps to screen)',
  ),
  'win_show_state': AgentToolCatalogEntry(
    name: 'win_show_state',
    risk: ToolRisk.highRisk,
    summary: 'Minimize, maximize or restore a window',
  ),
  'win_snap': AgentToolCatalogEntry(
    name: 'win_snap',
    risk: ToolRisk.highRisk,
    summary: 'Snap a window to a work-area region',
  ),
  'desktop_arrange': AgentToolCatalogEntry(
    name: 'desktop_arrange',
    risk: ToolRisk.highRisk,
    summary: 'Arrange two windows side by side on the desktop',
  ),
  'win_move_to_monitor': AgentToolCatalogEntry(
    name: 'win_move_to_monitor',
    risk: ToolRisk.highRisk,
    summary:
        'Move a window to another monitor (keeps its size and relative '
        'position, restores it first and clamps to that monitor)',
  ),
  'input_mouse_move': AgentToolCatalogEntry(
    name: 'input_mouse_move',
    risk: ToolRisk.highRisk,
    summary: 'Move the mouse pointer',
  ),
  'input_mouse_click': AgentToolCatalogEntry(
    name: 'input_mouse_click',
    risk: ToolRisk.highRisk,
    summary: 'Click the mouse',
  ),
  'input_mouse_scroll': AgentToolCatalogEntry(
    name: 'input_mouse_scroll',
    risk: ToolRisk.highRisk,
    summary: 'Scroll the mouse wheel',
  ),
  'input_type_text': AgentToolCatalogEntry(
    name: 'input_type_text',
    risk: ToolRisk.highRisk,
    summary: 'Type text into the focused window',
  ),
  'input_press_key': AgentToolCatalogEntry(
    name: 'input_press_key',
    risk: ToolRisk.highRisk,
    summary: 'Press a single key',
  ),
  'input_hotkey': AgentToolCatalogEntry(
    name: 'input_hotkey',
    risk: ToolRisk.highRisk,
    summary: 'Press a key combination',
  ),
};

/// The four **Dart-local** delegation tools, classified like any other tool.
///
/// They are deliberately NOT entries of [kAgentToolCatalog]: the Python daemon
/// does not register them, and the catalogue drift guards pin the canonical
/// 91/92-name list (`test/agent_core_tools_test.dart`). They live in their own
/// table so [classifyToolRisk] / [describeTool] still answer for them while
/// [isCanonicalToolName] keeps saying `false`.
///
/// All four only orchestrate worker sub-agents; they never touch the machine
/// themselves, so they are [ToolRisk.readOnly] and never need an approval card.
const Map<String, AgentToolCatalogEntry> LOCAL_AGENT_TOOLS = {
  'delegate_start': AgentToolCatalogEntry(
    name: 'delegate_start',
    risk: ToolRisk.readOnly,
    summary:
        'Start helper sub-agents that do the hands-on tool work in parallel',
  ),
  'delegate_status': AgentToolCatalogEntry(
    name: 'delegate_status',
    risk: ToolRisk.readOnly,
    summary:
        'Report helper sub-agent progress — status, step count, tool names',
  ),
  'delegate_collect': AgentToolCatalogEntry(
    name: 'delegate_collect',
    risk: ToolRisk.readOnly,
    summary: 'Collect helper sub-agent results, or the reason one failed',
  ),
  'delegate_cancel': AgentToolCatalogEntry(
    name: 'delegate_cancel',
    risk: ToolRisk.readOnly,
    summary: 'Cancel helper sub-agents by id, or every helper',
  ),
};

/// Whether [name] is one of the Dart-local delegation tools.
///
/// Named distinctly from `local_agent_tools.dart`'s `isLocalAgentToolName`
/// (same answer, different table) so a file may import both without an
/// ambiguous-import error.
bool isLocalAgentCatalogName(String name) => LOCAL_AGENT_TOOLS.containsKey(name);

/// All canonical tool names, in catalogue order.
List<String> get kCanonicalToolNames => kAgentToolCatalog.keys.toList();

/// Risk tier for [name]; unknown tools fail closed as [ToolRisk.highRisk].
///
/// The canonical catalogue wins; the Dart-local delegation tools are
/// classified from [LOCAL_AGENT_TOOLS] so they read as [ToolRisk.readOnly]
/// without ever being counted as canonical.
ToolRisk classifyToolRisk(String name) {
  final entry = kAgentToolCatalog[name] ?? LOCAL_AGENT_TOOLS[name];
  return entry?.risk ?? ToolRisk.highRisk;
}

/// Whether [name] is one of the canonical tools.
bool isCanonicalToolName(String name) => kAgentToolCatalog.containsKey(name);

/// Human-readable one-line description of what [name] does.
String describeTool(String name) {
  final entry = kAgentToolCatalog[name] ?? LOCAL_AGENT_TOOLS[name];
  if (entry != null) return entry.summary;
  return 'Unknown tool "$name"';
}

/// Whether a tool name is safe to run without asking the user.
bool toolNeedsApproval(String name) => classifyToolRisk(name).requiresApproval;

/// Maximum length of an approval preview string.
const int kApprovalPreviewMaxLength = 400;

/// Argument names whose values must never be shown or logged.
const List<String> kSensitiveArgumentKeys = [
  'apikey',
  'api_key',
  'authorization',
  'cookie',
  'credential',
  'credentials',
  'passphrase',
  'password',
  'passwd',
  'pwd',
  'secret',
  'session',
  'token',
];

/// Whether [key] looks like it carries a secret value.
bool isSensitiveArgumentKey(String key) {
  final normalized = key.toLowerCase().replaceAll(RegExp(r'[\s\-]'), '_');
  final collapsed = normalized.replaceAll('_', '');
  for (final sensitive in kSensitiveArgumentKeys) {
    if (collapsed.contains(sensitive.replaceAll('_', ''))) return true;
  }
  return false;
}

/// Replaces secret-looking substrings inside free text.
///
/// This is deliberately pattern based: it cannot know every secret, but it
/// catches the shapes that realistically leak (bearer tokens, `api_key=…`
/// assignments, `sk-…` style keys and long hex/base64 blobs).
String redactSecrets(String input) {
  var out = input;
  // `eyJ...`-style JWTs and `sk-...` / `ghp_...` style provider keys.
  out = out.replaceAll(
    RegExp(r'\b(?:sk|pk|rk)-[A-Za-z0-9_\-]{12,}'),
    '[redacted]',
  );
  out = out.replaceAll(
    RegExp(r'\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]*'),
    '[redacted]',
  );
  out = out.replaceAll(
    RegExp(r'\bgh[pousr]_[A-Za-z0-9]{16,}'),
    '[redacted]',
  );
  // `Authorization: Bearer <token>` / `Bearer <token>`.
  out = out.replaceAll(
    RegExp(
      r'\b(bearer|token|basic)\s+[A-Za-z0-9._\-+/=]{6,}',
      caseSensitive: false,
    ),
    '[redacted]',
  );
  // Quoted keys, as JSON (`"token":"value"`) or single-quoted
  // (`'api_key': 'value'`). Runs before the bare-key rule because a quote
  // between key and colon defeats that rule.
  out = out.replaceAllMapped(
    RegExp(
      r'''(["'])([A-Za-z0-9_\-]*(?:key|token|secret|password|passwd|passphrase|credential|cookie|session)[A-Za-z0-9_\-]*)\1(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;]+)''',
      caseSensitive: false,
    ),
    (match) {
      final quote = match.group(1) ?? '';
      final key = match.group(2) ?? '';
      final separator = match.group(3) ?? ':';
      final value = match.group(4) ?? '';
      final valueQuote = value.startsWith('"')
          ? '"'
          : value.startsWith("'")
          ? "'"
          : '';
      return '$quote$key$quote$separator$valueQuote[redacted]$valueQuote';
    },
  );
  // Bare `KEY=value`, `password: value`, `--token value`. The trailing value
  // class excludes quotes so a redaction inside a JSON string literal cannot
  // swallow the closing quote and break the preview's shape.
  final bareKeyAssignment = RegExp(
    r'\b([A-Za-z0-9_\-]*(?:key|token|secret|password|passwd|passphrase|credential|cookie|session)[A-Za-z0-9_\-]*)'
    r'\s*[:=]\s*'
    '("[^"]*"|\'[^\']*\'|[^\\s,;"\']+)',
    caseSensitive: false,
  );
  out = out.replaceAllMapped(
    bareKeyAssignment,
    (match) => '${match.group(1)}=[redacted]',
  );
  // Long opaque hex / base64-ish blobs.
  out = out.replaceAll(
    RegExp(r'\b[A-Fa-f0-9]{32,}\b'),
    '[redacted]',
  );
  out = out.replaceAllMapped(
    RegExp(r'\b[A-Za-z0-9+/]{40,}={0,2}'),
    (match) => match.group(0)!.contains(RegExp(r'[0-9]')) &&
            match.group(0)!.contains(RegExp(r'[A-Za-z]'))
        ? '[redacted]'
        : match.group(0)!,
  );
  return out;
}

/// Collapses whitespace and truncates [input] to [maxLength] characters.
String truncateForPreview(String input, {int maxLength = kApprovalPreviewMaxLength}) {
  final compact = input.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (compact.length <= maxLength) return compact;
  return '${compact.substring(0, maxLength)}…';
}

/// Tool names whose typed text must never appear on an approval card.
///
/// `browser_type_text` types into a live web page; the approval card may say
/// how much text will be typed, never what it is.
const Set<String> kOpaqueTextToolNames = {'browser_type_text'};

/// Argument keys whose value is never rendered on an approval card, per tool.
///
/// `toolforge_create` takes model-authored Python source: the card may say how
/// many characters will be written, never dump the code itself, and the source
/// never appears in a preview, summary or audit line.
const Map<String, Set<String>> kOpaqueArgumentKeysByTool = {
  'toolforge_create': {'python_code'},
};

/// Redacted, bounded preview of a tool call's arguments for the approval card.
///
/// Sensitive keys are replaced wholesale, every remaining string value is
/// scrubbed of secret-looking patterns, and the whole preview is truncated.
/// When [toolName] is one of [kOpaqueTextToolNames] the typed text is replaced
/// by a character count so the card never reveals what will be typed.
String buildArgumentsPreview(
  Map<String, Object?> arguments, {
  int maxLength = kApprovalPreviewMaxLength,
  String? toolName,
}) {
  if (arguments.isEmpty) return '(no arguments)';
  final opaqueText = toolName != null && kOpaqueTextToolNames.contains(toolName);
  final opaqueKeys = toolName == null
      ? const <String>{}
      : (kOpaqueArgumentKeysByTool[toolName] ?? const <String>{});
  final redacted = <String, Object?>{};
  for (final entry in arguments.entries) {
    if (isSensitiveArgumentKey(entry.key)) {
      redacted[entry.key] = '[redacted]';
      continue;
    }
    if (opaqueKeys.contains(entry.key)) {
      redacted[entry.key] = _typedTextPlaceholder(entry.value);
      continue;
    }
    if (opaqueText && entry.key.toLowerCase() == 'text') {
      redacted[entry.key] = _typedTextPlaceholder(entry.value);
      continue;
    }
    redacted[entry.key] = _redactValue(entry.value);
  }
  String rendered;
  try {
    rendered = jsonEncode(redacted);
  } catch (_) {
    rendered = redacted.toString();
  }
  return truncateForPreview(redactSecrets(rendered), maxLength: maxLength);
}

String _typedTextPlaceholder(Object? value) {
  final length = value is String ? value.length : 0;
  return '[hidden text: $length characters]';
}

/// Short, redacted, human-facing one-liner for a tool call.
///
/// Prefers a salient argument (a path, a command) when there is one, and falls
/// back to the full redacted argument preview. For [kOpaqueTextToolNames] the
/// typed text is replaced by a character count.
String buildToolCallSummary(AgentToolCall call) {
  final description = describeTool(call.name);
  if (kOpaqueTextToolNames.contains(call.name)) {
    return truncateForPreview(
      '$description — ${describeOpaqueTypedText(call)}',
      maxLength: 200,
    );
  }
  final salient = _salientArgument(call.arguments);
  if (salient == null) return description;
  return truncateForPreview(
    '$description — ${redactSecrets(salient)}',
    maxLength: 200,
  );
}

/// Bounded, provenance-preserving description of what a tool call will type.
///
/// Used by approval cards for [kOpaqueTextToolNames] so the human sees the
/// size of the action without the text itself.
String describeOpaqueTypedText(AgentToolCall call) {
  final rawText = call.arguments['text'];
  final length = rawText is String ? rawText.length : 0;
  return '$length characters of hidden text';
}

Object? _redactValue(Object? value) {
  if (value is String) {
    return truncateForPreview(redactSecrets(value), maxLength: 160);
  }
  if (value is Map) {
    return {
      for (final entry in value.entries)
        if (isSensitiveArgumentKey('${entry.key}'))
          '${entry.key}': '[redacted]'
        else
          '${entry.key}': _redactValue(entry.value),
    };
  }
  if (value is List) {
    return [for (final item in value) _redactValue(item)];
  }
  return value;
}

String? _salientArgument(Map<String, Object?> arguments) {
  const keysByPriority = [
    'command',
    'path',
    'source',
    'destination',
    'target',
    'query',
    'pattern',
    'text',
    'name',
  ];
  for (final key in keysByPriority) {
    final value = arguments[key];
    if (isSensitiveArgumentKey(key)) continue;
    if (value is String && value.trim().isNotEmpty) {
      return truncateForPreview(value, maxLength: 160);
    }
  }
  for (final entry in arguments.entries) {
    if (isSensitiveArgumentKey(entry.key)) continue;
    final value = entry.value;
    if (value is String && value.trim().isNotEmpty) {
      return truncateForPreview(value, maxLength: 160);
    }
  }
  return null;
}

/// Environment variable that overrides the daemon's allowed roots.
const String kAllowedRootsEnvVar = 'GERALD_ALLOWED_ROOTS';

/// Environment variable that overrides the Python interpreter used to launch
/// the MCP daemon.
const String kPythonEnvVar = 'GERALD_PYTHON';

/// Builds the default allowed-root list for the MCP daemon.
///
/// Mirrors the Python policy defaults: a Gerald work folder plus the ordinary
/// user folders, skipping any that do not exist on this machine. When
/// [override] (or `GERALD_ALLOWED_ROOTS` in [environment]) is non-empty the
/// override wins, because the daemon honours the same variable.
List<String> resolveAllowedRoots({
  Map<String, String>? environment,
  List<String>? override,
}) {
  final env = environment ?? Platform.environment;
  if (override != null && override.isNotEmpty) {
    return [
      for (final root in override)
        if (root.trim().isNotEmpty) root.trim(),
    ];
  }
  final rawEnv = env[kAllowedRootsEnvVar];
  if (rawEnv != null && rawEnv.trim().isNotEmpty) {
    // Windows path list separator (`;`) plus newlines, so the same value is
    // parsed identically on every host and a drive colon never splits a path.
    final parts = rawEnv
        .split(RegExp(r';|\r?\n'))
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty)
        .toList();
    if (parts.isNotEmpty) return parts;
  }
  return defaultAllowedRoots(homeDirectory: _homeFrom(env));
}

/// Pure default-root builder so tests never touch the real filesystem.
List<String> defaultAllowedRoots({required String homeDirectory}) {
  final home = homeDirectory.replaceAll('\\', '/').replaceAll(
    RegExp(r'/+$'),
    '',
  );
  if (home.isEmpty) return const [];
  const folders = [
    'GeraldWork',
    'Desktop',
    'Documents',
    'Downloads',
    'Gerald-ai',
  ];
  return [for (final folder in folders) '$home/$folder'];
}

String _homeFrom(Map<String, String> environment) {
  if (Platform.isWindows) {
    final profile = environment['USERPROFILE'];
    if (profile != null && profile.trim().isNotEmpty) return profile.trim();
  }
  final home = environment['HOME'];
  if (home != null && home.trim().isNotEmpty) return home.trim();
  final drive = environment['HOMEDRIVE'];
  final path = environment['HOMEPATH'];
  if (drive != null && path != null) return '$drive$path';
  return '';
}
