import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_scene/scene.dart';

import '../agent/tool_visual_cue.dart';
import '../scene/gerald_scene_controller.dart';
import 'click_ripple.dart';
import '../window/viewport_hit_mask.dart';
import '../window/viewport_hit_mask_service.dart';

/// Renders the Gerald composition (the blue sphere paired with its purple
/// companion) inside a [SceneView] with **no chrome whatsoever**: nothing is
/// painted behind or around the models, so the only visible pixels are the glTF
/// contents themselves (the surrounding window area stays transparent).
///
/// The 3D work lives in [GeraldSceneController]; this widget only mounts it and
/// forwards the [spinning] toggle. Loading shows a bare spinner and failure
/// shows a compact retry affordance — both are the only cases where anything
/// besides the models is drawn.
class CompanionViewport extends StatefulWidget {
  const CompanionViewport({
    super.key,
    required this.spinning,
    this.toolCue,
    this.presenterMode,
    this.interactiveRegions,
    this.hitMaskService,
  });

  /// Screen-space (window-logical) rectangles of the interactive widgets
  /// painted above the viewport (approval card, settings panel, status).
  ///
  /// Everything inside them stays clickable; everything else outside the
  /// model footprint becomes per-pixel click-through. Optional so the viewport
  /// still works standalone (and in tests) with no extra regions.
  final ValueListenable<List<Rect>>? interactiveRegions;

  /// Sink for the computed hit mask. Defaults to a private service bound to
  /// the runner channel, so a production build gets per-pixel click-through
  /// without extra wiring; tests can inject a no-op or spy.
  final ViewportHitMaskService? hitMaskService;

  /// Whether the idle motion (diagonal tumble, orbital revolution, role
  /// interchange, bob and tilt) is running. Toggling it off eases the
  /// composition back to a neutral pose instead of freezing mid-lean.
  final ValueListenable<bool> spinning;

  /// Pointer gesture the agent tool layer is currently performing, or null when
  /// no pointer tool is running. Optional so the viewport still works in a
  /// voice-only build with no agent stack attached.
  final ValueListenable<ToolVisualCue?>? toolCue;

  /// Whether the window is currently acting as the small, click-through
  /// real-screen cursor presenter. When true the viewport shows only the 3D
  /// pointer (companion bodies hidden); when false the normal companion
  /// composition returns. Optional; defaults to "never presenting".
  final ValueListenable<bool>? presenterMode;

  @override
  State<CompanionViewport> createState() => _CompanionViewportState();
}

class _CompanionViewportState extends State<CompanionViewport> {
  GeraldSceneController _controller =
      GeraldSceneController(
        purpleAssetPath: 'assets/earth_planet.glb',
        planetMode: true,
      );

  /// Sink for the per-pixel click-through mask.
  late final ViewportHitMaskService _hitMask =
      widget.hitMaskService ?? ViewportHitMaskService();

  /// Logical size the `SceneView` renders into, from the last layout pass.
  Size _viewportSize = Size.zero;

  /// Minimum spacing between footprint-only mask pushes. The bodies move every
  /// frame, but a 1-2 px change in the silhouette is invisible to hit testing
  /// and a 10 Hz refresh keeps the runner's `WM_NCHITTEST` lookup current
  /// without a channel message per frame.
  static const Duration _maskRefreshInterval = Duration(milliseconds: 100);
  DateTime? _lastMaskPush;

  /// Structural part of the last pushed mask (everything except the footprint),
  /// so a region, size, mode or enabled change is pushed immediately.
  Object? _lastMaskStructure;

  @override
  void initState() {
    super.initState();
    _controller.spinning = widget.spinning.value;
    _controller.presenterMode = widget.presenterMode?.value ?? false;
    widget.spinning.addListener(_handleSpinningChanged);
    widget.presenterMode?.addListener(_handlePresenterModeChanged);
    widget.interactiveRegions?.addListener(_handleRegionsChanged);
    _attachCueListener();
    _startLoad();
  }

