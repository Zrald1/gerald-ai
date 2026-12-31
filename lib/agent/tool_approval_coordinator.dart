import 'dart:async';

import 'package:flutter/foundation.dart';

import 'tool_models.dart';
import 'tool_policy.dart';

/// A request for the user's explicit permission to run one tool call.
class ToolApprovalRequest {
  const ToolApprovalRequest({
    required this.call,
    required this.risk,
    required this.summary,
    required this.argumentsPreview,
  });

  /// Builds a request whose display strings are already redacted and bounded.
  factory ToolApprovalRequest.forCall({
    required AgentToolCall call,
    ToolRisk? risk,
    String? summary,
    String? argumentsPreview,
  }) {
    return ToolApprovalRequest(
      call: call,
      risk: risk ?? classifyToolRisk(call.name),
      summary: summary ?? buildToolCallSummary(call),
      argumentsPreview:
          argumentsPreview ??
          buildArgumentsPreview(call.arguments, toolName: call.name),
    );
  }

  final AgentToolCall call;
  final ToolRisk risk;
  final String summary;
  final String argumentsPreview;

  @override
  String toString() =>
      'ToolApprovalRequest(${call.name}, ${risk.name}, ${call.id})';
}

/// Serialises approval prompts so at most one is on screen at a time.
///
/// Contract:
///  * exactly one [activeRequest] is visible;
///  * concurrent requests queue in FIFO order and are promoted when the active
///    one resolves;
///  * an unanswered request times out after [timeout] and is **denied**;
///  * every promise of approval is answered with a [ToolApprovalRequest] the
///    UI renders — nothing a model says can approve itself;
///  * the only exception is an explicit user setting ([alwaysAllow]), which
///    answers immediately without showing a card.
class ToolApprovalCoordinator extends ChangeNotifier {
  ToolApprovalCoordinator({
    this.timeout = const Duration(seconds: 60),
    bool alwaysAllow = false,
  }) : _alwaysAllow = alwaysAllow;

  /// How long a request may stay unanswered before it defaults to deny.
  final Duration timeout;

  final List<_PendingApproval> _queue = [];
  _PendingApproval? _active;
  bool _alwaysAllow;

  /// Whether every request is currently approved without asking the user.
  ///
  /// This mirrors the user's persisted `Always allow tool actions` setting;
  /// when false (the default) every high-risk call still shows the card.
  bool get alwaysAllow => _alwaysAllow;

  /// Enables/disables automatic approval.
  ///
  /// Turning it on immediately approves the active request and everything
  /// queued behind it, so no caller is left waiting on a card that will never
  /// be shown. Turning it off restores the normal prompting path; a request
  /// already answered stays answered.
  set alwaysAllow(bool value) {
    if (_alwaysAllow == value) return;
    _alwaysAllow = value;
    if (value) {
      _approvePending();
    } else {
      _notifySafely();
    }
  }

  /// The request the UI should show right now, or null when nothing is pending.
  ToolApprovalRequest? get activeRequest => _active?.request;

  /// Whether an approval is currently awaiting the user.
  bool get hasPendingRequest => _active != null;

  /// Number of queued (not yet shown) requests.
  int get queuedCount => _queue.length;

  /// Asks the user to approve [request].
  ///
  /// Completes with `true` only on an explicit [approve]; [deny], a timeout or
  /// [dispose] all complete with `false`. Never throws for a late or
  /// unexpected call.
  Future<bool> requestApproval(ToolApprovalRequest request) {
    // Always-allow is an explicit user setting: answer immediately and never
    // expose a card (so no active request can even race a decision).
    if (_alwaysAllow) return Future<bool>.value(true);
    final pending = _PendingApproval(_sanitize(request));
    if (_active == null) {
      _promote(pending);
    } else {
      _queue.add(pending);
    }
    return pending.completer.future;
  }

  /// Approves the currently active request, if any. Safe no-op otherwise.
  void approve() => _resolveActive(approved: true);

  /// Denies the currently active request, if any. Safe no-op otherwise.
  void deny() => _resolveActive(approved: false);

  /// Denies the active request and every queued one, then clears the queue.
  ///
  /// Used when the voice turn is cancelled or the app shuts down, so no
  /// waiting caller is left hanging.
  void denyAll() {
    // Drain everything at once: an active resolve would otherwise promote the
    // next queued request and leave it waiting on its own timeout.
    final pending = <_PendingApproval>[];
    final active = _active;
    _active = null;
    if (active != null) pending.add(active);
    pending.addAll(_queue);
    _queue.clear();
    for (final item in pending) {
      item.cancel();
      _complete(item, false);
    }
    if (pending.isNotEmpty) _notifySafely();
  }

  /// Approves the active request and every queued one, then clears the queue.
  ///
  /// Used when the user switches `Always allow tool actions` on: anything
  /// already waiting on the card is approved instead of left hanging or
  /// denied. A no-op when nothing is pending.
  void _approvePending() {
    final pending = <_PendingApproval>[];
    final active = _active;
    _active = null;
    if (active != null) pending.add(active);
    pending.addAll(_queue);
    _queue.clear();
    for (final item in pending) {
      item.cancel();
      _complete(item, true);
    }
    _notifySafely();
  }

  bool _disposed = false;

  /// Notifies listeners unless the coordinator is already torn down; a
  /// timeout firing after dispose must not throw into the timer zone.
  void _notifySafely() {
    if (_disposed) return;
    notifyListeners();
  }

  void _resolveActive({required bool approved}) {
    final pending = _active;
    if (pending == null) return;
    pending.cancel();
    _active = null;
    _complete(pending, approved);
    if (_queue.isNotEmpty) {
      _promote(_queue.removeAt(0));
    } else {
      _notifySafely();
    }
  }

  void _promote(_PendingApproval pending) {
    _active = pending;
    pending.startTimeout(timeout, () => _onTimeout(pending));
    _notifySafely();
  }

  void _onTimeout(_PendingApproval pending) {
    // Deny by default: an unanswered prompt is never an approval.
    if (!identical(pending, _active)) {
      pending.cancel();
      _complete(pending, false);
      return;
    }
    _resolveActive(approved: false);
  }

  void _complete(_PendingApproval pending, bool approved) {
    if (!pending.completer.isCompleted) pending.completer.complete(approved);
  }

  /// Re-redacts a request so nothing secret can reach the UI even if a caller
  /// hand-built the request with raw strings.
  ToolApprovalRequest _sanitize(ToolApprovalRequest request) {
    return ToolApprovalRequest(
      call: request.call,
      risk: request.risk,
      summary: truncateForPreview(redactSecrets(request.summary), maxLength: 200),
      argumentsPreview: truncateForPreview(
        redactSecrets(request.argumentsPreview),
      ),
    );
  }

  @override
  void dispose() {
    denyAll();
    _disposed = true;
    super.dispose();
  }
}

class _PendingApproval {
  _PendingApproval(this.request);

  final ToolApprovalRequest request;
  final Completer<bool> completer = Completer<bool>();
  Timer? _timer;

  void startTimeout(Duration timeout, void Function() onTimeout) {
    _timer?.cancel();
    _timer = Timer(timeout, onTimeout);
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}
