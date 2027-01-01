import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart';

import '../agent/tool_visual_cue.dart';
import '../window/viewport_hit_mask.dart';
import 'viewport_anti_aliasing.dart';


/// Lifecycle of [GeraldSceneController].
enum GeraldSceneStatus {
  /// Not started yet.
  idle,

  /// Engine resources / models are being prepared.
  loading,

  /// Both models are mounted and the scene is renderable.
  ready,

  /// Loading failed; see [GeraldSceneController.errorMessage].
  failed,
}

/// World radius assumed when the importer reports no measurable bounds.
const double _kFallbackRadius = 0.5;

/// Pivot chain and per-body motion constants for one imported sphere.
///
/// The chain is `orbitPivot -> spinPivot -> scalePivot -> centerPivot ->
/// imported model`. Every pivot is owned here so the imported node's own root
/// transform is never touched: [centerPivot] re-centres the model on its
/// geometric middle, [scalePivot] sizes it for its current role, [spinPivot]
/// carries the tumble, and [orbitPivot] places it on the shared orbit.
class _BodyRig {
  _BodyRig({
    required String name,
    required this.spinAxis,
    required this.spinRate,
    required this.phase,
  }) : orbitPivot = Node(name: '$name-orbit'),
       spinPivot = Node(name: '$name-spin'),
       scalePivot = Node(name: '$name-scale'),
       centerPivot = Node(name: '$name-center');

  final Node orbitPivot;
  final Node spinPivot;
  final Node scalePivot;
  final Node centerPivot;

  /// Normalised diagonal tumble axis.
  final Vector3 spinAxis;

  /// Multiplier on the shared spin angle, so the two bodies tumble at
  /// different speeds and in opposite directions.
  final double spinRate;

  /// Phase offset (radians) that keeps the two bodies' rock out of lockstep.
  final double phase;

  Node? model;

  /// World radius of the un-scaled model (half its largest bound extent).
  double modelRadius = _kFallbackRadius;

  /// Rendered world radius written by the last pose update (the sphere's
  /// silhouette radius used for the click-through footprint). Zero until the
  /// first pose is applied.
  double renderedRadius = 0.0;
}

/// Owns the Flutter Scene setup for the Gerald companion: a **blue** sphere
/// (`gerald3d.glb`) and a **purple** sphere (`purple_sphere.glb`) that trade
/// places on a continuous loop.
///
/// Responsibilities:
///  * build the `Scene`, keep `scene.skybox = null` so the backdrop clears to
///    transparent, and light the imported PBR materials;
///  * load both `.glb` assets at runtime through `Node.fromGlbAsset`, each
///    under its own pivot chain (the imported root transforms are never
///    overwritten);
///  * animate the role interchange: at one phase the blue sphere is the large
///    centred body while the purple sphere is small and orbits the blue
///    sphere's edge, half a cycle later the roles are swapped, and the cycle
///    reverses. Scale and orbit radius are interpolated, never snapped;
///  * keep a **diagonal** tumble on both bodies, plus a gentle levitation bob
///    and rock, eased in and out by the [spinning] toggle;
///  * frame the whole composition with a fixed camera whose distance is derived
///    from the worst-case reach of the orbit, so nothing clips.
///
/// All transforms are assigned as whole values (`node.position = Vector3(...)`,
/// `node.rotation = Quaternion(...)`, `node.scale = Vector3.all(...)`); node
/// getters return copies, so nothing is mutated in place. Math comes from
/// `package:vector_math/vector_math.dart`.
class GeraldSceneController extends ChangeNotifier {
  GeraldSceneController({
    this.blueAssetPath = defaultBlueAssetPath,
    this.purpleAssetPath = defaultPurpleAssetPath,
    this.cursorAssetPath = defaultCursorAssetPath,
    this.planetMode = false,
    bool spinning = true,
  }) : _spinning = spinning {
    // No skybox: the scene clears to transparent so a transparent window shows
    // through everywhere the models do not cover. The default procedural
    // studio environment still lights the materials.
    _applyLook();
  }

  /// Asset bundle path of the primary (blue) sphere.
  static const String defaultBlueAssetPath = 'assets/space_station_ring.glb';

  /// Asset bundle path of the secondary (purple) sphere.
  static const String defaultPurpleAssetPath = 'assets/purple_sphere.glb';

  /// Asset bundle path of the optional 3D pointer that visualises tool use.
  static const String defaultCursorAssetPath =
      'assets/cursor_arrow_3d_model.glb';

  /// Bounds fallback for a Tripo export whose importer reported nothing
  /// measurable: unit sized, centred at (0, 0.5, 0).
  static final Aabb3 _fallbackBounds = Aabb3.minMax(
    Vector3(-0.5, 0.0, -0.5),
    Vector3(0.5, 0.999, 0.5),
  );