  @override
  void didUpdateWidget(covariant CompanionViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.spinning != widget.spinning) {
      oldWidget.spinning.removeListener(_handleSpinningChanged);
      widget.spinning.addListener(_handleSpinningChanged);
      _handleSpinningChanged();
    }
    if (oldWidget.presenterMode != widget.presenterMode) {
      oldWidget.presenterMode?.removeListener(_handlePresenterModeChanged);
      widget.presenterMode?.addListener(_handlePresenterModeChanged);
      _handlePresenterModeChanged();
    }
    if (oldWidget.toolCue != widget.toolCue) {
      oldWidget.toolCue?.removeListener(_handleCueChanged);
      _attachCueListener();
    }
    if (oldWidget.interactiveRegions != widget.interactiveRegions) {
      oldWidget.interactiveRegions?.removeListener(_handleRegionsChanged);
      widget.interactiveRegions?.addListener(_handleRegionsChanged);
      _handleRegionsChanged();
    }
    if (oldWidget.hitMaskService != widget.hitMaskService) {
      _lastMaskStructure = null;
      _handleRegionsChanged();
    }
  }

  @override
  void dispose() {
    widget.spinning.removeListener(_handleSpinningChanged);
    widget.presenterMode?.removeListener(_handlePresenterModeChanged);
    widget.toolCue?.removeListener(_handleCueChanged);
    widget.interactiveRegions?.removeListener(_handleRegionsChanged);
    // Hand the window back in its default (fully clickable) state before the
    // service disappears, so a rebuild never leaves the runner holding a stale
    // mask from a dead viewport.
    unawaited(_hitMask.clear());
    _controller.dispose();
    super.dispose();
  }

  void _handlePresenterModeChanged() {
    // Camera swap happens inside the controller; the SceneView picks up the
    // new camera on the next tick (camera is read via the controller getter),
    // so a rebuild is requested to hand the fresh camera to the SceneView.
    _controller.presenterMode = widget.presenterMode?.value ?? false;
    if (mounted) setState(() {});
  }

  void _attachCueListener() {
    final cue = widget.toolCue;
    if (cue == null) return;
    cue.addListener(_handleCueChanged);
    // Seed the current value so a cue emitted before the viewport mounted is
    // still shown.
    _controller.activeCue = cue.value;
  }

  void _handleSpinningChanged() {
    // Motion state is read inside the scene graph tick; no rebuild needed.
    _controller.spinning = widget.spinning.value;
  }

  void _handleCueChanged() {
    // Pointer state is also read inside the tick; no rebuild needed.
    _controller.activeCue = widget.toolCue?.value;
  }

  void _startLoad() {
    final controller = _controller;
    controller.addListener(_handleControllerChanged);
    controller.load();
  }

  void _handleControllerChanged() {
    if (!mounted) return;
    setState(() {});
    _pushHitMask(force: true);
  }

  /// A region/size/mode change is structural: push it right away rather than
  /// waiting for the footprint throttle.
  void _handleRegionsChanged() {
    if (!mounted) return;
    _pushHitMask(force: true);
  }

  /// Builds the current mask and pushes it to the runner.
  ///
  /// [force] bypasses the footprint throttle; structural changes always force
  /// because they alter behavior immediately (a panel opening must be
  /// clickable at once, and a hidden panel must stop blocking at once).
  void _pushHitMask({bool force = false}) {
    final presenter = widget.presenterMode?.value ?? false;
    // The presenter window is whole-window click-through through
    // `setIgnoreMouseEvents`; the per-pixel mask is disabled there so both
    // mechanisms can never fight over the same window.
    final size = _viewportSize;
    final regions = presenter
        ? const <Rect>[]
        : (widget.interactiveRegions?.value ?? const <Rect>[]);
    final footprint = presenter
        ? const <HitCircle>[]
        : _controller.hitFootprint(size);
    final mask = ViewportHitMask(
      enabled: !presenter,
      size: size,
      regions: List<Rect>.unmodifiable(regions),
      footprint: List<HitCircle>.unmodifiable(footprint),
    );

    final structure = Object.hash(
      mask.enabled,
      mask.size,
      Object.hashAll(mask.regions),
    );
    final now = DateTime.now();
    if (!force && structure == _lastMaskStructure) {
      final last = _lastMaskPush;
      if (last != null && now.difference(last) < _maskRefreshInterval) return;
    }
    _lastMaskStructure = structure;
    _lastMaskPush = now;
    unawaited(_hitMask.push(mask));
  }

  /// Rebuilds the scene from scratch after a failure.
  void _retry() {
    final old = _controller;
    old.removeListener(_handleControllerChanged);
    final fresh = GeraldSceneController(
        purpleAssetPath: 'assets/earth_planet.glb',
        planetMode: true,
      )
      ..spinning = widget.spinning.value
      ..presenterMode = widget.presenterMode?.value ?? false
      ..activeCue = widget.toolCue?.value;
    setState(() {
      _controller = fresh;
    });
    old.dispose();
    _startLoad();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final status = controller.status;

    return ClipRect(
      child: switch (status) {
        GeraldSceneStatus.failed => _ErrorState(
            message: controller.errorMessage ?? 'Unknown error',
            onRetry: _retry,
          ),
        GeraldSceneStatus.ready => _buildSceneView(controller),
        _ => const _LoadingState(),
      },
    );
  }

  Widget _buildSceneView(GeraldSceneController controller) {
    final camera = controller.camera;
    if (camera == null) {
      return const _LoadingState();
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        if (size != _viewportSize) {
          _viewportSize = size;
          // Logical size is part of the mask (the runner maps its physical
          // client rect onto it), so a resize must be pushed immediately.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _pushHitMask(force: true);
          });
        }
        final sceneView = SceneView(
          controller.scene,
          camera: camera,
          // The group is already settled by now; passing it (plus warmUp)
          // makes the view keep the loading state up until the pipelines have
          // compiled, so the first visible frame does not hitch.
          loading: controller.loadingGroup,
          warmUp: true,
          maxFrameRate: 60,
          onTick: _tick,
          loadingBuilder: (context, _) => const _LoadingState(),
          errorBuilder: (context, error, retry) => _ErrorState(
            message: 'Renderer unavailable.\n$error',
            onRetry: _retry,
          ),
        );
        // The water-splash click feedback rides on top of the scene. It is
        // pointer-transparent and paints only while a click cue is active;
        // in presenter mode the window itself sits on the real click point,
        // so the centred splash lands exactly where the tool clicked.
        final cue = widget.toolCue;
        if (cue == null) return sceneView;
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            sceneView,
            ClickRippleOverlay(toolCue: cue),
          ],
        );
      },
    );
  }

  /// Per-frame driver: advances the scene, then refreshes the click-through
  /// mask from the new pose (throttled; the bodies move a pixel or two per
  /// frame and hit testing does not need more than a few Hz of silhouette
  /// accuracy).
  void _tick(Duration elapsed, double deltaSeconds) {
    _controller.tick(elapsed, deltaSeconds);
    _pushHitMask();
  }
}

/// Bare indeterminate spinner shown while the engine resources and the model
/// load, and again while the render pipelines warm up. Deliberately stateless
/// and text-free so nothing but the model is ever visible in the steady state.
class _LoadingState extends StatelessWidget {
  const _LoadingState();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: IgnorePointer(
        child: SizedBox(
          width: 30,
          height: 30,
          child: CircularProgressIndicator(
            strokeWidth: 2.2,
            valueColor: AlwaysStoppedAnimation<Color>(Color(0xCCFFFFFF)),
          ),
        ),
      ),
    );
  }
}

/// Minimal failure affordance. No card, border or panel: just the failure text
/// and a small retry control, which is the only place UI is ever shown.
class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 96),
              child: SingleChildScrollView(
                child: Text(
                  'Gerald could not be rendered.\n$message',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Color(0xFFF4F7FC),
                    fontSize: 11,
                    height: 1.35,
                    shadows: [Shadow(color: Color(0xCC000000), blurRadius: 3)],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xFFBBD3FF),
                minimumSize: const Size(0, 30),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                textStyle: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}
