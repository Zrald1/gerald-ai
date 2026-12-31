import 'package:flutter/foundation.dart';
import 'package:flutter_scene/scene.dart';

/// Edge-quality configuration for the companion viewport.
///
/// Verified against the INSTALLED flutter_scene 0.24.6 source
/// (`lib/src/scene.dart`): 0.24.6 exposes `AntiAliasingMode`
/// (none/msaa/fxaa/smaa/taa/auto), `Scene.antiAliasingMode`,
/// `Scene.effectiveAntiAliasingMode` and `Scene.renderScale`, and it sizes the
/// offscreen render target in *physical* pixels
/// (`dpr * renderScale * adaptiveRenderScale`, see `_renderViewToCanvas`), so
/// hi-DPI windows are no longer upscaled from a logical-pixel target.
///
/// `AntiAliasingMode.auto` resolves against the quality tier and backend
/// support (msaa where the GPU context reports offscreen MSAA support, fxaa
/// otherwise). MSAA is the cleanest option for geometry silhouettes, so the
/// default here asks for `auto` and adds a modest supersample
/// ([supersampleScale]) on top as a safety net for backends that fall back to
/// `none` at a low quality tier.
@immutable
class ViewportAntiAliasing {
  const ViewportAntiAliasing({
    required this.mode,
    required this.renderScale,
  });

  /// Requested anti-aliasing technique. `auto` lets flutter_scene pick
  /// MSAA where supported and FXAA elsewhere.
  final AntiAliasingMode mode;

  /// Multiplier applied to the render target resolution on top of the device
  /// pixel ratio. Values above 1.0 supersample.
  final double renderScale;

  /// Whether anti-aliasing was switched off through the escape hatch.
  bool get isOff => mode == AntiAliasingMode.none && renderScale <= 1.0;

  /// Dart-define escape hatch for diagnostics:
  /// `--dart-define=GERALD_SCENE_AA=off` (also accepts `none`, `msaa`, `fxaa`,
  /// `smaa`, `taa`, `auto`). Anything unrecognised keeps the default.
  static const String modeDefineName = 'GERALD_SCENE_AA';

  /// Caps the supersample multiplier: the render target grows with the square
  /// of the scale, so 2.0 already costs 4x the fragment work.
  static const double maxRenderScale = 2.0;

  /// Default supersample applied on top of the device pixel ratio.
  ///
  /// MSAA handles geometry edges, but the composition is also composited onto
  /// the transparent window where a post-pass (fxaa) softens detail; a 1.5x
  /// supersample gives clean silhouettes on every backend for a scene with two
  /// small models.
  static const double defaultRenderScale = 1.5;

  /// Resolves the configuration from [define] (the value of
  /// [modeDefineName]) and an optional [scaleDefine] override
  /// (`GERALD_SCENE_RENDER_SCALE`).
  static ViewportAntiAliasing resolve({
    String? define,
    String? scaleDefine,
  }) {
    final raw = (define ?? '').trim().toLowerCase();
    if (raw == 'off' || raw == 'none' || raw == 'false' || raw == '0') {
      return const ViewportAntiAliasing(
        mode: AntiAliasingMode.none,
        renderScale: 1.0,
      );
    }
    final mode = switch (raw) {
      'msaa' => AntiAliasingMode.msaa,
      'fxaa' => AntiAliasingMode.fxaa,
      'smaa' => AntiAliasingMode.smaa,
      'taa' => AntiAliasingMode.taa,
      _ => AntiAliasingMode.auto,
    };
    return ViewportAntiAliasing(
      mode: mode,
      renderScale: sanitizeRenderScale(
        double.tryParse((scaleDefine ?? '').trim()) ?? defaultRenderScale,
      ),
    );
  }

  /// Clamps a requested render scale into `(0, maxRenderScale]`, falling back
  /// to [defaultRenderScale] for non-finite or non-positive input.
  static double sanitizeRenderScale(double value) {
    if (!value.isFinite || value <= 0.0) return defaultRenderScale;
    return value.clamp(0.5, maxRenderScale);
  }

  /// The configuration selected at build time.
  static ViewportAntiAliasing fromEnvironment() => resolve(
    define: const String.fromEnvironment(modeDefineName),
    scaleDefine: const String.fromEnvironment('GERALD_SCENE_RENDER_SCALE'),
  );

  /// Applies this configuration to [scene]. Cheap and idempotent, so it can
  /// run every time the look is (re)applied.
  void applyTo(Scene scene) {
    scene.antiAliasingMode = mode;
    scene.renderScale = renderScale;
  }

  @override
  bool operator ==(Object other) =>
      other is ViewportAntiAliasing &&
      other.mode == mode &&
      other.renderScale == renderScale;

  @override
  int get hashCode => Object.hash(mode, renderScale);

  @override
  String toString() =>
      'ViewportAntiAliasing(mode: $mode, renderScale: $renderScale)';
}