  // ------------------------------------------------------- composition shape

  /// Rendered radius of the body currently playing the large, centred role.
  /// World units: the whole composition is framed from these numbers, so
  /// changing them rescales the picture inside the window.
  static const double _centreBodyRadius = 0.46;

  /// Rendered radius of the body currently playing the small, orbiting role.
  static const double _orbitBodyRadius = 0.17;

  /// Radius of the circle the small body's centre travels, in world units.
  /// Sits just outside the large body's surface, so the small body hugs its
  /// edge instead of floating far away, and leaves the two bodies enough room
  /// to pass each other at the mid-swap point.
  static const double _orbitRadius = 0.74;

  /// Tilt of the orbit plane out of the screen plane, radians. Non-zero sends
  /// part of the orbit behind and part in front of the centre body, so the
  /// revolution reads as 3D rather than a flat 2D ring.
  static const double _orbitTiltRadians = 0.42;

  /// Roll of the orbit ellipse in the screen plane, radians, so the path is not
  /// axis aligned.
  static const double _orbitRollRadians = -0.38;

  // --------------------------------------------------------- timing / motion

  /// Seconds for one full there-and-back role interchange (blue centred ->
  /// purple centred -> blue centred). Slower = statelier swap.
  static const double _rolePeriodSeconds = 8.0;

  static const double _roleRadiansPerSecond = 2 * math.pi / _rolePeriodSeconds;

  /// Orbit angular speed, radians per second (~5 s per lap).
  static const double _orbitRadiansPerSecond = 1.25;

  /// Angle the small body starts at, radians. It is also the phase offset
  /// between the two bodies, which is what keeps the two orbiting paths from
  /// overlapping while they trade places.
  static const double _orbitInitialAngle = 0.65;

  /// Diagonal spin speed, radians per second (~11 s per revolution).
  static const double _spinRadiansPerSecond = 0.56;

  /// Normalised diagonal spin axis. Tilting the axis off both the vertical (Y)
  /// and the view axis (Z) makes a body tumble over a diagonal rather than
  /// yawing upright: the motion reads as a roll toward the upper-right /
  /// lower-left, so the silhouette changes on every axis.
  static final Vector3 _blueSpinAxis = Vector3(0.72, 1.0, 0.4)..normalize();

  /// Mirrored diagonal axis for the purple sphere, so the two bodies tumble
  /// against each other instead of in parallel.
  static final Vector3 _purpleSpinAxis = Vector3(-0.66, 1.0, 0.44)..normalize();

  /// How quickly the motion ramps up/down when [spinning] toggles, 1/s.
  static const double _activityEaseRate = 5.5;

  /// Vertical float frequency, radians per second.
  static const double _bobRadiansPerSecond = 1.35;

  /// Vertical float amplitude, world units (the models are ~1 unit tall).
  static const double _bobAmplitude = 0.035;

  /// Gentle rocking amplitude on X/Z, radians.
  static const double _tiltAmplitude = 0.055;

  // ----------------------------------------------------------------- camera

  /// Vertical field of view of the framing camera.
  static const double _fovRadiansY = 45 * degrees2Radians;

  /// Aspect ratio of the companion window (360 x 420 logical pixels). The
  /// camera is framed against the *narrower* of the horizontal and vertical
  /// fields of view so the composition never clips sideways in the portrait
  /// window. Only affects the framing distance, never the projection.
  static const double _framingAspect = 360 / 420;

  /// Padding factor applied to the framing distance.
  static const double _framingMargin = 1.08;

  final String blueAssetPath;
  final String purpleAssetPath;

  /// Single-body composition mode: an empty [purpleAssetPath] retires the
  /// orbiter, so the primary model holds the centre stage permanently.
  bool get _solo => purpleAssetPath.trim().isEmpty && !planetMode;

  /// Planet composition mode: the primary (ring) model encircles the
  /// secondary (planet) model — both centred, both rotating independently
  /// about their own axes under a shared static tilt, Saturn-style.
  /// Independent pivot chains keep the spin rates untangled (the three.js
  /// ring-around-planet pattern).
  final bool planetMode;

  /// Rendered radius of the primary body in single-body mode — larger than
  /// [_centreBodyRadius] because no orbiter needs framing room, yet still
  /// inside the camera's worst-case framing so nothing clips.
  static const double _soloCentreRadius = 0.58;

  /// Asset bundle path of the optional pointer model. Loading it is best
  /// effort: a missing or broken asset only means "no cursor", never a broken
  /// companion scene.
  final String cursorAssetPath;

  /// The scene graph rendered by the viewport.
  final Scene scene = Scene();

  /// Tracks the model loads so `SceneView.loading` can hold the reveal and
  /// report progress.
  final ResourceGroup loadingGroup = ResourceGroup();

