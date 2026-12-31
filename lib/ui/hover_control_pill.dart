import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Visual state snapshot consumed by [HoverControlPill].
class ControlPillModel {
  const ControlPillModel({
    required this.spinning,
    required this.roaming,
    required this.alwaysOnTop,
    required this.studioBackdrop,
  });

  final bool spinning;
  final bool roaming;
  final bool alwaysOnTop;
  final bool studioBackdrop;
}

/// Futuristic dark-glass control pill that fades in on hover over the
/// companion window and fades out ~0.9 s after the pointer leaves.
class HoverControlPill extends StatefulWidget {
  const HoverControlPill({
    super.key,
    required this.model,
    required this.visible,
    required this.onToggleSpinning,
    required this.onToggleRoaming,
    required this.onToggleAlwaysOnTop,
    required this.onToggleStudioBackdrop,
    required this.onResetPosition,
    required this.onQuit,
    this.onHoverChanged,
  });

  final ControlPillModel model;

  /// Whether the pill should be shown (typically driven by window hover).
  final bool visible;

  final VoidCallback onToggleSpinning;
  final VoidCallback onToggleRoaming;
  final VoidCallback onToggleAlwaysOnTop;
  final VoidCallback onToggleStudioBackdrop;
  final VoidCallback onResetPosition;
  final VoidCallback onQuit;

  /// Optional pointer-hover reporting so the shell can keep the pill open
  /// while the pointer sits on the pill itself.
  final ValueChanged<bool>? onHoverChanged;

  @override
  State<HoverControlPill> createState() => _HoverControlPillState();
}

class _HoverControlPillState extends State<HoverControlPill> {
  static const Color _accent = Color(0xFF59E1FF);
  static const Color _accentSoft = Color(0x3359E1FF);

  bool _pointerOnPill = false;
  Timer? _hideTimer;
  bool _shown = false;

  bool get _effectiveVisible => widget.visible || _pointerOnPill;

  @override
  void didUpdateWidget(covariant HoverControlPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible) {
      _syncVisibility();
    }
  }

  void _syncVisibility() {
    _hideTimer?.cancel();
    if (_effectiveVisible) {
      if (!_shown) setState(() => _shown = true);
    } else {
      _hideTimer = Timer(const Duration(milliseconds: 900), () {
        if (!mounted || _effectiveVisible) return;
        setState(() => _shown = false);
      });
    }
  }

  void _setPointerOnPill(bool value) {
    if (_pointerOnPill == value) return;
    _pointerOnPill = value;
    widget.onHoverChanged?.call(value);
    _syncVisibility();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !_shown && !_effectiveVisible,
      child: MouseRegion(
        opaque: false,
        onEnter: (_) => _setPointerOnPill(true),
        onExit: (_) => _setPointerOnPill(false),
        child: AnimatedSlide(
          offset: _shown ? Offset.zero : const Offset(0, 0.35),
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          child: AnimatedOpacity(
            opacity: _shown ? 1 : 0,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            child: _buildPill(),
          ),
        ),
      ),
    );
  }

  Widget _buildPill() {
    final model = widget.model;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xF21A2030), Color(0xF20D111C)],
        ),
        border: Border.all(color: const Color(0x3359E1FF), width: 1),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 18,
            offset: Offset(0, 6),
          ),
          BoxShadow(color: Color(0x2259E1FF), blurRadius: 12, spreadRadius: 1),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PillButton(
            icon: model.spinning ? Icons.pause_rounded : Icons.play_arrow_rounded,
            tooltip: model.spinning ? 'Pause spin  ·  Space' : 'Resume spin  ·  Space',
            active: model.spinning,
            accent: _accent,
            accentSoft: _accentSoft,
            onTap: widget.onToggleSpinning,
          ),
          _PillButton(
            icon: Icons.directions_walk_rounded,
            tooltip: model.roaming ? 'Stop roaming  ·  R' : 'Roam desktop  ·  R',
            active: model.roaming,
            accent: _accent,
            accentSoft: _accentSoft,
            onTap: widget.onToggleRoaming,
          ),
          _PillButton(
            icon: model.alwaysOnTop ? Icons.push_pin_rounded : Icons.push_pin_outlined,
            tooltip: model.alwaysOnTop
                ? 'Always on top: on  ·  T'
                : 'Always on top: off  ·  T',
            active: model.alwaysOnTop,
            accent: _accent,
            accentSoft: _accentSoft,
            onTap: widget.onToggleAlwaysOnTop,
          ),
          _PillButton(
            icon: model.studioBackdrop
                ? Icons.wallpaper_rounded
                : Icons.blur_on_rounded,
            tooltip: model.studioBackdrop
                ? 'Studio Card: on  ·  P'
                : 'Transparent overlay  ·  P',
            active: model.studioBackdrop,
            accent: _accent,
            accentSoft: _accentSoft,
            onTap: widget.onToggleStudioBackdrop,
          ),
          _PillButton(
            icon: Icons.south_east_rounded,
            tooltip: 'Reset to bottom-right',
            active: false,
            accent: _accent,
            accentSoft: _accentSoft,
            onTap: widget.onResetPosition,
          ),
          Container(
            width: 1,
            height: 22,
            margin: const EdgeInsets.symmetric(horizontal: 4),
            color: const Color(0x33FFFFFF),
          ),
          _PillButton(
            icon: Icons.power_settings_new_rounded,
            tooltip: 'Quit Gerald  ·  Esc / Ctrl+Q',
            active: false,
            accent: const Color(0xFFFF6B81),
            accentSoft: const Color(0x33FF6B81),
            onTap: widget.onQuit,
          ),
        ],
      ),
    );
  }
}

class _PillButton extends StatefulWidget {
  const _PillButton({
    required this.icon,
    required this.tooltip,
    required this.active,
    required this.accent,
    required this.accentSoft,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool active;
  final Color accent;
  final Color accentSoft;
  final VoidCallback onTap;

  @override
  State<_PillButton> createState() => _PillButtonState();
}

class _PillButtonState extends State<_PillButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.active;
    final bg = active
        ? widget.accentSoft
        : _hovered
        ? const Color(0x22FFFFFF)
        : Colors.transparent;
    final fg = active
        ? widget.accent
        : _hovered
        ? Colors.white
        : const Color(0xCCB8C4DC);

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 350),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: bg,
              border: Border.all(
                color: active ? widget.accent.withValues(alpha: 0.65) : bg,
                width: 1,
              ),
            ),
            child: Icon(widget.icon, size: 18, color: fg),
          ),
        ),
      ),
    );
  }
}
