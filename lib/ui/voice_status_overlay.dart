import 'package:material_ui/material_ui.dart';

import '../voice/voice_conversation_controller.dart';

/// Temporary voice feedback bubble shown only while the voice loop is active.
///
/// The normal overlay remains model-only; this panel appears only for
/// listening/thinking/speaking/error states so the user can tell what Gerald
/// heard and what stage the voice pipeline is in. While a local tool runs, the
/// controller's [VoiceConversationController.toolActivity] line is shown here
/// as well (the phase enum is intentionally **not** widened, so this overlay
/// keeps its existing phase switch).
///
/// This panel stays pointer-transparent (`IgnorePointer`): the only clickable
/// surface in Gerald is `ToolApprovalOverlay`, which is mounted separately.
class VoiceStatusOverlay extends StatelessWidget {
  const VoiceStatusOverlay({super.key, required this.controller});

  final VoiceConversationController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final toolActivity = controller.toolActivity.trim();
        if (controller.phase == VoicePhase.idle && toolActivity.isEmpty) {
          return const SizedBox.shrink();
        }
        final style = controller.phase == VoicePhase.idle
            ? _StatusStyle.tool
            : _StatusStyle.forPhase(
                controller.phase,
                thinkingTitle: controller.thinkingStatusTitle,
              );
        final transcript = controller.transcript.trim();
        final assistant = controller.assistantText.trim();
        final error = controller.errorMessage.trim();
        return IgnorePointer(
          child: Container(
            width: 320,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xE6101420),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: style.color.withValues(alpha: 0.45)),
              boxShadow: [
                BoxShadow(
                  color: style.color.withValues(alpha: 0.22),
                  blurRadius: 16,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: Column(
              // The assistant block is sized explicitly in both renderings, so
              // the panel must not be allowed to grow/shrink with its text.
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(style.icon, size: 16, color: style.color),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        style.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: style.color,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ),
                  ],
                ),
                if (toolActivity.isNotEmpty) ...[
                  const SizedBox(height: 7),
                  Row(
                    children: [
                      const Icon(
                        Icons.build_circle_outlined,
                        size: 13,
                        color: Color(0xFF65E8FF),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          toolActivity,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFF9FE7FF),
                            fontSize: 11,
                            height: 1.25,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (transcript.isNotEmpty) ...[
                  const SizedBox(height: 7),
                  Text(
                    transcript,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFE9F3FF),
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                ],
                if (assistant.isNotEmpty) ...[
                  const SizedBox(height: 7),
                  _AssistantScrollText(
                    text: assistant,
                    progress: controller.phase == VoicePhase.speaking
                        ? controller.speechProgress
                        : 0,
                    // Duration unknown (never reported / zero) keeps today's
                    // static 3-line rendering: never divide by zero, never
                    // animate against an unknown total.
                    scrolling:
                        controller.phase == VoicePhase.speaking &&
                        controller.speechDuration > Duration.zero,
                  ),
                ],
                if (error.isNotEmpty) ...[
                  const SizedBox(height: 7),
                  Text(
                    error,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFFB1BC),
                      fontSize: 11,
                      height: 1.25,
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// The assistant reply block: a static 3-line clip normally, and a
/// fixed-height auto-scrolling region while Gerald is speaking.
///
/// The box keeps the exact same footprint either way — [kAssistantLineHeight]
/// × [kAssistantVisibleLines] (11 px font at 1.25 line height, three lines,
/// the same visual height the previous `maxLines: 3` Text occupied). Only the
/// text inside moves: the reply scrolls downward in step with TTS playback
/// progress so the user reads complete sentences as they are spoken.
class _AssistantScrollText extends StatefulWidget {
  const _AssistantScrollText({
    required this.text,
    required this.progress,
    required this.scrolling,
  });

  final String text;

  /// Playback fraction in `0..1` (already clamped by the controller).
  final double progress;

  /// True only while speaking with a known, positive duration.
  final bool scrolling;

  @override
  State<_AssistantScrollText> createState() => _AssistantScrollTextState();
}

/// Font size 11 at line height 1.25 → 13.75 logical pixels per line.
const double kAssistantLineHeight = 11 * 1.25;

/// The reply block always shows exactly three lines' worth of height, matching
/// the visual tier of the previous `maxLines: 3` assistant text.
const int kAssistantVisibleLines = 3;

/// Fixed height of the assistant block, identical in the static and scrolling
/// rendering so the panel never resizes when speaking starts or ends.
const double kAssistantBlockHeight =
    kAssistantLineHeight * kAssistantVisibleLines;

const TextStyle _assistantTextStyle = TextStyle(
  color: Color(0xFFB9D8FF),
  fontSize: 11,
  height: 1.25,
);

class _AssistantScrollTextState extends State<_AssistantScrollText> {
  final ScrollController _scrollController = ScrollController();

  @override
  void didUpdateWidget(covariant _AssistantScrollText oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A brand-new reply must start at the top, never inherit the previous
    // turn's scroll offset.
    if (oldWidget.text != widget.text) {
      _resetOffset();
    }
    // build() runs right after this, and it applies the current progress.
  }

  void _resetOffset() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      if (_scrollController.offset == 0) return;
      _scrollController.jumpTo(0);
    });
  }

  /// Applies the playback fraction post-frame: `maxScrollExtent` is only valid
  /// after layout, so a synchronous read during build would throw or use a
  /// stale extent.
  void _applyProgress() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      final extent = position.maxScrollExtent;
      if (extent <= 0) return;
      final fraction = widget.progress.clamp(0.0, 1.0).toDouble();
      final target = extent * fraction;
      if ((target - position.pixels).abs() < 0.5) return;
      _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.linear,
      );
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.scrolling) {
      // Unchanged from before: static 3-line clip with an ellipsis.
      return Text(
        widget.text,
        maxLines: kAssistantVisibleLines,
        overflow: TextOverflow.ellipsis,
        style: _assistantTextStyle,
      );
    }
    if (widget.text.isNotEmpty) _applyProgress();
    return SizedBox(
      height: kAssistantBlockHeight,
      width: double.infinity,
      child: SingleChildScrollView(
        controller: _scrollController,
        // The panel is pointer-transparent (`IgnorePointer`); disabling drag
        // keeps the offset exclusively owned by playback progress.
        physics: const NeverScrollableScrollPhysics(),
        child: Text(widget.text, style: _assistantTextStyle),
      ),
    );
  }
}