  // Composition root: scene -> bobPivot -> {blue.orbitPivot, purple.orbitPivot}.
  final Node _bobPivot = Node(name: 'gerald-bob');

  final _BodyRig _blue = _BodyRig(
    name: 'blue',
    spinAxis: _blueSpinAxis,
    spinRate: 1.0,
    phase: 0.0,
  );

  final _BodyRig _purple = _BodyRig(
    name: 'purple',
    spinAxis: _purpleSpinAxis,
    spinRate: -1.35,
    phase: 1.7,
  );

  // Pointer mount: scene -> cursorTarget -> cursorSpin -> cursorScale ->
  // cursorCenter -> imported cursor model. The pointer hangs off the scene
  // root (not off [_bobPivot]) so the spheres' bob and role interchange never
  // drag the cursor around.
  final Node _cursorTarget = Node(name: 'cursor-target');
  final Node _cursorSpin = Node(name: 'cursor-spin');
  final Node _cursorScale = Node(name: 'cursor-scale');
  final Node _cursorCenter = Node(name: 'cursor-center');

  final CursorCueChoreography _cursorChoreography = CursorCueChoreography();

  /// Rendered world radius of the pointer while in cursor-presenter mode: the
  /// small presenter window frames only the pointer, so it fills the frame.
  static const double _presenterCursorRadius = 0.34;

  /// Aspect ratio of the square presenter window (220 x 220).
  static const double _presenterAspect = 1.0;

  bool _presenterMode = false;
  PerspectiveCamera? _presenterCamera;

  Node? _cursorModel;
  double _cursorModelRadius = 1.0;
  ToolVisualCue? _activeCue;
  CursorPlacement _cursorPlacement = const CursorPlacement(
    x: 0.0,
    y: 0.0,
    z: kCursorDepthOffset,
    radius: 0.0,
    visible: false,
    spinRadians: 0.0,
  );
  bool _cursorMounted = false;
  bool _cursorParked = false;

  PerspectiveCamera? _camera;
  GeraldSceneStatus _status = GeraldSceneStatus.idle;
  String? _errorMessage;
  bool _disposed = false;
  bool _spinning;
  bool _ready = false;

  // Mutable motion state.
  double _activity = 0.0;
  double _spinAngle = 0.0;
  double _bobPhase = 0.0;
  double _rolePhase = 0.0;
  double _orbitAngle = _orbitInitialAngle;
  bool _idlePoseApplied = false;

  // Precomputed once: the orbit plane tilt and screen-plane roll.
  static final double _orbitCosTilt = math.cos(_orbitTiltRadians);
  static final double _orbitSinTilt = math.sin(_orbitTiltRadians);
  static final double _orbitCosRoll = math.cos(_orbitRollRadians);
  static final double _orbitSinRoll = math.sin(_orbitRollRadians);

  /// Current load state.
  GeraldSceneStatus get status => _status;

  /// Human readable message when [status] is [GeraldSceneStatus.failed].
  String? get errorMessage => _errorMessage;

  /// Fixed camera framing the composition from the negative Z side, or null
  /// until the models have loaded.
  ///
  /// In [presenterMode] this returns the dedicated cursor-only camera instead.
  PerspectiveCamera? get camera =>
      _presenterMode ? _presenterCamera ??= _buildPresenterCamera() : _camera;

  /// Whether the scene is in the cursor-only presenter mode used by the
  /// real-screen cursor presenter.
  ///
  /// On: the blue/purple bodies are hidden and the imported pointer model is
  /// framed centred and large, with the same per-action pulses
  /// ([CursorCueChoreography]) as the companion scene. Off: the normal
  /// companion composition is restored untouched.
  bool get presenterMode => _presenterMode;
  set presenterMode(bool value) {
    if (_presenterMode == value) return;
    _presenterMode = value;
    _applyPresenterVisibility();
    _idlePoseApplied = false;
    if (_ready) {
      _syncCursorPlacement();
      _notify();
    }
  }

  /// Shows the bodies only in companion mode and keeps the pointer mounted.
  void _applyPresenterVisibility() {
    _bobPivot.visible = !_presenterMode;
  }

  /// The primary (blue) model node, once loaded.
  Node? get model => _blue.model;

  /// The secondary (purple) model node, once loaded.
  Node? get purpleModel => _purple.model;

  /// The optional pointer model node, once mounted. Null when the cursor asset
  /// is missing/corrupt — the scene still works, it just has no pointer.
  Node? get cursorModel => _cursorModel;

  /// Whether a usable pointer model is mounted and can be animated.
  bool get hasCursor => _cursorMounted && _cursorModel != null;

  /// The pointer gesture currently being visualised, or null when idle.
  ToolVisualCue? get activeCue => _activeCue;

  /// Last pointer placement written to the scene graph. Starts hidden, so the
  /// pointer is invisible until the first tool cue arrives.
  CursorPlacement get cursorPlacement => _cursorPlacement;

