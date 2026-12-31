import 'package:material_ui/material_ui.dart';

import '../agent/tool_approval_coordinator.dart';
import '../agent/tool_models.dart';

/// Compact, **interactive** approval card for a high-risk tool call.
///
/// The overlay window is only 360x420 logical pixels and every other surface
/// in Gerald ignores the pointer so the desktop stays usable. This card is the
/// one exception: it is clickable (never wrapped in an `IgnorePointer`) because
/// the human — not the model — decides whether a destructive tool may run.
///
/// It binds to [ToolApprovalCoordinator.activeRequest]: when no request is
/// pending it paints nothing at all, so the normal model-only overlay is
/// unchanged.
class ToolApprovalOverlay extends StatelessWidget {
  const ToolApprovalOverlay({super.key, required this.coordinator});

  final ToolApprovalCoordinator coordinator;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: coordinator,
      builder: (context, _) {
        final request = coordinator.activeRequest;
        if (request == null) return const SizedBox.shrink();
        return _ApprovalCard(
          request: request,
          onAllow: coordinator.approve,
          onDeny: coordinator.deny,
        );
      },
    );
  }
}

class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({
    required this.request,
    required this.onAllow,
    required this.onDeny,
  });

  final ToolApprovalRequest request;
  final VoidCallback onAllow;
  final VoidCallback onDeny;

  @override
  Widget build(BuildContext context) {
    final risk = _RiskStyle.forRisk(request.risk);
    final toolName = request.call.name.trim().isEmpty
        ? 'unknown tool'
        : request.call.name.trim();
    final summary = request.summary.trim();
    final preview = _redactArguments(request.argumentsPreview);

    return Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xF4101522),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: risk.color.withValues(alpha: 0.65)),
          boxShadow: [
            BoxShadow(
              color: risk.color.withValues(alpha: 0.28),
              blurRadius: 18,
              spreadRadius: 1,
            ),
            const BoxShadow(
              color: Color(0xAA000000),
              blurRadius: 16,
              offset: Offset(0, 6),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _RiskBadge(style: risk),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    toolName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFE9F3FF),
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ],
            ),
            if (summary.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                summary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Color(0xFFB9D8FF),
                  fontSize: 11,
                  height: 1.25,
                ),
              ),
            ],
            if (preview.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0x66101926),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0x334E6B86)),
                ),
                child: ConstrainedBox(
                  // Keep the buttons pinned near the bottom of the 360x420
                  // window: long commands/arguments scroll inside this box.
                  constraints: const BoxConstraints(maxHeight: 72),
                  child: SingleChildScrollView(
                    child: Text(
                      preview,
                      style: const TextStyle(
                        color: Color(0xFFD7E6F5),
                        fontSize: 10.5,
                        height: 1.3,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: onDeny,
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      foregroundColor: const Color(0xFFFFB1BC),
                      side: const BorderSide(color: Color(0x66FF7286)),
                    ),
                    child: const Text('Deny'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton(
                    onPressed: onAllow,
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      backgroundColor: const Color(0xFF2E7DFF),
                      foregroundColor: const Color(0xFFFFFFFF),
                    ),
                    child: const Text('Allow once'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              'Esc denies · approval expires on its own',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Color(0xFF7E93A8), fontSize: 9.5),
            ),
          ],
        ),
      ),
    );
  }
}

class _RiskBadge extends StatelessWidget {
  const _RiskBadge({required this.style});

  final _RiskStyle style;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: style.color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: style.color.withValues(alpha: 0.7)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(style.icon, size: 11, color: style.color),
          const SizedBox(width: 4),
          Text(
            style.label,
            style: TextStyle(
              color: style.color,
              fontSize: 9.5,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.4,
            ),
          ),
        ],
      ),
    );
  }
}

class _RiskStyle {
  const _RiskStyle(this.label, this.color, this.icon);

  final String label;
  final Color color;
  final IconData icon;

  static _RiskStyle forRisk(ToolRisk risk) {
    return switch (risk) {
      ToolRisk.readOnly => const _RiskStyle(
        'READ ONLY',
        Color(0xFF86F2A5),
        Icons.visibility_rounded,
      ),
      ToolRisk.guardedWrite => const _RiskStyle(
        'WRITE',
        Color(0xFFFFD166),
        Icons.edit_rounded,
      ),
      ToolRisk.highRisk => const _RiskStyle(
        'HIGH RISK',
        Color(0xFFFF7286),
        Icons.warning_amber_rounded,
      ),
    };
  }
}

/// Defense in depth: the coordinator already redacts the preview, but the card
/// never trusts its input blindly. Secret-looking key/value pairs are masked
/// and long opaque blobs (tokens, base64 payloads) are truncated before they
/// can be painted anywhere on screen.
String _redactArguments(String raw) {
  var text = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.isEmpty) return '';

  text = text.replaceAllMapped(
    RegExp(
      r'''(["']?(?:[A-Za-z0-9]+[_-])*(?:key|token|secret|password|passwd|pwd|credential)[A-Za-z0-9_-]*["']?\s*[:=]\s*["']?)([^"',}\s]+)''',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}•••',
  );
  text = text.replaceAllMapped(
    RegExp(r'[A-Za-z0-9+/=_\-]{32,}'),
    (match) {
      final value = match.group(0)!;
      return '${value.substring(0, 6)}…(${value.length} chars)';
    },
  );

  const maxChars = 600;
  if (text.length > maxChars) {
    return '${text.substring(0, maxChars)}…';
  }
  return text;
}