class _StatusStyle {
  const _StatusStyle(this.title, this.icon, this.color);

  final String title;
  final IconData icon;
  final Color color;

  /// Used only when there is no voice phase but a tool is still reported as
  /// active (e.g. the loop is running outside the thinking phase).
  static const _StatusStyle tool = _StatusStyle(
    'Using local tools…',
    Icons.terminal_rounded,
    Color(0xFF65E8FF),
  );

  static _StatusStyle forPhase(
    VoicePhase phase, {
    String thinkingTitle = '',
  }) {
    return switch (phase) {
      VoicePhase.listening => const _StatusStyle(
          'Listening · press Caps Lock again to send',
          Icons.mic_rounded,
          Color(0xFF65E8FF),
        ),
      VoicePhase.thinking => _StatusStyle(
          // The model is whatever the controller resolved (main provider, or
          // the realtime delegation brain): never a hardcoded name.
          thinkingTitle.isEmpty
              ? 'Thinking…'
              : thinkingTitle,
          Icons.psychology_rounded,
          const Color(0xFFC99BFF),
        ),
      VoicePhase.speaking => const _StatusStyle(
          'Speaking…',
          Icons.volume_up_rounded,
          Color(0xFF86F2A5),
        ),
      VoicePhase.error => const _StatusStyle(
          'Voice error',
          Icons.error_outline_rounded,
          Color(0xFFFF7286),
        ),
      VoicePhase.idle => _StatusStyle.tool,
    };
  }
}