  /// Sets the pointer gesture to visualise. Passing null hides the pointer
  /// after a short eased fade instead of snapping it away.
  ///
  /// Cheap and idempotent: re-setting the same cue changes nothing, so it can
  /// be called straight from a [ValueListenable] callback.
  set activeCue(ToolVisualCue? cue) {
    if (identical(_activeCue, cue)) return;
    if (_activeCue != null &&
        cue != null &&
        _activeCue!.identity == cue.identity) {
      // Same gesture continuing (e.g. rapid repeated clicks): keep the motion
      // flowing rather than restarting it, but remember the new call.
      _activeCue = cue;
      return;
    }
    _activeCue = cue;
  }

  /// Whether the whole-object motion (tumble, orbit and role interchange) is
  /// running.
  bool get spinning => _spinning;
  set spinning(bool value) {
    if (_spinning == value) return;
    _spinning = value;
  }

  /// On-screen circles of the rendered companion bodies, in viewport-logical
  /// pixels, for the per-pixel click-through hit mask.
  ///
  /// Recomputed from the live transforms (no GPU readback): each body's world
  /// centre is its orbit offset plus the shared bob, and its silhouette radius
  /// is the world radius the pose just applied, projected through the framing
  /// camera at [viewSize] (the logical size the `SceneView` renders into).
  ///
  /// Empty before the scene is ready and in [presenterMode], where the bodies
  /// are hidden and the presenter window stays whole-window click-through.
  List<HitCircle> hitFootprint(Size viewSize) {
    if (!_ready || _disposed) return const <HitCircle>[];
    if (!viewSize.width.isFinite ||
        !viewSize.height.isFinite ||
        viewSize.width <= 0.0 ||
        viewSize.height <= 0.0) {
      return const <HitCircle>[];
    }
    if (_presenterMode) return const <HitCircle>[];
    final camera = _camera;
    if (camera == null) return const <HitCircle>[];

    final circles = <HitCircle>[];
    for (final body in <_BodyRig>[_blue, _purple]) {
      if (body.model == null || body.renderedRadius <= 0.0) continue;
      final world = body.orbitPivot.position + _bobPivot.position;
      final screen = camera.worldToScreen(world, viewSize);
      if (screen == null) continue;
      final depth = (world - camera.position).dot(camera.forward);
      final circle = sphereToHitCircle(
        viewSize: viewSize,
        fovRadiansY: _fovRadiansY,
        centerScreen: screen,
        depth: depth,
        worldRadius: body.renderedRadius,
      );
      if (circle != null) circles.add(circle);
    }
    return circles;
  }

  /// Loads the engine's static resources and both models, then mounts the
  /// pivot chains into [scene] and builds the framing camera. Safe to call
  /// once; failures are reported through [status] / [errorMessage].
  Future<void> load() async {
    if (_status == GeraldSceneStatus.loading ||
        _status == GeraldSceneStatus.ready) {
      return;
    }
    _status = GeraldSceneStatus.loading;
    _errorMessage = null;
    _notify();
    try {
      // Shader/texture static resources back the materials and geometry the
      // importer builds, so make sure they are up first.
      await Scene.initializeStaticResources();

      // Register both loads up front, before awaiting either, so the group's
      // progress reflects the whole composition and the view holds the reveal
      // until both spheres are mounted.
      final blueFuture = loadingGroup.add(Node.fromGlbAsset(blueAssetPath));
      if (_solo) {
        final soloNode = await blueFuture;
        if (_disposed) return;

        _mountBody(_blue, soloNode, label: 'blue');
        _bobPivot.add(_blue.orbitPivot);
      } else {
        final purpleFuture = loadingGroup.add(
          Node.fromGlbAsset(purpleAssetPath),
        );
        final results = await Future.wait<Node>([blueFuture, purpleFuture]);
        if (_disposed) return;

        _mountBody(_blue, results[0], label: 'blue');
        _mountBody(_purple, results[1], label: 'purple');

        _bobPivot.add(_blue.orbitPivot);
        _bobPivot.add(_purple.orbitPivot);
      }
      scene.add(_bobPivot);

      // Optional third model: the pointer. Loaded outside the required wait and
      // guarded on its own, so a missing/corrupt cursor asset degrades to "no
      // cursor" with a log line instead of failing the whole scene.
      await _loadCursor();

      _camera = _buildCamera();
      _presenterCamera ??= _buildPresenterCamera();
      _applyPresenterVisibility();
      _applyPose(); // start from a clean, centred first frame
      _syncCursorPlacement();

      _status = GeraldSceneStatus.ready;
      _ready = true;
      _notify();
    } catch (error) {
      if (_disposed) return;
      _errorMessage = error.toString();
      _status = GeraldSceneStatus.failed;
      _ready = false;
      _notify();
    }
  }

  /// Per-frame driver, wired to `SceneView.onTick`.
  ///
  /// Motion is integrated against the wall-clock delta so it stays frame-rate
  /// independent, and eased by an activity factor so toggling [spinning] off
  /// lets the composition settle instead of freezing mid-lean. No widget
  /// rebuilds.
  void tick(Duration elapsed, double deltaSeconds) {
    if (!_ready || _disposed) return;

    final dt = deltaSeconds.isFinite ? deltaSeconds.clamp(0.0, 0.1) : 0.0;
    if (_presenterMode) {
      // Cursor-only presenter: the bodies are hidden, so the only per-frame
      // work is the pointer choreography.
      _tickCursor(dt);
      return;
    }
    final target = _spinning ? 1.0 : 0.0;
    if (_activity != target) {
      final blend = 1.0 - math.exp(-_activityEaseRate * dt);
      _activity += (target - _activity) * blend;
      if ((_activity - target).abs() < 0.002) _activity = target;
    }

    // The pointer animates on its own clock: it is driven by real tool
    // activity, not by the [spinning] toggle, so a paused composition can still
    // show Gerald using the pointer.
    _tickCursor(dt);

    final idle = _activity <= 0.0;
    if (idle && _idlePoseApplied) return;

    if (!idle) {
      final scaled = _activity * dt;
      // Never wrapped: a modulo here snaps any body spinning at a
      // fractional rate backwards mid-tumble (the visible "reset"). The
      // poses are periodic on their own - sinusoidal reversing in planet
      // mode, axis-angle rotation (inherently 2pi-periodic) elsewhere.
      _spinAngle = _spinAngle + _spinRadiansPerSecond * scaled;
      _bobPhase += _bobRadiansPerSecond * scaled;
      _rolePhase = (_rolePhase + _roleRadiansPerSecond * scaled) % (2 * math.pi);
      _orbitAngle = (_orbitAngle + _orbitRadiansPerSecond * scaled) %
          (2 * math.pi);
      _idlePoseApplied = false;
    }
    _applyPose();
    _idlePoseApplied = idle;
  }

  /// Advances the pointer choreography by [dt] and writes its transforms.
  ///
  /// Skips the work entirely once the pointer is fully hidden, so an idle scene
  /// pays nothing for the cursor.
  void _tickCursor(double dt) {
    if (!_cursorMounted) return;
    final placement = _cursorChoreography.step(_sceneCue, dt);
    if (!placement.visible && _cursorParked) return;
    _writeCursorPlacement(placement);
    _cursorParked = !placement.visible;
  }

  /// Recomputes the current placement without advancing time (used right after
  /// mounting so the first frame already has the pointer parked correctly).
  void _syncCursorPlacement() {
    if (!_cursorMounted) return;
    _writeCursorPlacement(_cursorChoreography.step(_sceneCue, 0.0));
  }

  /// The cue the companion scene should animate, in scene coordinates.
  ///
  /// In [presenterMode] the small presenter window is centred on the real
  /// screen point, so the pointer stays at the frame centre while keeping the
  /// exact same action pulses (click press, scroll bob, type taps, key spin).
  /// A centred copy is achieved by giving the choreography zero coordinates
  /// ([normalizeRawAxis] maps 0 to 0).
  ToolVisualCue? get _sceneCue {
    final cue = _activeCue;
    if (!_presenterMode || cue == null) return cue;
    return ToolVisualCue(
      toolName: cue.toolName,
      action: cue.action,
      sequence: cue.sequence,
      rawX: 0,
      rawY: 0,
      button: cue.button,
    );
  }

  /// Assigns the whole transforms of both pivot chains for the current motion
  /// state. [_activity] scales bob, rock and the orbital advance, so an idle
  /// controller lands on a centred, upright pose.
  void _applyPose() {
    final bob = math.sin(_bobPhase) * _bobAmplitude * _activity;
    _bobPivot.position = Vector3(0.0, bob, 0.0);

    // Role interchange: 0 => blue is the large centred body and purple orbits
    // its edge; 1 => purple is centred and blue orbits. The cosine keeps the
    // turnaround at both extremes smooth (zero velocity, no snap) and makes the
    // cycle reverse on its own.
    if (planetMode) {
      _applyPlanetPose();
      return;
    }
    if (_solo) {
      // Single-body composition: the primary model holds the centre stage at
      // its solo radius permanently — no role interchange, no orbiter.
      _applyBody(
        _blue,
        centreWeight: 1.0,
        orbitAngle: 0.0,
        radiusOverride: _soloCentreRadius,
      );
      return;
    }
    final swap = 0.5 - 0.5 * math.cos(_rolePhase);

    _applyBody(_blue, centreWeight: 1.0 - swap, orbitAngle: _orbitAngle + math.pi);
    _applyBody(_purple, centreWeight: swap, orbitAngle: _orbitAngle);
  }

  /// Upright spin axis shared by the planet composition — both the planet
  /// and the ring rotate about the ring's central axis (model-space Y for
  /// both assets), so one static composition tilt reads as Saturn-style.
  static final Vector3 _upAxis = Vector3(0.0, 1.0, 0.0);

  /// Static tilt of the whole planet composition, applied on the shared bob
  /// pivot: a diagonal horizontal axis so the ring plane inclines toward the
  /// viewer off-level, which keeps every rotation visibly three-dimensional.
  static final Vector3 _compositionTiltAxis = Vector3(1.0, 0.0, 0.45)
    ..normalize();
  static const double _compositionTiltAngle = 0.42;

  /// Rendered radius of the planet inside the ring, as a fraction of the
  /// ring's rendered radius. The ring model's measured inner hole ratio is
  /// ~0.78 of its outer radius; 0.62 fills most of the hole with a visible
  /// clearance gap so the bodies never intersect even mid-tumble.
  static const double _planetRadiusFraction = 0.62;

  /// Planet composition: the ring (blue) encircles the planet (purple) —
  /// both centred on the composition middle, both rotating independently.
  ///
  /// The planet spins briskly about the upright axis while the ring rotates
  /// more slowly in the same direction, station-style; the shared static tilt
  /// on the bob pivot inclines the whole plane toward the viewer. Each body
  /// spins under its own pivot chain, so the rates never entangle — the
  /// three.js ring-around-planet pattern translated onto this rig.
  void _applyPlanetPose() {
    const ringRadius = _soloCentreRadius;
    final planetRadius = ringRadius * _planetRadiusFraction;
    _bobPivot.rotation =
        Quaternion.axisAngle(_compositionTiltAxis, _compositionTiltAngle);
    // Ring: centred, slow stately rotation about its own central axis. The
    // asymmetric station trusswork makes even a co-planar spin clearly visible.
    _blue.orbitPivot.position = Vector3.zero();
    _blue.renderedRadius = ringRadius;
    _blue.scalePivot.scale = Vector3.all(ringRadius / _blue.modelRadius);
    // Infinite reversing (ping-pong): the sine sweep turns at zero velocity
    // with no wrap arithmetic, so the ring can never snap-reset. Amplitude
    // 0.7pi - a wide, clearly visible sweep before the gentle reversal.
    _blue.spinPivot.rotation = Quaternion.axisAngle(
      _upAxis,
      0.7 * math.pi * math.sin(_spinAngle * 0.55 + 0.9),
    );
    // Planet: centred inside the ring's hole, spinning faster on its own axis,
    // with the gentle rock layered on so the globe never looks mechanical.
    final roll =
        math.sin(_bobPhase * 0.5 + 0.7 + _purple.phase) * _tiltAmplitude * _activity;
    final pitch = math.sin(_bobPhase * 0.37 + 2.1 + _purple.phase) *
        _tiltAmplitude *
        0.75 *
        _activity;
    _purple.orbitPivot.position = Vector3.zero();
    _purple.renderedRadius = planetRadius;
    _purple.scalePivot.scale = Vector3.all(planetRadius / _purple.modelRadius);
    // The globe reversing with it: a full half-turn sweep each way.
    _purple.spinPivot.rotation =
        Quaternion.axisAngle(_upAxis, math.pi * math.sin(_spinAngle)) *
            Quaternion.euler(pitch, 0.0, roll);
  }

  /// Applies one body's role blend.
  ///
  /// [centreWeight] runs 0 (small, orbiting) to 1 (large, centred). Both the
  /// rendered size and the orbit radius are interpolated from it, so the body
  /// grows while it drifts inward (and vice versa) instead of teleporting
  /// between the two roles.
  void _applyBody(
    _BodyRig body, {
    required double centreWeight,
    required double orbitAngle,
    double? radiusOverride,
  }) {
    final radius = radiusOverride ??
        (_orbitBodyRadius +
            (_centreBodyRadius - _orbitBodyRadius) * centreWeight);
    final orbitRadius = _orbitRadius * (1.0 - centreWeight);

    // Remembered so the click-through footprint can project this body's
    // silhouette without re-deriving the role blend.
    body.renderedRadius = radius;
    body.orbitPivot.position = _orbitOffset(orbitRadius, orbitAngle);

    // Normalise by the model's own measured radius so the composition is
    // independent of how large the source asset happened to be authored.
    body.scalePivot.scale = Vector3.all(radius / body.modelRadius);

    // Diagonal tumble about the body's own tilted axis, with a gentle rock
    // layered on top by quaternion multiplication (no Euler yaw).
    final spin = _spinAngle * body.spinRate;
    final roll =
        math.sin(_bobPhase * 0.5 + 0.7 + body.phase) * _tiltAmplitude * _activity;
    final pitch = math.sin(_bobPhase * 0.37 + 2.1 + body.phase) *
        _tiltAmplitude *
        0.75 *
        _activity;
    body.spinPivot.rotation =
        Quaternion.axisAngle(body.spinAxis, spin) * Quaternion.euler(pitch, 0.0, roll);
  }

  /// Point on the tilted, rolled orbit of [radius] at [angle], relative to the
  /// composition centre.
  Vector3 _orbitOffset(double radius, double angle) {
    if (radius <= 0.0) return Vector3.zero();
    final x = math.cos(angle) * radius;
    final flatY = math.sin(angle) * radius * _orbitCosTilt;
    final z = math.sin(angle) * radius * _orbitSinTilt;
    // Roll the ellipse inside the screen plane so the path is not axis aligned.
    return Vector3(
      x * _orbitCosRoll - flatY * _orbitSinRoll,
      x * _orbitSinRoll + flatY * _orbitCosRoll,
      z,
    );
  }

  /// Parks one imported model under its own pivot chain, re-centring it on its
  /// geometric middle without touching the imported node's own transform.
  void _mountBody(_BodyRig body, Node imported, {required String label}) {
    final raw = imported.combinedWorldBounds;
    final usable = _isUsable(raw);
    final bounds = usable ? raw! : _fallbackBounds;
    final center = bounds.center;
    final extent = bounds.max - bounds.min;
    final radius = math.max(
      math.max(extent.x, math.max(extent.y, extent.z)) * 0.5,
      1e-4,
    );
    if (!usable) {
      debugPrint(
        'Gerald: importer reported no usable bounds for $label model, '
        'using unit fallback.',
      );
    } else {
      debugPrint(
        'Gerald: $label model bounds min=${bounds.min} max=${bounds.max} '
        'center=$center radius=$radius',
      );
    }

    body.centerPivot.position = Vector3(-center.x, -center.y, -center.z);
    body.scalePivot.add(body.centerPivot);
    body.spinPivot.add(body.scalePivot);
    body.orbitPivot.add(body.spinPivot);
    body.centerPivot.add(imported);
    body.model = imported;
    body.modelRadius = radius;
  }

  /// Loads and mounts the optional pointer model.
  ///
  /// Best effort by design: any failure (missing asset, unsupported glTF
  /// feature, importer throw) is logged and swallowed so the blue/purple
  /// composition is never taken down by the pointer. The pointer starts scaled
  /// to zero and only appears once a tool cue arrives.
  Future<void> _loadCursor() async {
    try {
      final imported = await Node.fromGlbAsset(cursorAssetPath);
      if (_disposed) return;
      _mountCursor(imported);
    } catch (error) {
      debugPrint(
        'Gerald: cursor model unavailable ($cursorAssetPath): $error — '
        'continuing without the tool-activity pointer.',
      );
      _cursorModel = null;
      _cursorMounted = false;
    }
  }

  /// Parks the imported pointer under its own pivot chain, re-centring it on
  /// its geometric middle so scaling and rotation happen about the pointer's
  /// own centre rather than the exporter's origin.
  void _mountCursor(Node imported) {
    final raw = imported.combinedWorldBounds;
    final usable = _isUsable(raw);
    final bounds = usable ? raw! : _fallbackBounds;
    final center = bounds.center;
    final extent = bounds.max - bounds.min;
    final radius = math.max(
      math.max(extent.x, math.max(extent.y, extent.z)) * 0.5,
      1e-4,
    );
    if (!usable) {
      debugPrint(
        'Gerald: importer reported no usable bounds for cursor model, '
        'using unit fallback.',
      );
    } else {
      debugPrint(
        'Gerald: cursor model bounds min=${bounds.min} max=${bounds.max} '
        'center=$center radius=$radius',
      );
    }

    _cursorCenter.position = Vector3(-center.x, -center.y, -center.z);
    _cursorScale.add(_cursorCenter);
    _cursorSpin.add(_cursorScale);
    _cursorTarget.add(_cursorSpin);
    _cursorCenter.add(imported);
    scene.add(_cursorTarget);

    _cursorModel = imported;
    _cursorModelRadius = radius;
    _cursorMounted = true;
    _cursorParked = false;
    _cursorChoreography.reset();
    _syncCursorPlacement();
  }

  void _writeCursorPlacement(CursorPlacement placement) {
    _cursorPlacement = placement;
    _cursorTarget.position = Vector3(placement.x, placement.y, placement.z);
    _cursorSpin.rotation =
        Quaternion.axisAngle(Vector3(0, 0, 1), placement.spinRadians);
    // Hidden means exactly zero scale: nothing is drawn and nothing is culled
    // or re-mounted between cues.
    final scale = _cursorRenderScale(placement);
    _cursorScale.scale = Vector3.all(scale);
  }

  /// World scale for the pointer's model sphere.
  ///
  /// In presenter mode the pointer is framed alone, so the choreography's
  /// radii (0.10-0.16) are rescaled to [_presenterCursorRadius] while keeping
  /// the relative pulse depths exactly as authored.
  double _cursorRenderScale(CursorPlacement placement) {
    if (!placement.visible) return 0.0;
    if (_presenterMode) {
      final relative = placement.radius / CursorCueChoreography.baseRadius;
      return _presenterCursorRadius * relative / _cursorModelRadius;
    }
    return placement.radius / _cursorModelRadius;
  }

  /// Camera for the cursor-presenter mode: frames only the pointer model at
  /// [_presenterCursorRadius] in the square presenter window.
  PerspectiveCamera _buildPresenterCamera() {
    final reach = _presenterCursorRadius + kCursorDepthOffset.abs();
    final halfFovY = _fovRadiansY / 2;
    final halfFovX = math.atan(math.tan(halfFovY) * _presenterAspect);
    final halfFov = math.min(halfFovY, halfFovX);
    final standoff = reach / math.sin(halfFov) * _framingMargin;
    return PerspectiveCamera(
      fovRadiansY: _fovRadiansY,
      position: Vector3(0.0, 0.0, -standoff),
      target: Vector3.zero(),
      up: Vector3(0.0, 1.0, 0.0),
      fovNear: math.max(standoff - reach * 1.5, standoff * 0.01),
      fovFar: standoff + reach * 6.0 + 10.0,
    );
  }

  /// Fixed camera on the negative Z side, framing the whole composition.
  ///
  /// The worst-case reach of the composition is the larger of the centred
  /// body's own radius and an orbiting body at full orbit radius (plus its own
  /// rendered radius); the bob amplitude is added on top. That reach is fitted
  /// into the *narrower* of the vertical and horizontal fields of view of the
  /// companion window with [_framingMargin] padding.
  PerspectiveCamera _buildCamera() {
    // Solo/planet compositions never swing an orbiter through the frame, so
    // the camera frames the centre stage tightly instead of the retired
    // orbit's reach.
    final reach = (_solo || planetMode)
        ? _soloCentreRadius + _bobAmplitude
        : math.max(
                _centreBodyRadius,
                _orbitRadius + _orbitBodyRadius,
              ) +
            _bobAmplitude;
    final halfFovY = _fovRadiansY / 2;
    final halfFovX = math.atan(math.tan(halfFovY) * _framingAspect);
    final halfFov = math.min(halfFovY, halfFovX);
    final standoff = reach / math.sin(halfFov) * _framingMargin;
    return PerspectiveCamera(
      fovRadiansY: _fovRadiansY,
      position: Vector3(0.0, 0.0, -standoff),
      target: Vector3.zero(),
      up: Vector3(0.0, 1.0, 0.0),
      fovNear: math.max(standoff - reach * 1.5, standoff * 0.01),
      fovFar: standoff + reach * 6.0 + 10.0,
    );
  }

  /// Look tuning: transparent clear, built-in studio IBL plus one soft key
  /// light from the camera side. No shadow casting: the overlay has no floor.
  void _applyLook() {
    scene.skybox = null;
    // Edge quality: AntiAliasingMode + renderScale (both present in the pinned
    // flutter_scene 0.24.6). Escape hatch: --dart-define=GERALD_SCENE_AA=off.
    ViewportAntiAliasing.fromEnvironment().applyTo(scene);
    scene.environmentIntensity = 1.15;
    scene.exposure = 1.12;
    scene.directionalLight = DirectionalLight(
      direction: Vector3(0.35, -0.85, 0.45),
      intensity: 2.0,
      castsShadow: false,
    );
  }

  static bool _isUsable(Aabb3? bounds) {
    if (bounds == null) return false;
    final values = <double>[
      bounds.min.x,
      bounds.min.y,
      bounds.min.z,
      bounds.max.x,
      bounds.max.y,
      bounds.max.z,
    ];
    return values.every((value) => value.isFinite) &&
        (bounds.max.x > bounds.min.x ||
            bounds.max.y > bounds.min.y ||
            bounds.max.z > bounds.min.z);
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _ready = false;
    for (final body in <_BodyRig>[_blue, _purple]) {
      final model = body.model;
      if (model != null) {
        body.centerPivot.remove(model);
        body.model = null;
      }
    }
    final cursor = _cursorModel;
    if (cursor != null) {
      _cursorCenter.remove(cursor);
      _cursorModel = null;
    }
    if (_cursorMounted) {
      scene.remove(_cursorTarget);
      _cursorMounted = false;
    }
    _activeCue = null;
    _cursorChoreography.reset();
    scene.remove(_bobPivot);
    loadingGroup.dispose();
    super.dispose();
  }
}
